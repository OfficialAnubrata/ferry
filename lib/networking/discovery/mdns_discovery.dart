import 'dart:async';
import 'dart:io';

import 'package:bonsoir/bonsoir.dart';
import 'package:logging/logging.dart';

import '../../core/constants.dart';
import '../../transfer_engine/file_names.dart';
import 'discovery_service.dart';

final _log = Logger('mdns');
final _idPattern = RegExp(r'^[0-9a-f]{24}$');

/// mDNS / DNS-SD via Bonsoir: NsdManager (Android), Bonjour (iOS, macOS),
/// Avahi over D-Bus (Linux) and the Windows DNS-SD API.
///
/// On Linux it needs avahi-daemon running; if it is missing this service
/// reports the error once and Ferry continues with beacon discovery.
class MdnsDiscovery implements DiscoveryService {
  BonsoirBroadcast? _broadcast;
  BonsoirDiscovery? _discovery;
  StreamSubscription<BonsoirDiscoveryEvent>? _sub;
  String? _ownId;
  final _out = StreamController<DiscoveredDevice>.broadcast();

  @override
  Stream<DiscoveredDevice> get devices => _out.stream;

  @override
  Future<void> startAdvertising(Advertisement ad) async {
    await stopAdvertising();
    _ownId = ad.deviceId;
    if (ad.hidden) return; // mDNS answers everyone, so a hidden device stays quiet
    // Instance names must be unique on the link, so add a short id suffix.
    final service = BonsoirService(
      name: '${ad.name} · ${ad.deviceId.substring(0, 4)}',
      type: mdnsServiceType,
      port: ad.port,
      attributes: {
        'v': '$protocolVersion',
        'id': ad.deviceId,
        'kind': ad.kind,
        'plat': ad.platform,
        'name': ad.name,
      },
    );
    final b = BonsoirBroadcast(service: service, printLogs: false);
    await b.initialize();
    await b.start();
    _broadcast = b;
  }

  @override
  Future<void> stopAdvertising() async {
    final b = _broadcast;
    _broadcast = null;
    if (b != null) await b.stop();
  }

  @override
  Future<void> startBrowsing() async {
    if (_discovery != null) return;
    final d = BonsoirDiscovery(type: mdnsServiceType, printLogs: false);
    await d.initialize();
    _sub = d.eventStream?.listen((event) {
      switch (event) {
        case BonsoirDiscoveryServiceFoundEvent():
          event.service.resolve(d.serviceResolver);
        case BonsoirDiscoveryServiceResolvedEvent():
          _emit(event.service);
        case BonsoirDiscoveryServiceUpdatedEvent():
          _emit(event.service);
        default:
          break;
      }
    }, onError: (Object e) => _log.warning('mDNS browse error: $e'));
    await d.start();
    _discovery = d;
  }

  void _emit(BonsoirService s) {
    final attrs = s.attributes;
    final id = attrs['id'];
    if (id == null || !_idPattern.hasMatch(id) || id == _ownId) return;
    if (s.port < 1 || s.port > 65535) return;
    for (final host in s.hostAddresses) {
      final addr = InternetAddress.tryParse(host);
      if (addr == null || addr.isLinkLocal && addr.type == InternetAddressType.IPv6) continue;
      _out.add(DiscoveredDevice(
        deviceId: id,
        name: cleanLabel(attrs['name'] ?? s.name, 'Device'),
        kind: const {'phone', 'tablet', 'computer'}.contains(attrs['kind']) ? attrs['kind']! : 'computer',
        platform: (attrs['plat'] ?? 'other').length <= 20 ? attrs['plat'] ?? 'other' : 'other',
        address: addr,
        port: s.port,
        source: 'mdns',
      ));
    }
  }

  @override
  Future<void> stopBrowsing() async {
    await _sub?.cancel();
    _sub = null;
    final d = _discovery;
    _discovery = null;
    if (d != null) await d.stop();
  }
}
