import 'dart:convert';
import 'dart:io';

import 'package:ferry/core/constants.dart';
import 'package:ferry/data/database/database.dart';
import 'package:ferry/networking/discovery/beacon_discovery.dart';
import 'package:ferry/networking/discovery/discovery_service.dart';
import 'package:ferry/networking/discovery/network_info.dart';
import 'package:ferry/transfer_engine/integrity_checker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers.dart';

Future<int> freeUdpPort() async {
  final s = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  s.close();
  return port;
}

const _ad = Advertisement(deviceId: '0123456789abcdef01234567', name: 'Pixel 7', kind: 'phone', platform: 'android', port: 48765);

void main() {
  group('beacon format', () {
    test('round-trips and carries only non-sensitive fields', () {
      final bytes = Beacon.encode(_ad);
      final decoded = jsonDecode(utf8.decode(bytes)) as Map;
      expect(decoded.keys.toSet(), {'ferry', 'id', 'name', 'kind', 'plat', 'port'});
      final b = Beacon.parse(bytes)!;
      expect(b.id, _ad.deviceId);
      expect(b.name, 'Pixel 7');
      expect(b.port, 48765);
      expect(b.reply, isFalse);
      expect(Beacon.parse(Beacon.encode(_ad, reply: true))!.reply, isTrue);
    });

    test('rejects malformed or hostile beacons', () {
      List<int> j(Object o) => utf8.encode(jsonEncode(o));
      expect(Beacon.parse([1, 2, 3]), isNull);
      expect(Beacon.parse(j([1])), isNull);
      expect(Beacon.parse(j({'ferry': 1, 'id': 'short', 'name': 'x', 'port': 1})), isNull);
      expect(Beacon.parse(j({'ferry': 1, 'id': _ad.deviceId, 'name': 'x', 'port': 70000})), isNull);
      expect(Beacon.parse(j({'ferry': 1, 'id': _ad.deviceId, 'name': 5, 'port': 1})), isNull);
      expect(Beacon.parse(List.filled(2000, 32)), isNull);
      final weird = Beacon.parse(j({'ferry': 1, 'id': _ad.deviceId, 'name': 'a\nb', 'port': 9, 'kind': 'toaster'}))!;
      expect(weird.name, 'ab');
      expect(weird.kind, 'computer');
    });
  });

  test('hotspot address heuristics', () {
    final iphone = LocalNetwork('en0', InternetAddress('172.20.10.3'));
    expect(iphone.isIphoneHotspot, isTrue);
    expect(iphone.broadcastGuesses.map((a) => a.address), containsAll(['172.20.10.255', '172.20.10.15']));
    expect(iphone.gatewayGuesses.single.address, '172.20.10.1');
    expect(iphone.sweepTargets().length, 13);

    final windowsHotspot = LocalNetwork('wlan0', InternetAddress('192.168.137.42'));
    expect(windowsHotspot.gatewayGuesses.single.address, '192.168.137.1');
    expect(windowsHotspot.sweepTargets().length, 253);

    final gateway = LocalNetwork('ap0', InternetAddress('192.168.43.1'));
    expect(gateway.gatewayGuesses, isEmpty, reason: 'the hotspot host does not probe itself');

    expect(LocalNetwork('eth0', InternetAddress('8.8.8.8')).sweepTargets(), isEmpty);
  });

  test('remembered addresses keep the latest few and survive bad data', () {
    Endpoint ep(String a, int p) => (address: InternetAddress(a), port: p);
    var list = <Endpoint>[];
    for (var i = 1; i <= 6; i++) {
      list = RememberedAddresses.remember(list, ep('192.168.3.$i', 48765));
    }
    list = RememberedAddresses.remember(list, ep('192.168.3.4', 48765));
    expect([for (final e in list) e.address.address], ['192.168.3.4', '192.168.3.6', '192.168.3.5', '192.168.3.3']);
    final back = RememberedAddresses.decode(RememberedAddresses.encode([ep('192.168.1.200', 48765), ep('fe80::1', 1)]));
    expect(back.first.address.address, '192.168.1.200');
    expect(back.first.port, 48765);
    expect(back.last.address.type, InternetAddressType.IPv6);
    for (final bad in [null, '', 'nope', '{}', '[1]', '[{"a":"x","p":1}]', '[{"a":"1.2.3.4","p":0}]']) {
      expect(RememberedAddresses.decode(bad), isEmpty, reason: '$bad');
    }
  });

  test('networks behind other routers where paired devices were reached get swept', () {
    final local = [LocalNetwork('eth0', InternetAddress('192.168.1.200'))];
    final nets = rememberedNetworks([
      InternetAddress('192.168.3.100'),
      InternetAddress('192.168.1.50'), // on our own network already
      InternetAddress('192.168.3.7'), // same /24 as the first
      InternetAddress('8.8.8.8'), // not private
      InternetAddress('fd00::1'), // IPv6: no sweep
      InternetAddress('10.0.5.9'),
    ], local);
    expect([for (final n in nets) n.address.address], ['192.168.3.100', '10.0.5.9']);
    expect(nets.first.sweepTargets(), contains(InternetAddress('192.168.3.1')));
    expect(rememberedNetworks([for (var i = 0; i < 9; i++) InternetAddress('10.0.$i.1')], local).length, 4);
  });

  test('beacons go to remembered hosts even where broadcast cannot reach', () async {
    final pa = await freeUdpPort(), pb = await freeUdpPort();
    // A knows only where B was last reached; B never sends on its own.
    final a = BeaconDiscovery(listenPort: pa, targetPort: pb, enableBroadcast: false, enableSweep: false)
      ..rememberedHosts = [InternetAddress.loopbackIPv4];
    final b = BeaconDiscovery(listenPort: pb, targetPort: pa, enableBroadcast: false, enableSweep: false);
    final seenByA = <DiscoveredDevice>[], seenByB = <DiscoveredDevice>[];
    a.devices.listen(seenByA.add);
    b.devices.listen(seenByB.add);
    await b.startBrowsing();
    await b.startAdvertising(
      const Advertisement(
        deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbb',
        name: 'Phone',
        kind: 'phone',
        platform: 'android',
        port: 2222,
      ),
    );
    await a.startBrowsing();
    await a.startAdvertising(
      const Advertisement(
        deviceId: 'aaaaaaaaaaaaaaaaaaaaaaaa',
        name: 'Desktop',
        kind: 'computer',
        platform: 'linux',
        port: 1111,
      ),
    );
    await waitFor(() => seenByB.isNotEmpty && seenByA.isNotEmpty, what: 'discovery through a remembered host');
    expect(seenByA.first.port, 2222);
    await a.dispose();
    await b.dispose();
  });

  test('a beacon heard in one direction is answered, so both sides discover', () async {
    final pa = await freeUdpPort(), pb = await freeUdpPort();
    final loop = [InternetAddress.loopbackIPv4];
    final a = BeaconDiscovery(listenPort: pa, targetPort: pb, extraTargets: loop, enableBroadcast: false, enableSweep: false);
    // B never sends on its own (it only browses and answers).
    final b = BeaconDiscovery(listenPort: pb, targetPort: pa, enableBroadcast: false, enableSweep: false);
    final seenByA = <DiscoveredDevice>[], seenByB = <DiscoveredDevice>[];
    a.devices.listen(seenByA.add);
    b.devices.listen(seenByB.add);
    await b.startBrowsing();
    await b.startAdvertising(const Advertisement(deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbb', name: 'B', kind: 'phone', platform: 'ios', port: 2222));
    await a.startBrowsing();
    await a.startAdvertising(const Advertisement(deviceId: 'aaaaaaaaaaaaaaaaaaaaaaaa', name: 'A', kind: 'computer', platform: 'linux', port: 1111));
    await waitFor(() => seenByB.isNotEmpty && seenByA.isNotEmpty, what: 'mutual discovery');
    expect(seenByB.first.port, 1111);
    expect(seenByA.first.port, 2222);
    expect(seenByA.first.platform, 'ios');
    await a.dispose();
    await b.dispose();
  });

  test('a hidden device announces nothing but still answers devices it is paired with', () async {
    final ph = await freeUdpPort(), pp = await freeUdpPort(), ps = await freeUdpPort();
    final loop = [InternetAddress.loopbackIPv4];
    const pairedId = 'aaaaaaaaaaaaaaaaaaaaaaaa', strangerId = 'cccccccccccccccccccccccc';
    final hidden = BeaconDiscovery(listenPort: ph, targetPort: pp, extraTargets: loop, enableBroadcast: false, enableSweep: false)
      ..answerWhileHidden = (id) => id == pairedId;
    final paired = BeaconDiscovery(listenPort: pp, targetPort: ph, extraTargets: loop, enableBroadcast: false, enableSweep: false);
    final stranger = BeaconDiscovery(listenPort: ps, targetPort: ph, extraTargets: loop, enableBroadcast: false, enableSweep: false);
    final seenByPaired = <DiscoveredDevice>[], seenByStranger = <DiscoveredDevice>[];
    paired.devices.listen(seenByPaired.add);
    stranger.devices.listen(seenByStranger.add);
    for (final d in [hidden, paired, stranger]) {
      await d.startBrowsing();
    }
    await hidden.startAdvertising(const Advertisement(deviceId: 'bbbbbbbbbbbbbbbbbbbbbbbb', name: 'Hidden', kind: 'computer', platform: 'linux', port: 1, hidden: true));
    await paired.startAdvertising(const Advertisement(deviceId: pairedId, name: 'Paired', kind: 'phone', platform: 'android', port: 2));
    await stranger.startAdvertising(const Advertisement(deviceId: strangerId, name: 'Stranger', kind: 'phone', platform: 'android', port: 3));
    await waitFor(() => seenByPaired.any((d) => d.name == 'Hidden'), what: 'paired device finds the hidden one');
    await Future<void>.delayed(beaconInterval + const Duration(milliseconds: 500));
    expect(seenByStranger.where((d) => d.name == 'Hidden'), isEmpty);
    for (final d in [hidden, paired, stranger]) {
      await d.dispose();
    }
  });

  test('devices find each other, reconnect on their own and deliver queued files', () async {
    final pa = await freeUdpPort(), pb = await freeUdpPort();
    final loop = [InternetAddress.loopbackIPv4];
    final da = BeaconDiscovery(listenPort: pa, targetPort: pb, extraTargets: loop, enableBroadcast: false, enableSweep: false);
    final dbb = BeaconDiscovery(listenPort: pb, targetPort: pa, extraTargets: loop, enableBroadcast: false, enableSweep: false);
    final a = await TestNode.create('Laptop', discoveries: [da]);
    final b = await TestNode.create('Phone', discoveries: [dbb]);
    addTearDown(a.dispose);
    addTearDown(b.dispose);

    // 1. Discovery: no addresses typed anywhere.
    await waitFor(() => a.node.peersNow.any((p) => p.deviceId == b.id && p.nearby), what: 'A sees B');
    await waitFor(() => b.node.peersNow.any((p) => p.deviceId == a.id && p.nearby), what: 'B sees A');
    expect(a.node.peersNow.firstWhere((p) => p.deviceId == b.id).trusted, isFalse);

    // 2. One-time pairing (both confirm the same code).
    await a.node.pair(b.id);
    await waitFor(() => a.node.sessionFor(b.id)?.trusted == true && b.node.sessionFor(a.id)?.trusted == true,
        what: 'paired on both sides');

    // 3. B goes offline. A queues a file and a note meanwhile.
    await b.stop();
    await waitFor(() => a.node.sessionFor(b.id) == null, what: 'A notices B left');
    final path = await a.makeFile('queued.pdf', 3 * 1024 * 1024);
    final tid = await a.node.sendFiles(b.id, [await a.source(path)]);
    await a.node.sendNote(b.id, 'queued note');
    expect((await a.db.transfer(tid))!.status, TransferStatus.queued);

    // 4. B comes back on a new TCP port. Nobody does anything.
    await b.restart();
    await waitFor(() async => (await a.db.transfer(tid))?.status == TransferStatus.done,
        timeout: const Duration(seconds: 40), what: 'automatic reconnect and delivery');
    final got = (await b.files()).single;
    expect(await sha256OfFile(got.destinationPath!), await sha256OfFile(path));
    expect((await b.db.select(b.db.notes).get()).single.body, 'queued note');
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('a paired device that vanished without closing reconnects as soon as it is back', () async {
    final pa = await freeUdpPort(), pb = await freeUdpPort();
    final loop = [InternetAddress.loopbackIPv4];
    final dx = BeaconDiscovery(listenPort: pa, targetPort: pb, extraTargets: loop, enableBroadcast: false, enableSweep: false);
    final dy = BeaconDiscovery(listenPort: pb, targetPort: pa, extraTargets: loop, enableBroadcast: false, enableSweep: false);
    final x = await TestNode.create('Laptop', discoveries: [dx]);
    final y = await TestNode.create('Phone', discoveries: [dy]);
    addTearDown(x.dispose);
    addTearDown(y.dispose);
    // The device with the smaller id is the one left holding the dead
    // session; the old duplicate tie-break kept that one and refused the
    // returning device.
    final (a, b) = x.id.compareTo(y.id) < 0 ? (x, y) : (y, x);

    final relay = await Blackhole.start(b.node.port);
    addTearDown(relay.close);
    await a.node.connectManual('127.0.0.1', relay.port);
    await a.node.pair(b.id);
    await waitFor(() => a.node.sessionFor(b.id)?.trusted == true && b.node.sessionFor(a.id)?.trusted == true,
        what: 'paired');

    // The network silently drops, then B restarts. A never hears a close.
    relay.cut();
    final stale = a.node.sessionFor(b.id);
    await b.restart();
    expect(a.node.sessionFor(b.id), same(stale), reason: 'A still believes the old session is up');

    // B finds A again and dials it. A must take the new session rather than
    // cling to the dead one until it times out.
    await waitFor(
      () {
        final s = a.node.sessionFor(b.id);
        return s != null && !identical(s, stale) && s.trusted && b.node.sessionFor(a.id)?.trusted == true;
      },
      timeout: const Duration(seconds: 12),
      what: 'reconnect after B restarts',
    );
  }, timeout: const Timeout(Duration(seconds: 60)));

  // With beacons: unicast to the remembered host finds the device. Without
  // any discovery (UDP blocked between the routers): dialing the remembered
  // address does.
  for (final udp in [true, false]) {
    test('paired devices on networks discovery can’t cross reconnect by themselves where they were last reached'
        '${udp ? '' : ' (TCP only)'}', () async {
      final pa = await freeUdpPort(), pb = await freeUdpPort();
      // No broadcast, no sweep, nothing in common: like a desktop on one
      // router's LAN and a phone on another router's Wi-Fi.
      final a = await TestNode.create(
        'Desktop',
        discoveries: [
          if (udp) BeaconDiscovery(listenPort: pa, targetPort: pb, enableBroadcast: false, enableSweep: false),
        ],
      );
      final b = await TestNode.create(
        'Phone',
        discoveries: [
          if (udp) BeaconDiscovery(listenPort: pb, targetPort: pa, enableBroadcast: false, enableSweep: false),
        ],
      );
      addTearDown(a.dispose);
      addTearDown(b.dispose);

      await Future<void>.delayed(beaconInterval + const Duration(milliseconds: 500));
      expect(a.node.peersNow, isEmpty, reason: 'nothing to find without an address');

      // Typed once, paired once. Both remember where the other was reached.
      await connectAndPair(a, b);
      Future<List<Endpoint>> remembered(TestNode n, String id) async =>
          RememberedAddresses.decode((await n.db.device(id))?.addresses);
      await waitFor(
        () async => (await remembered(a, b.id)).isNotEmpty && (await remembered(b, a.id)).isNotEmpty,
        what: 'addresses remembered',
      );
      expect((await remembered(a, b.id)).first.port, b.node.port);
      expect((await remembered(b, a.id)).first.port, a.node.port, reason: 'the listening port from A’s hello');

      // The phone's app restarts on another port, its memory empty. Before,
      // neither side ever dialed again: discovery could not see across.
      await b.restart();
      await waitFor(
        () => a.node.sessionFor(b.id)?.trusted == true && b.node.sessionFor(a.id)?.trusted == true,
        timeout: const Duration(seconds: 20),
        what: 'reconnect from the remembered address',
      );
      await waitFor(() async => (await remembered(a, b.id)).first.port == b.node.port, what: 'the new port remembered');

      // Unicast beacons to the remembered address keep each one in view.
      if (udp) await waitFor(() => b.node.nearby[a.id] != null, what: 'beacons to the remembered host');
    }, timeout: const Timeout(Duration(seconds: 90)));
  }

  test('Connect dials a paired device at once; forgetting it erases its addresses', () async {
    final a = await TestNode.create('Desktop');
    final b = await TestNode.create('Phone');
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    expect(await a.node.connectNow('ffffffffffffffffffffffff'), isFalse, reason: 'never reached');

    await connectAndPair(a, b);
    await waitFor(() => a.node.lastAddressOf(b.id) == '127.0.0.1:${b.node.port}', what: 'address remembered');

    // The link drops; Connect brings it back without waiting for a retry.
    a.node.sessionFor(b.id)!.socket.destroy();
    await waitFor(() => a.node.sessionFor(b.id) == null, what: 'disconnect');
    expect(await a.node.connectNow(b.id), isTrue);
    await waitFor(() => a.node.sessionFor(b.id)?.trusted == true, what: 'trusted session');

    await a.node.forget(b.id);
    expect((await a.db.device(b.id))!.addresses, isNull);
    await waitFor(() async => (await b.db.device(a.id))?.addresses == null, what: 'B forgets A’s address too');
  }, timeout: const Timeout(Duration(seconds: 60)));
}
