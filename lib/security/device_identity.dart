import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart' show CryptoUtils, ECPrivateKey, ECPublicKey, X509Utils;
import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';

/// Where secrets live. The app uses platform secure storage (Keychain,
/// Android Keystore-backed storage, Windows Credential Manager, libsecret);
/// tests use memory.
abstract interface class KeyStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class MemoryKeyStore implements KeyStore {
  final Map<String, String> values = {};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

final _ed25519 = Ed25519();

String hexOf(List<int> bytes) => hash.sha256.convert(bytes).toString();

/// SHA-256 of a public key, as hex. This is the device's identity fingerprint.
String fingerprintOf(List<int> publicKey) => hexOf(publicKey);

/// Short opaque device id derived from the key, so an id can never be paired
/// with a different key.
String deviceIdOf(List<int> publicKey) => fingerprintOf(publicKey).substring(0, 24);

/// Groups a fingerprint for people to compare: "3f9a 11c0 7d2e ...".
String formatFingerprint(String fp, {int groups = 8}) {
  final parts = <String>[];
  for (var i = 0; i < fp.length && parts.length < groups; i += 4) {
    parts.add(fp.substring(i, i + 4 > fp.length ? fp.length : i + 4));
  }
  return parts.join(' ');
}

/// A device's long-lived identity:
///  * an Ed25519 signing key (the identity; its hash is the device id), and
///  * a self-signed ECDSA P-256 certificate used only to run TLS 1.3.
///
/// The certificate is never trusted on its own: during the handshake each
/// side signs a transcript that includes the server certificate's hash, which
/// binds the TLS channel to the pinned identity key.
class DeviceIdentity {
  DeviceIdentity._({
    required SimpleKeyPairData keyPair,
    required this.publicKey,
    required this.certificatePem,
    required this.privateKeyPem,
  })  : _keyPair = keyPair, // ignore: prefer_initializing_formals
        certificateHash = Uint8List.fromList(hash.sha256.convert(_pemToDer(certificatePem)).bytes);

  final SimpleKeyPairData _keyPair;
  final Uint8List publicKey;
  final String certificatePem;
  final String privateKeyPem;
  final Uint8List certificateHash;

  String get fingerprint => fingerprintOf(publicKey);
  String get deviceId => deviceIdOf(publicKey);

  static const _kSeed = 'ferry.identity.ed25519.seed';
  static const _kCert = 'ferry.tls.cert';
  static const _kKey = 'ferry.tls.key';

  static Future<DeviceIdentity> loadOrCreate(KeyStore store) async {
    var seedB64 = await store.read(_kSeed);
    var cert = await store.read(_kCert);
    var key = await store.read(_kKey);
    if (seedB64 == null) {
      final seed = SecretKeyData.random(length: 32).bytes;
      seedB64 = base64.encode(seed);
      await store.write(_kSeed, seedB64);
    }
    if (cert == null || key == null) {
      final tls = generateTlsCredentials();
      cert = tls.$1;
      key = tls.$2;
      await store.write(_kCert, cert);
      await store.write(_kKey, key);
    }
    final pair = await _ed25519.newKeyPairFromSeed(base64.decode(seedB64));
    final data = await pair.extract();
    return DeviceIdentity._(
      keyPair: data,
      publicKey: Uint8List.fromList(data.publicKey.bytes),
      certificatePem: cert,
      privateKeyPem: key,
    );
  }

  /// Removes every secret, so the next start creates a new identity.
  static Future<void> reset(KeyStore store) async {
    await store.delete(_kSeed);
    await store.delete(_kCert);
    await store.delete(_kKey);
  }

  Future<Uint8List> sign(List<int> message) async {
    final sig = await _ed25519.sign(message, keyPair: _keyPair);
    return Uint8List.fromList(sig.bytes);
  }

  static Future<bool> verify(List<int> publicKey, List<int> message, List<int> signature) async {
    if (publicKey.length != 32 || signature.length != 64) return false;
    try {
      return await _ed25519.verify(
        message,
        signature: Signature(signature, publicKey: SimplePublicKey(publicKey, type: KeyPairType.ed25519)),
      );
    } catch (_) {
      return false;
    }
  }
}

/// Self-signed ECDSA P-256 certificate + key in PEM, valid for 20 years.
(String certPem, String keyPem) generateTlsCredentials() {
  final pair = CryptoUtils.generateEcKeyPair(curve: 'prime256v1');
  final priv = pair.privateKey as ECPrivateKey;
  final pub = pair.publicKey as ECPublicKey;
  final dn = {'CN': 'Ferry device'};
  final csr = X509Utils.generateEccCsrPem(dn, priv, pub);
  final rnd = Random.secure();
  // Positive 63-bit serial from a secure RNG.
  final serial = List<int>.generate(8, (i) => i == 0 ? rnd.nextInt(0x7f) + 1 : rnd.nextInt(256))
      .fold<BigInt>(BigInt.zero, (acc, b) => (acc << 8) | BigInt.from(b))
      .toString();
  final cert = X509Utils.generateSelfSignedCertificate(priv, csr, 365 * 20, serialNumber: serial);
  return (cert, CryptoUtils.encodeEcPrivateKeyToPem(priv));
}

Uint8List _pemToDer(String pem) {
  final body = pem
      .split(RegExp(r'\r?\n'))
      .where((l) => !l.startsWith('-----'))
      .join()
      .replaceAll(RegExp(r'\s'), '');
  return base64.decode(body);
}

Uint8List sha256Bytes(List<int> data) => Uint8List.fromList(hash.sha256.convert(data).bytes);
