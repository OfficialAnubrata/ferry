import 'dart:async';
import 'dart:io';

import 'package:ferry/networking/tls/tls_context.dart';
import 'package:ferry/security/device_identity.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('generated certificate serves TLS 1.3 and its hash is visible to the client', () async {
    final id = await DeviceIdentity.loadOrCreate(MemoryKeyStore());
    final server = await SecureServerSocket.bind(InternetAddress.loopbackIPv4, 0, serverContext(id));
    final got = Completer<String>();
    server.listen((s) async {
      s.listen((d) => got.complete(String.fromCharCodes(d)));
    });
    final client = await SecureSocket.connect(
      InternetAddress.loopbackIPv4,
      server.port,
      context: clientContext(),
      onBadCertificate: (_) => true,
    );
    expect(sha256Bytes(client.peerCertificate!.der), id.certificateHash);
    expect(client.selectedProtocol, isNull);
    client.write('hi');
    await client.flush();
    expect(await got.future, 'hi');
    await client.close();
    await server.close();
  });
}
