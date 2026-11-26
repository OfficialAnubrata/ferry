import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'device_identity.dart';

/// Pairing uses numeric comparison with a commitment (the same idea as
/// Bluetooth LE Secure Connections):
///
///   initiator I                         responder R
///   pairing_request         ------>
///                           <------     pairing_commit  C = H(nR, pkR, pkI)
///   pairing_nonce  nI       ------>
///                           <------     pairing_reveal  nR
///   check C; show code                  show code, ask the user
///                           <------     pairing_response accepted
///
/// Both identity keys are already authenticated by the session handshake, so
/// the code only has to rule out a machine-in-the-middle. Because R commits
/// to its nonce before seeing nI, an attacker gets one 1-in-a-million guess
/// per attempt instead of being able to search for matching codes.

Uint8List randomNonce() {
  final r = Random.secure();
  return Uint8List.fromList(List<int>.generate(32, (_) => r.nextInt(256)));
}

Uint8List _concat(List<List<int>> parts) {
  final b = BytesBuilder(copy: false);
  for (final p in parts) {
    b.add(p);
  }
  return b.toBytes();
}

Uint8List pairingCommitment({
  required List<int> responderNonce,
  required List<int> responderKey,
  required List<int> initiatorKey,
}) =>
    sha256Bytes(_concat([
      utf8.encode('ferry/1 pairing-commit'),
      responderNonce,
      responderKey,
      initiatorKey,
    ]));

/// Six-digit code shown on both screens.
String pairingCode({
  required List<int> channelBinding,
  required List<int> initiatorKey,
  required List<int> responderKey,
  required List<int> initiatorNonce,
  required List<int> responderNonce,
}) {
  final digest = sha256Bytes(_concat([
    utf8.encode('ferry/1 pairing-sas'),
    channelBinding,
    initiatorKey,
    responderKey,
    initiatorNonce,
    responderNonce,
  ]));
  final n = ByteData.sublistView(digest).getUint32(0) % 1000000;
  return n.toString().padLeft(6, '0');
}

bool bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// Transcript each side signs during the session handshake.
Uint8List handshakeTranscript({
  required String label,
  required List<int> serverCertHash,
  required List<int> clientKey,
  required List<int> serverKey,
  required List<int> clientNonce,
  required List<int> serverNonce,
}) =>
    _concat([
      utf8.encode('ferry/1 $label'),
      serverCertHash,
      clientKey,
      serverKey,
      clientNonce,
      serverNonce,
    ]);
