import 'dart:convert';
import 'dart:io';

import '../../security/device_identity.dart';

/// TLS server context presenting this device's self-signed certificate.
///
/// Dart's TLS (BoringSSL) negotiates TLS 1.3 with any current peer. The
/// certificate is *not* how peers are authenticated; see
/// `networking/connection/handshake.dart` for the identity binding.
SecurityContext serverContext(DeviceIdentity id) {
  final ctx = SecurityContext(withTrustedRoots: false)
    ..useCertificateChainBytes(utf8.encode(id.certificatePem))
    ..usePrivateKeyBytes(utf8.encode(id.privateKeyPem));
  ctx.minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3;
  return ctx;
}

/// TLS client context. The server certificate is accepted at the TLS layer
/// via `onBadCertificate` and then verified by hash inside the handshake.
SecurityContext clientContext() {
  final ctx = SecurityContext(withTrustedRoots: false);
  ctx.minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3;
  return ctx;
}
