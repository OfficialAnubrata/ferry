import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';

import '../../core/constants.dart';
import '../../transfer_engine/file_names.dart';
import 'discovery_service.dart';
import 'network_info.dart';

final _log = Logger('beacon');

final _idPattern = RegExp(r'^[0-9a-f]{24}$');

/// Encodes and strictly parses the tiny UDP beacon.
abstract final class Beacon {
  static List<int> encode(Advertisement ad, {bool reply = false}) => utf8.encode(jsonEncode({
        'ferry': protocolVersion,
        'id': ad.deviceId,
        'name': ad.name,
        'kind': ad.kind,
        'plat': ad.platform,
        'port': ad.port,
        if (reply) 'r': 1,
      }));

  /// Returns null for anything that is not a well-formed Ferry beacon.
  static ({String id, String name, String kind, String platform, int port, bool reply})? parse(List<int> data) {
    if (data.length > 1024) return null;
    try {
      final m = jsonDecode(utf8.decode(data));
      if (m is! Map) return null;
      final v = m['ferry'], id = m['id'], name = m['name'], port = m['port'];
      if (v is! int || v < 1 || id is! String || !_idPattern.hasMatch(id)) return null;
      if (name is! String || port is! int || port < 1 || port > 65535) return null;
      final kind = m['kind'], plat = m['plat'];
      return (
        id: id,
        name: cleanLabel(name, 'Device'),
        kind: kind is String && const {'phone', 'tablet', 'computer'}.contains(kind) ? kind : 'computer',
        platform: plat is String && plat.length <= 20 ? plat : 'other',
        port: port,
        reply: m['r'] == 1,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Discovery that works where mDNS often does not, notably phone hotspots:
///
///  * periodic UDP broadcast (limited and per-subnet),
///  * unicast to the network's likely gateway (on a hotspot, that is the
///    phone or laptop sharing it),
///  * an occasional unicast sweep of the local /24 for networks that filter
///    broadcast,
///  * unicast to the addresses where paired devices were last reached, and a
///    sweep of their /24, for devices behind another router, and
///  * unicast replies, so one-way reachability is enough for both sides.
///
/// On iOS, broadcast needs Apple's multicast entitlement; there the sends
/// fail quietly and Bonjour plus unicast replies carry discovery.
class BeaconDiscovery implements DiscoveryService {
  BeaconDiscovery({
    this.listenPort = beaconPort,
    this.targetPort = beaconPort,
    this.extraTargets = const [],
    this.enableBroadcast = true,
    this.enableSweep = true,
  });

  /// While hidden, beacons are answered only for these device ids.
  bool Function(String deviceId) answerWhileHidden = _nobody;
  static bool _nobody(String _) => false;

  /// Addresses where paired devices were last reached, kept up to date by
  /// the node. Broadcast and mDNS stop at routers, so when a paired device
  /// sits on another router's network (say a desktop on 192.168.1.x and a
  /// phone on 192.168.3.x under one parent router), these unicast beacons,
  /// and the sweep of each address's /24 in case its address changed, are
  /// how the two keep finding each other.
  List<InternetAddress> rememberedHosts = const [];

  final int listenPort;
  final int targetPort;
  final List<InternetAddress> extraTargets;
  final bool enableBroadcast;
  final bool enableSweep;

  RawDatagramSocket? _socket;
  Advertisement? _ad;
  bool _browsing = false;
  Timer? _beaconTimer;
  Timer? _sweepTimer;
  final _out = StreamController<DiscoveredDevice>.broadcast();
  final _lastReply = <String, DateTime>{};

  @override
  Stream<DiscoveredDevice> get devices => _out.stream;

  Future<RawDatagramSocket> _ensureSocket() async {
    final existing = _socket;
    if (existing != null) return existing;
    RawDatagramSocket s;
    try {
      s = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        listenPort,
        reuseAddress: true,
        reusePort: !Platform.isWindows && !Platform.isAndroid,
      );
    } on SocketException catch (e) {
      _log.warning('Beacon port $listenPort unavailable ($e); using an ephemeral port');
      s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    }
    s.broadcastEnabled = true;
    s.listen((event) {
      if (event == RawSocketEvent.read) {
        Datagram? d;
        while ((d = s.receive()) != null) {
          _onDatagram(d!);
        }
      }
    });
    return _socket = s;
  }

  @override
  Future<void> startAdvertising(Advertisement ad) async {
    _ad = ad;
    await _ensureSocket();
    if (ad.hidden) {
      // Announce nothing; _onDatagram still answers paired devices.
      _beaconTimer?.cancel();
      _beaconTimer = null;
      _sweepTimer?.cancel();
      _sweepTimer = null;
      return;
    }
    _beaconTimer ??= Timer.periodic(beaconInterval, (_) => _beacon());
    if (enableSweep) _sweepTimer ??= Timer.periodic(sweepInterval, (_) => _sweep());
    _beacon();
    Timer(const Duration(seconds: 1), _sweep);
  }

  @override
  Future<void> stopAdvertising() async {
    _ad = null;
    _beaconTimer?.cancel();
    _beaconTimer = null;
    _sweepTimer?.cancel();
    _sweepTimer = null;
    if (!_browsing) _close();
  }

  @override
  Future<void> startBrowsing() async {
    _browsing = true;
    await _ensureSocket();
  }

  @override
  Future<void> stopBrowsing() async {
    _browsing = false;
    if (_ad == null) _close();
  }

  void _close() {
    _socket?.close();
    _socket = null;
  }

  Future<void> dispose() async {
    await stopAdvertising();
    await stopBrowsing();
    await _out.close();
  }

  void _send(List<int> data, InternetAddress to) {
    try {
      _socket?.send(data, to, targetPort);
    } on SocketException {
      // EPERM (no permission / iOS without entitlement) or unreachable: best effort.
    }
  }

  Future<void> _beacon() async {
    final ad = _ad;
    if (ad == null || ad.hidden || _socket == null) return;
    final data = Beacon.encode(ad);
    // Unicast, so these work even where broadcast is not allowed (iOS).
    final targets = <InternetAddress>{...extraTargets, ...rememberedHosts};
    if (enableBroadcast) {
      targets.add(InternetAddress('255.255.255.255'));
      for (final net in await localNetworks()) {
        targets.addAll(net.broadcastGuesses);
        targets.addAll(net.gatewayGuesses);
      }
      targets.addAll(await defaultGateways());
    }
    for (final t in targets) {
      _send(data, t);
    }
  }

  Future<void> _sweep() async {
    final ad = _ad;
    if (ad == null || ad.hidden || _socket == null || !enableSweep) return;
    final local = await localNetworks();
    // Not on any LAN (say, only mobile data): remembered networks are not
    // reachable from here.
    if (!local.any((n) => n.isPrivate)) return;
    final nets = [
      // Many interfaces (VMs, containers): don't sweep them all.
      if (local.length <= 4) ...local,
      ...rememberedNetworks(rememberedHosts, local),
    ];
    final data = Beacon.encode(ad);
    for (final net in nets) {
      for (final host in net.sweepTargets()) {
        _send(data, host);
      }
      // Spread the packets out a little.
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  void _onDatagram(Datagram d) {
    final b = Beacon.parse(d.data);
    final ad = _ad;
    if (b == null || (ad != null && b.id == ad.deviceId)) return;
    if (_browsing) {
      _out.add(DiscoveredDevice(
        deviceId: b.id,
        name: b.name,
        kind: b.kind,
        platform: b.platform,
        address: d.address,
        port: b.port,
        source: 'beacon',
      ));
    }
    // Answer directly so discovery works even if only one direction of
    // broadcast gets through. Rate-limited per sender. A hidden device answers
    // only the devices it is paired with.
    if (ad != null && !b.reply && (!ad.hidden || answerWhileHidden(b.id))) {
      final key = d.address.address;
      final now = DateTime.now();
      final last = _lastReply[key];
      if (last == null || now.difference(last) > const Duration(seconds: 2)) {
        _lastReply[key] = now;
        if (_lastReply.length > 512) _lastReply.clear();
        try {
          _socket?.send(Beacon.encode(ad, reply: true), d.address, d.port);
        } on SocketException {
          // ignore
        }
      }
    }
  }
}
