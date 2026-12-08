import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// What a device advertises. Only non-sensitive data: an opaque id derived
/// from its public key, the name the user chose, its kind and the TCP port.
/// Never file names, keys or account details.
class Advertisement {
  const Advertisement({
    required this.deviceId,
    required this.name,
    required this.kind,
    required this.platform,
    required this.port,
    this.hidden = false,
  });
  final String deviceId;
  final String name;
  final String kind;
  final String platform;
  final int port;

  /// "Visible to nearby devices" is off: announce nothing, but still answer
  /// devices we are paired with so they can find their way back.
  final bool hidden;
}

/// One sighting of a device on the network. Best-effort: appearing here does
/// not mean the device is reachable; a connection attempt decides that.
class DiscoveredDevice {
  const DiscoveredDevice({
    required this.deviceId,
    required this.name,
    required this.kind,
    required this.platform,
    required this.address,
    required this.port,
    required this.source,
  });
  final String deviceId;
  final String name;
  final String kind;
  final String platform;
  final InternetAddress address;
  final int port;
  final String source; // 'beacon' | 'mdns' | 'manual' | 'inbound'
}

abstract interface class DiscoveryService {
  Future<void> startAdvertising(Advertisement ad);
  Future<void> stopAdvertising();
  Future<void> startBrowsing();
  Future<void> stopBrowsing();

  Stream<DiscoveredDevice> get devices;
}

/// One way to reach a device: an address and the TCP port it advertised there.
typedef Endpoint = ({InternetAddress address, int port});

/// Where a paired device was last reached, as stored in `devices.addresses`:
/// JSON `[{"a": "192.168.3.100", "p": 48765}, …]`, most recent first.
abstract final class RememberedAddresses {
  static const max = 4;

  /// Tolerates anything: a damaged value only means nothing is remembered.
  static List<Endpoint> decode(String? json) {
    if (json == null || json.isEmpty) return const [];
    try {
      final list = jsonDecode(json);
      if (list is! List) return const [];
      final out = <Endpoint>[];
      for (final e in list.take(max)) {
        if (e is! Map) continue;
        final a = e['a'], p = e['p'];
        final address = a is String ? InternetAddress.tryParse(a) : null;
        if (address == null || p is! int || p < 1 || p > 65535) continue;
        out.add((address: address, port: p));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  static String encode(List<Endpoint> list) =>
      jsonEncode([for (final e in list.take(max)) {'a': e.address.address, 'p': e.port}]);

  /// [list] with [e] in front, without duplicates, at most [max] long.
  static List<Endpoint> remember(List<Endpoint> list, Endpoint e) => [
        e,
        ...list.where((x) => x.address.address != e.address.address || x.port != e.port),
      ].take(max).toList();
}

/// A device seen recently, merged across discovery methods.
class NearbyDevice {
  NearbyDevice(this.deviceId);
  final String deviceId;
  String name = '';
  String kind = 'computer';
  String platform = 'other';
  DateTime lastSeen = DateTime.fromMillisecondsSinceEpoch(0);

  /// "address port" -> sighting. A device that restarts on another port, or
  /// moves to another network, shows up as a new endpoint, and a stale one
  /// (say, an old port still cached by mDNS) ages out instead of replacing
  /// the fresh one.
  final Map<String, ({Endpoint endpoint, DateTime seen})> endpoints = {};

  List<({Endpoint endpoint, DateTime seen})> get _sorted => endpoints.values.toList()
    ..sort((a, b) {
      final v4a = a.endpoint.address.type == InternetAddressType.IPv4;
      final v4b = b.endpoint.address.type == InternetAddressType.IPv4;
      if (v4a != v4b) return v4a ? -1 : 1;
      return b.seen.compareTo(a.seen);
    });

  /// Freshest first; IPv4 before IPv6.
  List<Endpoint> get bestEndpoints => [for (final e in _sorted) e.endpoint];

  /// Port of the freshest sighting, or 0.
  int get port => endpoints.isEmpty ? 0 : _sorted.first.endpoint.port;
}

/// Merges sightings from every [DiscoveryService] and forgets devices that
/// stop showing up.
class NearbyRegistry {
  NearbyRegistry({this.expiry = const Duration(seconds: 16)});
  final Duration expiry;
  final Map<String, NearbyDevice> _devices = {};
  final _changes = StreamController<void>.broadcast();

  Stream<void> get changes => _changes.stream;

  List<NearbyDevice> get all {
    _expire();
    return _devices.values.toList();
  }

  NearbyDevice? operator [](String id) {
    _expire();
    return _devices[id];
  }

  /// Records a sighting. Returns true when it is a way to reach the device
  /// that was not known a moment ago (the device just appeared, came back,
  /// or now listens on another address or port).
  bool add(DiscoveredDevice d) {
    _expire();
    final now = DateTime.now();
    final existing = _devices[d.deviceId];
    final n = existing ?? (_devices[d.deviceId] = NearbyDevice(d.deviceId));
    final key = '${d.address.address} ${d.port}';
    final newEndpoint = !n.endpoints.containsKey(key);
    final changed = existing == null || n.name != d.name || newEndpoint;
    n
      ..name = d.name
      ..kind = d.kind
      ..platform = d.platform
      ..lastSeen = now;
    n.endpoints[key] = (endpoint: (address: d.address, port: d.port), seen: now);
    n.endpoints.removeWhere((_, e) => now.difference(e.seen) > expiry * 4);
    if (changed) _changes.add(null);
    return newEndpoint;
  }

  void _expire() {
    final now = DateTime.now();
    final before = _devices.length;
    _devices.removeWhere((_, d) => now.difference(d.lastSeen) > expiry);
    if (_devices.length != before) _changes.add(null);
  }

  void tick() => _expire();

  Future<void> dispose() => _changes.close();
}
