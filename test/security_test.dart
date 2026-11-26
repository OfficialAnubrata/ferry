import 'dart:io';
import 'dart:typed_data';

import 'package:ferry/domain/models.dart';
import 'package:ferry/networking/connection/session.dart';
import 'package:ferry/networking/protocol/frame.dart';
import 'package:ferry/networking/protocol/messages.dart';
import 'package:ferry/networking/tls/tls_context.dart';
import 'package:ferry/security/device_identity.dart';
import 'package:ferry/security/pairing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers.dart';

const _profile = LocalProfile(name: 'Test', kind: 'computer', platform: 'linux', port: 1);

void main() {
  test('identity persists, and the device id is bound to the key', () async {
    final store = MemoryKeyStore();
    final a = await DeviceIdentity.loadOrCreate(store);
    final b = await DeviceIdentity.loadOrCreate(store);
    expect(b.publicKey, a.publicKey);
    expect(b.certificateHash, a.certificateHash);
    expect(a.deviceId, deviceIdOf(a.publicKey));
    expect(a.deviceId.length, 24);
    expect(store.values.keys, containsAll(['ferry.identity.ed25519.seed', 'ferry.tls.cert', 'ferry.tls.key']));
    final other = await DeviceIdentity.loadOrCreate(MemoryKeyStore());
    expect(other.deviceId, isNot(a.deviceId));
  });

  test('signatures verify and tampering is detected', () async {
    final id = await DeviceIdentity.loadOrCreate(MemoryKeyStore());
    final msg = Uint8List.fromList([1, 2, 3]);
    final sig = await id.sign(msg);
    expect(await DeviceIdentity.verify(id.publicKey, msg, sig), isTrue);
    expect(await DeviceIdentity.verify(id.publicKey, [1, 2, 4], sig), isFalse);
    final bad = Uint8List.fromList(sig)..[0] ^= 1;
    expect(await DeviceIdentity.verify(id.publicKey, msg, bad), isFalse);
  });

  test('a transcript signed for one TLS certificate fails for another', () async {
    final id = await DeviceIdentity.loadOrCreate(MemoryKeyStore());
    List<int> t(List<int> cert) => handshakeTranscript(
          label: 'client',
          serverCertHash: cert,
          clientKey: id.publicKey,
          serverKey: id.publicKey,
          clientNonce: List.filled(32, 1),
          serverNonce: List.filled(32, 2),
        );
    final sig = await id.sign(t(List.filled(32, 9)));
    expect(await DeviceIdentity.verify(id.publicKey, t(List.filled(32, 9)), sig), isTrue);
    expect(await DeviceIdentity.verify(id.publicKey, t(List.filled(32, 8)), sig), isFalse);
  });

  test('pairing commitment binds the nonce, and both sides derive one code', () {
    final ki = List<int>.filled(32, 1), kr = List<int>.filled(32, 2);
    final ni = randomNonce(), nr = randomNonce();
    final c = pairingCommitment(responderNonce: nr, responderKey: kr, initiatorKey: ki);
    expect(bytesEqual(c, pairingCommitment(responderNonce: nr, responderKey: kr, initiatorKey: ki)), isTrue);
    expect(bytesEqual(c, pairingCommitment(responderNonce: randomNonce(), responderKey: kr, initiatorKey: ki)), isFalse);
    final code = pairingCode(channelBinding: [5], initiatorKey: ki, responderKey: kr, initiatorNonce: ni, responderNonce: nr);
    expect(code, matches(RegExp(r'^\d{6}$')));
    expect(pairingCode(channelBinding: [5], initiatorKey: ki, responderKey: kr, initiatorNonce: ni, responderNonce: nr), code);
    expect(pairingCode(channelBinding: [6], initiatorKey: ki, responderKey: kr, initiatorNonce: ni, responderNonce: nr), isNot(code));
  });

  group('handshake over TLS', () {
    late DeviceIdentity server, client;
    late SecureServerSocket listener;
    final accepted = <PeerSession>[];

    setUp(() async {
      server = await DeviceIdentity.loadOrCreate(MemoryKeyStore());
      client = await DeviceIdentity.loadOrCreate(MemoryKeyStore());
      listener = await SecureServerSocket.bind(InternetAddress.loopbackIPv4, 0, serverContext(server));
      listener.listen((s) async {
        try {
          accepted.add(await PeerSession.accept(socket: s, me: server, profile: _profile, isTrusted: (_, _) async => true));
        } catch (_) {}
      });
    });
    tearDown(() async {
      for (final s in accepted) {
        s.close();
      }
      accepted.clear();
      await listener.close();
    });

    test('both sides learn and verify each other’s identity', () async {
      final s = await PeerSession.connect(
        address: InternetAddress.loopbackIPv4,
        port: listener.port,
        me: client,
        profile: _profile,
        isTrusted: (_, _) async => false,
        expectedDeviceId: server.deviceId,
      );
      await waitFor(() => accepted.isNotEmpty);
      expect(s.peer.deviceId, server.deviceId);
      expect(accepted.single.peer.deviceId, client.deviceId);
      expect(s.channelBinding, accepted.single.channelBinding);
      expect(s.weTrust, isFalse);
      expect(s.theyTrust, isTrue);
      expect(s.trusted, isFalse);
      s.close();
    });

    test('connection is refused when a different device answers', () async {
      final impostorExpected = (await DeviceIdentity.loadOrCreate(MemoryKeyStore())).deviceId;
      await expectLater(
        PeerSession.connect(
          address: InternetAddress.loopbackIPv4,
          port: listener.port,
          me: client,
          profile: _profile,
          isTrusted: (_, _) async => true,
          expectedDeviceId: impostorExpected,
        ),
        throwsA(isA<HandshakeException>().having((e) => e.code, 'code', 'unexpected_device')),
      );
    });

    test('a peer claiming someone else’s device id is rejected', () async {
      final raw = await SecureSocket.connect(InternetAddress.loopbackIPv4, listener.port,
          context: clientContext(), onBadCertificate: (_) => true);
      final other = await DeviceIdentity.loadOrCreate(MemoryKeyStore());
      raw.add(_control({
        'type': Msg.hello,
        'versions': [1],
        'deviceId': other.deviceId, // not derived from the key below
        'key': b64(client.publicKey),
        'nonce': b64(randomNonce()),
        'name': 'x',
        'kind': 'phone',
        'platform': 'android',
        'app': '2',
      }));
      await raw.flush();
      final closed = await raw.toList().timeout(const Duration(seconds: 5));
      expect(accepted, isEmpty);
      expect(closed, isNotNull);
      raw.destroy();
    });
  });

  test('pairing needs both people to confirm; a decline leaves devices untrusted', () async {
    final a = await TestNode.create('Alpha', autoAcceptPairing: false);
    final b = await TestNode.create('Beta', autoAcceptPairing: false);
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    await a.node.connectManual('127.0.0.1', b.node.port);
    await a.node.pair(b.id);
    await waitFor(() => b.events.whereType<PairingPromptEvent>().isNotEmpty, what: 'prompt');
    await waitFor(() => a.events.whereType<PairingProgressEvent>().any((e) => e.stage == PairingStage.showCode), what: 'code');
    final shown = a.events.whereType<PairingProgressEvent>().firstWhere((e) => e.stage == PairingStage.showCode).code;
    final prompted = b.events.whereType<PairingPromptEvent>().single.code;
    expect(shown, prompted, reason: 'both screens must show the same code');

    // Only the responder confirms: not enough.
    await b.node.answerPairing(a.id, true);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(a.node.sessionFor(b.id)!.trusted, isFalse);
    // Initiator declines.
    await a.node.answerPairing(b.id, false);
    await waitFor(() => b.events.whereType<PairingProgressEvent>().any((e) => e.stage == PairingStage.declined));
    expect((await a.db.device(b.id))!.isTrusted, isFalse);
    expect((await b.db.device(a.id))!.isTrusted, isFalse);
    await expectLater(a.node.sendFiles(b.id, []), throwsStateError);
  });

  test('strangers filling every unpaired slot cannot lock out a paired device', () async {
    final a = await TestNode.create('Laptop');
    final b = await TestNode.create('Phone');
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    await connectAndPair(a, b);
    a.node.sessionFor(b.id)!.socket.destroy();
    await waitFor(() => a.node.sessionFor(b.id) == null && b.node.sessionFor(a.id) == null);

    final strangers = <PeerSession>[];
    for (var i = 0; i < 10; i++) {
      final id = await DeviceIdentity.loadOrCreate(MemoryKeyStore());
      try {
        strangers.add(await PeerSession.connect(
          address: InternetAddress.loopbackIPv4,
          port: b.node.port,
          me: id,
          profile: _profile,
          isTrusted: (_, _) async => false,
        ));
      } catch (_) {}
    }
    addTearDown(() {
      for (final s in strangers) {
        s.close();
      }
    });
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final open = b.node.peersNow.where((p) => p.connected && !p.trusted).length;
    expect(open, 8, reason: 'unpaired sessions are capped at 8 on the receiving device');

    await a.node.connectManual('127.0.0.1', b.node.port);
    await waitFor(() => a.node.sessionFor(b.id)?.trusted == true, what: 'paired device gets in');
  });
}

Uint8List _control(Map<String, Object?> body) => FrameCodec.encodeControl(body);
