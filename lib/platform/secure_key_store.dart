import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../security/device_identity.dart';

final _log = Logger('keystore');

/// Device secrets in the platform's secure storage: Keychain (iOS, macOS),
/// EncryptedSharedPreferences/Keystore (Android), Credential Manager
/// (Windows) and libsecret (Linux).
class PlatformKeyStore implements KeyStore {
  PlatformKeyStore._(this._secure, this._fallback);

  final FlutterSecureStorage? _secure;
  final _FileKeyStore? _fallback;

  /// True when no system keyring was available and keys are kept in an
  /// owner-only file instead. The Settings screen says so; this is never
  /// silent.
  bool get usingFileFallback => _fallback != null;

  static Future<PlatformKeyStore> open(String appDataDir) async {
    // macOS: the login keychain works for unsigned and sandboxed builds; the
    // Data Protection keychain would need a signing team and a
    // keychain-access-groups entitlement.
    const secure = FlutterSecureStorage(mOptions: MacOsOptions(usesDataProtectionKeychain: false));
    try {
      // Probe: fails on Linux without a running Secret Service (headless,
      // some minimal desktops).
      await secure.read(key: 'ferry.probe');
      return PlatformKeyStore._(secure, null);
    } catch (e) {
      if (!Platform.isLinux) rethrow;
      _log.warning('No system keyring ($e). Falling back to an owner-only key file.');
      return PlatformKeyStore._(null, await _FileKeyStore.open(p.join(appDataDir, 'keys.json')));
    }
  }

  @override
  Future<String?> read(String key) => _fallback?.read(key) ?? _secure!.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _fallback?.write(key, value) ?? _secure!.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _fallback?.delete(key) ?? _secure!.delete(key: key);
}

class _FileKeyStore implements KeyStore {
  _FileKeyStore(this.file, this.values);
  final File file;
  final Map<String, String> values;

  static Future<_FileKeyStore> open(String path) async {
    final f = File(path);
    var values = <String, String>{};
    if (await f.exists()) {
      values = Map<String, String>.from(jsonDecode(await f.readAsString()) as Map);
    }
    return _FileKeyStore(f, values);
  }

  Future<void> _save() async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(values), flush: true);
    if (!Platform.isWindows) await Process.run('chmod', ['600', tmp.path]);
    await tmp.rename(file.path);
  }

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
    await _save();
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
    await _save();
  }
}
