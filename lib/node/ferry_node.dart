import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:logging/logging.dart';

import '../core/constants.dart';
import '../data/database/database.dart';
import '../domain/models.dart';
import '../networking/connection/session.dart';
import '../networking/discovery/beacon_discovery.dart';
import '../networking/discovery/discovery_service.dart';
import '../networking/protocol/frame.dart';
import '../networking/protocol/messages.dart';
import '../networking/tls/tls_context.dart';
import '../security/device_identity.dart';
import '../security/pairing.dart';
import '../transfer_engine/file_names.dart';
import '../transfer_engine/lanes.dart';
import '../transfer_engine/transfer_manager.dart';

final _log = Logger('node');

int _now() => DateTime.now().millisecondsSinceEpoch;

/// Everything the UI needs to show about one device.
class PeerView {
  const PeerView({
    required this.deviceId,
    required this.name,
    required this.kind,
    required this.platform,
    required this.trusted,
    required this.connected,
    required this.nearby,
    required this.connecting,
    this.lastSeen,
    this.fingerprint,
  });
  final String deviceId;
  final String name;
  final String kind;
  final String platform;
  final bool trusted;
  final bool connected; // authenticated session is up
  final bool nearby; // seen by discovery recently
  final bool connecting;
  final int? lastSeen;
  final String? fingerprint;

  /// Paired and connected: files and notes go out right away.
  bool get ready => trusted && connected;
}

class NodeSettings {
  NodeSettings({required this.deviceName, this.askBeforeReceiving = false, this.visible = true});
  String deviceName;
  bool askBeforeReceiving;
  bool visible;
}

class _PairState {
  _PairState({required this.session, required this.initiator}) : nonce = randomNonce();
  final PeerSession session;
  final bool initiator;
  final Uint8List nonce;
  Uint8List? commit; // initiator: responder's commitment
  Uint8List? peerNonce;
  String? code;
  bool myConfirmed = false;
  bool peerConfirmed = false;
  Timer? timer;
}

class _Backoff {
  int failures = 0;
  DateTime next = DateTime.fromMillisecondsSinceEpoch(0);
  void fail() {
    failures++;
    final s = [2, 4, 8, 15, 30][failures.clamp(1, 5) - 1];
    next = DateTime.now().add(Duration(seconds: s));
  }
}

/// The application layer: owns identity, the TLS listener, discovery,
/// sessions, pairing and notes, and drives the [TransferManager].
///
/// Pure Dart (no Flutter), so the same object runs in the app and in tests.
class FerryNode {
  FerryNode({
    required this.db,
    required this.keyStore,
    required this.settings,
    required this.receiveDir,
    required this.kind,
    required this.platform,
    this.discoveries = const [],
    this.freeSpace,
    this.preferredPort = preferredTcpPort,
    this.bindAddress,
    this.chunkSize = defaultChunkSize,
    this.lanes = defaultLanes,
    this.laneChunk = laneChunkSize,
    this.laneMinBytes = defaultLaneMinBytes,
  });

  final FerryDatabase db;
  final KeyStore keyStore;
  final NodeSettings settings;
  String Function() receiveDir;
  final String kind;
  final String platform;
  final List<DiscoveryService> discoveries;
  final FreeSpaceProbe? freeSpace;
  final int preferredPort;
  final InternetAddress? bindAddress;
  final int chunkSize;

  /// Parallel data lanes for big files (0 keeps all file data on sessions).
  final int lanes;
  final int laneChunk;
  final int laneMinBytes;

  late final DeviceIdentity identity;
  late final TransferManager transfers;
  LanePool? _lanePool;

  /// Test hook.
  LanePool? get debugLanePool => _lanePool;
  final nearby = NearbyRegistry(expiry: peerExpiry);

  SecureServerSocket? _server;
  int _port = 0;
  int get port => _port;

  final _sessions = <String, PeerSession>{};
  final _pending = <PeerSession>{}; // untrusted or handshaking sessions
  final _dialing = <String, Future<PeerSession?>>{};

  /// Background dials to a paired device that discovery can't see, at the
  /// addresses where it was last reached. Usually the device is simply not
  /// around, so the UI doesn't show these as "Connecting…".
  final _quietDials = <String>{};

  /// Paired device id -> where it was last reached, most recent first
  /// (mirrors `devices.addresses`).
  var _remembered = <String, List<Endpoint>>{};
  final _backoff = <String, _Backoff>{};
  final _firstSeen = <String, DateTime>{};
  final _pairing = <String, _PairState>{};
  final _pairRequests = <String, List<DateTime>>{};
  final _inboundByIp = <String, List<DateTime>>{};
  Set<String> _trustedIds = {};
  List<DeviceRow> _deviceRows = [];

  final _events = StreamController<NodeEvent>.broadcast();
  final _peers = StreamController<List<PeerView>>.broadcast();
  final _subs = <StreamSubscription<Object?>>[];
  final _runs = <Future<void>>{};
  Timer? _tick;
  bool _started = false;
  bool _stopped = false;
  bool _stoppedHard = false;

  Stream<NodeEvent> get events => _events.stream;
  Stream<List<PeerView>> get peers => _peers.stream;
  List<PeerView> get peersNow => _buildPeers();
  String get deviceId => identity.deviceId;

  LocalProfile get profile =>
      LocalProfile(name: settings.deviceName, kind: kind, platform: platform, port: _port, lanes: _lanePool?.size ?? 0);

  Advertisement get _advertisement => Advertisement(
        deviceId: identity.deviceId,
        name: settings.deviceName,
        kind: kind,
        platform: platform,
        port: _port,
        hidden: !settings.visible,
      );

  final _lastPairing = <String, PairingProgressEvent>{};

  /// Latest pairing state per device, so a dialog that opens a frame late
  /// still shows the right stage.
  PairingProgressEvent? pairingState(String deviceId) => _lastPairing[deviceId];

  void _emit(NodeEvent e) {
    if (e is PairingProgressEvent) _lastPairing[e.deviceId] = e;
    if (e is PairingPromptEvent) _lastPairing.remove(e.deviceId);
    if (!_events.isClosed) _events.add(e);
  }

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  Future<void> start() async {
    if (_started) return;
    _started = true;
    identity = await DeviceIdentity.loadOrCreate(keyStore);
    final addr = bindAddress ?? InternetAddress.anyIPv4;
    if (lanes > 0) {
      // Workers start on first use.
      _lanePool = LanePool(
        size: lanes.clamp(1, maxLanes),
        certificatePem: identity.certificatePem,
        privateKeyPem: identity.privateKeyPem,
        bindAddress: addr,
      );
    }
    transfers = TransferManager(
      db: db,
      sessionFor: (id) {
        final s = _sessions[id];
        return s != null && !s.isClosed ? s : null;
      },
      receiveDir: () => receiveDir(),
      shouldAsk: (_) async => settings.askBeforeReceiving,
      emit: _emit,
      freeSpace: freeSpace,
      chunkSize: chunkSize,
      lanes: _lanePool,
      laneChunk: laneChunk,
      laneMinBytes: laneMinBytes,
    );
    await transfers.recover();

    final ctx = serverContext(identity);
    try {
      _server = await SecureServerSocket.bind(addr, preferredPort, ctx);
    } on SocketException {
      _server = await SecureServerSocket.bind(addr, 0, ctx);
    }
    _port = _server!.port;
    _server!.listen(_onInbound, onError: (Object e) => _log.fine('TLS accept failed: $e'));
    _log.info('Listening on ${addr.address}:$_port as ${identity.deviceId}');

    _subs.add(db.watchDevices().listen((rows) {
      _deviceRows = rows;
      _trustedIds = {for (final r in rows) if (r.isTrusted) r.id};
      _remembered = {
        for (final r in rows)
          if (r.isTrusted && r.addresses != null) r.id: RememberedAddresses.decode(r.addresses),
      };
      _shareRememberedHosts();
      _publishPeers();
    }));
    _subs.add(nearby.changes.listen((_) => _publishPeers()));
    for (final d in discoveries) {
      if (d is BeaconDiscovery) d.answerWhileHidden = (id) => _trustedIds.contains(id);
      _subs.add(d.devices.listen((dev) {
        if (dev.deviceId == identity.deviceId) return;
        // A device that just came back (or moved to a new address or port)
        // is worth dialing now, whatever earlier failures said.
        if (nearby.add(dev)) _backoff.remove(dev.deviceId);
      }));
      try {
        await d.startBrowsing();
        await d.startAdvertising(_advertisement);
      } catch (e) {
        _log.warning('Discovery ${d.runtimeType} unavailable: $e');
      }
    }
    _tick = Timer.periodic(const Duration(seconds: 2), (_) => _autoConnect());
  }

  Future<void> stop() async {
    if (_stopped || !_started) return;
    _stopped = true;
    _tick?.cancel();
    for (final s in _subs) {
      await s.cancel();
    }
    for (final d in discoveries) {
      try {
        await d.stopAdvertising();
        await d.stopBrowsing();
      } catch (_) {}
    }
    for (final s in [..._sessions.values, ..._pending]) {
      s.close(reason: 'shutdown');
    }
    // Let every session finish its cleanup (checkpoints, status updates)
    // before the transfer manager and the database go away.
    await Future.wait(_runs.toList()).timeout(const Duration(seconds: 5), onTimeout: () => const []);
    await _server?.close();
    _stoppedHard = true;
    await transfers.dispose();
    await _lanePool?.dispose();
    for (final p in _pairing.values) {
      p.timer?.cancel();
    }
    // Listeners may live in another zone (UI, tests); don't wait on them.
    unawaited(nearby.dispose());
    unawaited(_events.close());
    unawaited(_peers.close());
  }

  // ---------------------------------------------------------------------------
  // Peers
  // ---------------------------------------------------------------------------

  List<PeerView> _buildPeers() {
    final out = <String, PeerView>{};
    final near = {for (final n in nearby.all) n.deviceId: n};
    for (final r in _deviceRows) {
      final s = _sessions[r.id];
      final n = near[r.id];
      final connected = s != null && !s.isClosed;
      if (!r.isTrusted && !connected && n == null) continue; // forgotten and gone
      out[r.id] = PeerView(
        deviceId: r.id,
        name: r.name,
        kind: r.kind,
        platform: r.platform,
        trusted: r.isTrusted,
        connected: connected,
        nearby: n != null || connected,
        connecting: _dialing.containsKey(r.id) && !_quietDials.contains(r.id),
        lastSeen: r.lastSeen,
        fingerprint: r.fingerprint,
      );
    }
    for (final n in near.values) {
      if (out.containsKey(n.deviceId)) continue;
      out[n.deviceId] = PeerView(
        deviceId: n.deviceId,
        name: n.name,
        kind: n.kind,
        platform: n.platform,
        trusted: false,
        connected: false,
        nearby: true,
        connecting: _dialing.containsKey(n.deviceId),
      );
    }
    final list = out.values.toList()
      ..sort((a, b) {
        int rank(PeerView p) => p.ready ? 0 : p.trusted ? (p.nearby ? 1 : 2) : 3;
        final r = rank(a).compareTo(rank(b));
        return r != 0 ? r : a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
    return list;
  }

  void _publishPeers() {
    if (!_peers.isClosed) _peers.add(_buildPeers());
  }

  PeerSession? sessionFor(String deviceId) {
    final s = _sessions[deviceId];
    return s != null && !s.isClosed ? s : null;
  }

  // ---------------------------------------------------------------------------
  // Connections
  // ---------------------------------------------------------------------------

  Future<bool> _isTrusted(String id, Uint8List key) async {
    final row = await db.device(id);
    return row != null && row.isTrusted && row.publicKey == base64.encode(key);
  }

  void _onInbound(SecureSocket socket) {
    final ip = socket.remoteAddress.address;
    final now = DateTime.now();
    final hits = (_inboundByIp[ip] ??= [])..removeWhere((t) => now.difference(t) > const Duration(minutes: 1));
    hits.add(now);
    if (hits.length > maxConnectionsPerIpPerMinute) {
      _log.warning('Refusing connection from $ip (rate limit)');
      socket.destroy();
      return;
    }
    PeerSession.accept(socket: socket, me: identity, profile: profile, isTrusted: _isTrusted).then(
      (s) {
        if (s.peer.port != null) {
          nearby.add(DiscoveredDevice(
            deviceId: s.peer.deviceId,
            name: s.peer.name,
            kind: s.peer.kind,
            platform: s.peer.platform,
            address: s.remoteAddress,
            port: s.peer.port!,
            source: 'inbound',
          ));
        }
        return _register(s);
      },
      onError: (Object e) => _log.fine('Inbound handshake from $ip failed: $e'),
    );
  }

  /// Connects to a device we can see or, if it is paired, one we reached
  /// before (or returns the live session).
  Future<PeerSession?> ensureSession(String deviceId, {bool force = true}) async {
    final live = sessionFor(deviceId);
    if (live != null) return live;
    final inFlight = _dialing[deviceId];
    if (inFlight != null) {
      // Someone is waiting on this dial now, so show it.
      if (force && _quietDials.remove(deviceId)) _publishPeers();
      return inFlight;
    }
    final n = nearby[deviceId];
    final endpoints = _endpointsOf(deviceId, n);
    if (endpoints.isEmpty) return null;
    if (!force) {
      final b = _backoff[deviceId];
      if (b != null && DateTime.now().isBefore(b.next)) return null;
    }
    if (!force && n == null) _quietDials.add(deviceId);
    final f = _dial(deviceId, n?.name ?? _nameOf(deviceId), endpoints);
    _dialing[deviceId] = f;
    _publishPeers();
    try {
      return await f;
    } finally {
      _dialing.remove(deviceId);
      _quietDials.remove(deviceId);
      _publishPeers();
    }
  }

  /// Where to dial a device: where discovery sees it now (freshest first),
  /// then, for a paired device, where a session with it last came up.
  List<Endpoint> _endpointsOf(String deviceId, NearbyDevice? n) {
    final seen = <String>{};
    return [
      for (final e in [...?n?.bestEndpoints.take(4), ...?_remembered[deviceId]])
        if (seen.add('${e.address.address} ${e.port}')) e,
    ];
  }

  String _nameOf(String deviceId) {
    for (final r in _deviceRows) {
      if (r.id == deviceId) return r.name;
    }
    return deviceId;
  }

  Future<PeerSession?> _dial(String deviceId, String name, List<Endpoint> endpoints) async {
    for (final e in endpoints) {
      try {
        final s = await PeerSession.connect(
          address: e.address,
          port: e.port,
          me: identity,
          profile: profile,
          isTrusted: _isTrusted,
          expectedDeviceId: deviceId,
          timeout: const Duration(seconds: 4),
        );
        // Backoff is reset once the session proves healthy (see _onClosed),
        // so a peer that accepts and immediately drops us is not redialed in
        // a tight loop.
        await _register(s);
        return sessionFor(deviceId) ?? s;
      } catch (err) {
        _log.fine('Dial $name at ${e.address.address}:${e.port} failed: $err');
      }
    }
    (_backoff[deviceId] ??= _Backoff()).fail();
    return null;
  }

  /// The "Connect" button on a paired device: dials it right away, ignoring
  /// any backoff, wherever discovery sees it or it was last reached. True
  /// once a session is up.
  Future<bool> connectNow(String deviceId) async {
    _backoff.remove(deviceId);
    final s = await ensureSession(deviceId);
    return s != null && !s.isClosed;
  }

  /// Where a paired device was last reached, as "address:port", to prefill
  /// "Connect by address" when it can't be reached there any more.
  String? lastAddressOf(String deviceId) {
    final e = _remembered[deviceId]?.firstOrNull ?? nearby[deviceId]?.bestEndpoints.firstOrNull;
    if (e == null) return null;
    final a = e.address.type == InternetAddressType.IPv6 ? '[${e.address.address}]' : e.address.address;
    return '$a:${e.port}';
  }

  /// Remembers where a session with a paired device came up, so the two find
  /// each other again where discovery can't reach (another router's network)
  /// and after either one restarts. Only the last few addresses are kept.
  Future<void> _rememberAddress(PeerSession s) async {
    if (!s.trusted) return;
    // Inbound: the peer's address and the listening port from its hello.
    final port = s.isServer ? s.peer.port : s.remotePort;
    if (port == null || s.remoteAddress.isLinkLocal) return;
    final id = s.peer.deviceId;
    final e = (address: s.remoteAddress, port: port);
    final before = _remembered[id] ?? const <Endpoint>[];
    if (before.isNotEmpty && before.first.address.address == e.address.address && before.first.port == port) return;
    final after = RememberedAddresses.remember(before, e);
    _remembered = {..._remembered, id: after};
    _shareRememberedHosts();
    await db
        .updateDevice(id, DevicesCompanion(addresses: Value(RememberedAddresses.encode(after))))
        .catchError((Object err) => _log.warning('Could not save the address of ${s.peer.name}: $err'));
  }

  /// Forgets where an unpaired device was reached.
  void _dropAddresses(String deviceId) {
    if (_remembered.containsKey(deviceId)) {
      _remembered = {..._remembered}..remove(deviceId);
      _shareRememberedHosts();
    }
  }

  void _shareRememberedHosts() {
    final seen = <String>{};
    final hosts = [
      for (final list in _remembered.values)
        for (final e in list)
          if (seen.add(e.address.address)) e.address,
    ].take(16).toList();
    for (final d in discoveries) {
      if (d is BeaconDiscovery) d.rememberedHosts = hosts;
    }
  }

  /// Manual fallback for networks where discovery cannot work (VLANs, client
  /// isolation with port forwarding, and so on).
  Future<PeerView> connectManual(String host, int port) async {
    final addresses = InternetAddress.tryParse(host) != null
        ? [InternetAddress(host)]
        : await InternetAddress.lookup(host).timeout(const Duration(seconds: 5));
    Object? lastError;
    for (final a in addresses) {
      try {
        final s = await PeerSession.connect(
          address: a,
          port: port,
          me: identity,
          profile: profile,
          isTrusted: _isTrusted,
        );
        nearby.add(DiscoveredDevice(
          deviceId: s.peer.deviceId,
          name: s.peer.name,
          kind: s.peer.kind,
          platform: s.peer.platform,
          address: a,
          port: port,
          source: 'manual',
        ));
        await _register(s);
        return _buildPeers().firstWhere((p) => p.deviceId == s.peer.deviceId);
      } catch (e) {
        lastError = e;
      }
    }
    throw lastError ?? const SocketException('Could not connect');
  }

  /// Automatic connection management: trusted devices that show up are
  /// connected without any user action, with backoff on failure.
  void _autoConnect() {
    if (_stopped) return;
    nearby.tick();
    final now = DateTime.now();
    final visible = nearby.all;
    final visibleIds = {for (final n in visible) n.deviceId};
    _firstSeen.removeWhere((id, _) => !visibleIds.contains(id));
    for (final n in visible) {
      final first = _firstSeen.putIfAbsent(n.deviceId, () => now);
      if (!_trustedIds.contains(n.deviceId)) continue;
      if (sessionFor(n.deviceId) != null || _dialing.containsKey(n.deviceId)) continue;
      // Both sides may dial; the one with the larger id waits a moment so
      // the other usually wins and no duplicate connection is made.
      if (identity.deviceId.compareTo(n.deviceId) > 0 && now.difference(first) < const Duration(seconds: 4)) continue;
      ensureSession(n.deviceId, force: false).ignore();
    }
    // Paired devices that discovery can't see: broadcast and mDNS don't
    // cross routers, so try where each was last reached (with backoff).
    for (final id in _remembered.keys.toList()) {
      if (visibleIds.contains(id) || !_trustedIds.contains(id)) continue;
      if (sessionFor(id) != null || _dialing.containsKey(id)) continue;
      ensureSession(id, force: false).ignore();
    }
  }

  Future<void> _register(PeerSession s) async {
    if (_stopped) {
      s.close(reason: 'shutdown');
      return;
    }
    final id = s.peer.deviceId;
    final existingRow = await db.device(id);
    final now = _now();
    await db.upsertDevice(DevicesCompanion(
      id: Value(id),
      name: Value(s.peer.name),
      kind: Value(s.peer.kind),
      platform: Value(s.peer.platform),
      publicKey: Value(base64.encode(s.peer.publicKey)),
      fingerprint: Value(s.peer.fingerprint),
      isTrusted: Value(existingRow?.isTrusted ?? false),
      firstSeen: Value(existingRow?.firstSeen ?? now),
      lastSeen: Value(now),
      pairedAt: Value(existingRow?.pairedAt),
    ));

    // Trust must be mutual. If the peer forgot us, forget it too, so the UI
    // offers to pair again instead of failing silently.
    if (s.weTrust && !s.theyTrust) {
      await db.updateDevice(id, const DevicesCompanion(isTrusted: Value(false), addresses: Value(null)));
      _dropAddresses(id);
      s.weTrust = false;
      _emit(ToastEvent('${s.peer.name} no longer recognizes this device. Pair again to send files.'));
    }

    // One session per peer.
    final existing = sessionFor(id);
    if (existing != null) {
      if (_keepExisting(existing, s)) {
        s.close(reason: 'duplicate');
        return;
      }
      _log.info('Replacing the earlier session with ${s.peer.name}');
      existing.close(reason: 'replaced');
    }
    if (!s.trusted) {
      // Strangers may only pair, a few at a time, and not linger.
      if (_pending.length >= maxUntrustedSessions) {
        s.close(reason: 'busy');
        return;
      }
      _pending.add(s);
      Timer(untrustedSessionLifetime, () {
        if (!s.isClosed && !s.trusted && !_pairing.containsKey(id)) s.close(reason: 'idle');
      });
    }
    _sessions[id] = s;
    _publishPeers();
    _log.info('Connected to ${s.peer.name} (${s.trusted ? 'paired' : 'not paired'})');

    late final Future<void> run;
    run = s.run(_onFrame).whenComplete(() => _onClosed(s)).whenComplete(() => _runs.remove(run));
    _runs.add(run);
    if (s.trusted) await _onTrustedSession(s);
  }

  /// Picks which of two sessions with the same peer survives. Both devices
  /// must reach the same answer without talking to each other.
  ///
  /// A device dials only when it has no session with us. So a new session
  /// arriving while an older one is still registered means the older one is
  /// dead and nobody noticed yet: the peer restarted, slept or lost Wi-Fi
  /// without closing it. The newer session wins. Only when the two came up
  /// together, because both devices dialed at once, is the tie broken by who
  /// dialed: the session dialed by the smaller device id is kept.
  bool _keepExisting(PeerSession existing, PeerSession incoming) {
    final apart = incoming.established.difference(existing.established).abs();
    if (apart > simultaneousDialWindow) return false;
    final peerId = incoming.peer.deviceId;
    final preferredDialer = identity.deviceId.compareTo(peerId) < 0 ? identity.deviceId : peerId;
    String dialerOf(PeerSession x) => x.isServer ? peerId : identity.deviceId;
    return !(dialerOf(incoming) == preferredDialer && dialerOf(existing) != preferredDialer);
  }

  Future<void> _onTrustedSession(PeerSession s) async {
    _pending.remove(s);
    transfers.onSessionReady(s);
    await _flushNotes(s);
    await _rememberAddress(s);
  }

  Future<void> _onClosed(PeerSession s) async {
    _pending.remove(s);
    if (_stoppedHard) return;
    final id = s.peer.deviceId;
    if (identical(_sessions[id], s)) _sessions.remove(id);
    if (sessionFor(id) == null) {
      if (DateTime.now().difference(s.established) >= healthySession) {
        _backoff.remove(id); // a good connection dropped: reconnect at once
      } else if (!s.isServer) {
        // We dialed and the peer dropped us straight away (it kept another
        // session, or the link is flaky). Don't redial in a tight loop.
        (_backoff[id] ??= _Backoff()).fail();
      }
    }
    final ps = _pairing[id];
    if (ps != null && identical(ps.session, s)) {
      _endPairing(id, PairingStage.failed, 'The connection dropped.');
    }
    await transfers.onSessionClosed(s);
    if (!_stopped) {
      await db.updateDevice(id, DevicesCompanion(lastSeen: Value(_now()))).catchError((_) {});
      _publishPeers();
    }
  }

  // ---------------------------------------------------------------------------
  // Dispatch
  // ---------------------------------------------------------------------------

  Future<void> _onFrame(PeerSession s, Frame frame) async {
    if (frame is DataFrame) return transfers.handle(s, frame);
    final m = Message((frame as ControlFrame).body);
    if (TransferManager.handledTypes.contains(m.type)) return transfers.handle(s, frame);
    switch (m.type) {
      case Msg.pairingRequest:
        await _onPairingRequest(s);
      case Msg.pairingCommit:
        await _onPairingCommit(s, m);
      case Msg.pairingNonce:
        await _onPairingNonce(s, m);
      case Msg.pairingReveal:
        await _onPairingReveal(s, m);
      case Msg.pairingResponse:
        await _onPairingResponse(s, m);
      case Msg.unpair:
        await _onUnpair(s);
      case Msg.note:
        await _onNote(s, m);
      case Msg.noteAck:
        await db.customStatement(
          "UPDATE notes SET status = 'delivered', delivered_at = ? WHERE id = ? AND device_id = ? AND direction = 'send'",
          [_now(), m.id('noteId'), s.peer.deviceId],
        );
      case Msg.profile:
        await _onProfile(s, m);
      case Msg.error:
        _log.warning('${s.peer.name} reported: ${m.optStr('code')} ${m.optStr('message', max: 500)}');
      default:
        throw ProtocolException('unexpected', 'Unexpected ${m.type}');
    }
  }

  // ---------------------------------------------------------------------------
  // Pairing (see security/pairing.dart for the protocol)
  // ---------------------------------------------------------------------------

  /// Starts pairing with a nearby device. Progress arrives as
  /// [PairingProgressEvent]s; the user confirms with [answerPairing].
  Future<void> pair(String deviceId) async {
    final name = nearby[deviceId]?.name ?? (await db.device(deviceId))?.name ?? 'device';
    _emit(PairingProgressEvent(deviceId: deviceId, deviceName: name, stage: PairingStage.connecting));
    final s = await ensureSession(deviceId);
    if (s == null) {
      _emit(PairingProgressEvent(
        deviceId: deviceId,
        deviceName: name,
        stage: PairingStage.failed,
        message: 'Couldn’t reach $name. Check that Ferry is open on it, or start pairing from $name instead '
            '(a firewall may be blocking incoming connections here or there).',
      ));
      return;
    }
    if (s.trusted) {
      _emit(PairingProgressEvent(deviceId: deviceId, deviceName: s.peer.name, stage: PairingStage.accepted));
      return;
    }
    _pairing.remove(deviceId)?.timer?.cancel();
    final st = _PairState(session: s, initiator: true);
    _pairing[deviceId] = st;
    st.timer = Timer(pairingTimeout, () => _endPairing(deviceId, PairingStage.failed, 'Pairing timed out.', tell: true));
    await s.send({'type': Msg.pairingRequest});
  }

  /// The user compared the codes. Both devices must confirm.
  Future<void> answerPairing(String deviceId, bool accept) async {
    final st = _pairing[deviceId];
    if (st == null || st.code == null) return;
    await st.session.send({'type': Msg.pairingResponse, 'accepted': accept}).catchError((_) {});
    if (!accept) {
      _endPairing(deviceId, PairingStage.declined, 'You declined.');
      return;
    }
    st.myConfirmed = true;
    await _maybeFinishPairing(deviceId);
  }

  void _endPairing(String deviceId, PairingStage stage, String message, {bool tell = false}) {
    final st = _pairing.remove(deviceId);
    if (st == null) return;
    st.timer?.cancel();
    if (tell) {
      st.session.send({'type': Msg.pairingResponse, 'accepted': false}).ignore();
    }
    _emit(PairingProgressEvent(deviceId: deviceId, deviceName: st.session.peer.name, stage: stage, message: message));
    _emit(PairingPromptClosedEvent(deviceId));
  }

  Future<void> _onPairingRequest(PeerSession s) async {
    final id = s.peer.deviceId;
    final now = DateTime.now();
    final recent = (_pairRequests[id] ??= [])..removeWhere((t) => now.difference(t) > pairRequestWindow);
    recent.add(now);
    if (recent.length > maxPairRequestsPerWindow) {
      await s.send({'type': Msg.pairingResponse, 'accepted': false, 'reason': 'rate_limited'});
      return;
    }
    if (s.trusted) {
      await s.send({'type': Msg.pairingResponse, 'accepted': true});
      return;
    }
    _pairing.remove(id)?.timer?.cancel();
    final st = _PairState(session: s, initiator: false);
    _pairing[id] = st;
    st.timer = Timer(pairingTimeout, () => _endPairing(id, PairingStage.failed, 'Pairing timed out.', tell: true));
    final commit = pairingCommitment(responderNonce: st.nonce, responderKey: identity.publicKey, initiatorKey: s.peer.publicKey);
    await s.send({'type': Msg.pairingCommit, 'commit': b64(commit)});
  }

  Future<void> _onPairingCommit(PeerSession s, Message m) async {
    final st = _pairing[s.peer.deviceId];
    if (st == null || !st.initiator || !identical(st.session, s) || st.commit != null) return;
    st.commit = m.bytes('commit', length: 32);
    await s.send({'type': Msg.pairingNonce, 'nonce': b64(st.nonce)});
  }

  Future<void> _onPairingNonce(PeerSession s, Message m) async {
    final st = _pairing[s.peer.deviceId];
    if (st == null || st.initiator || !identical(st.session, s) || st.peerNonce != null) return;
    st.peerNonce = m.bytes('nonce', length: 32);
    await s.send({'type': Msg.pairingReveal, 'nonce': b64(st.nonce)});
    st.code = pairingCode(
      channelBinding: s.channelBinding,
      initiatorKey: s.peer.publicKey,
      responderKey: identity.publicKey,
      initiatorNonce: st.peerNonce!,
      responderNonce: st.nonce,
    );
    _emit(PairingPromptEvent(deviceId: s.peer.deviceId, deviceName: s.peer.name, kind: s.peer.kind, code: st.code!));
  }

  Future<void> _onPairingReveal(PeerSession s, Message m) async {
    final id = s.peer.deviceId;
    final st = _pairing[id];
    if (st == null || !st.initiator || !identical(st.session, s) || st.commit == null || st.peerNonce != null) return;
    final responderNonce = m.bytes('nonce', length: 32);
    final expected = pairingCommitment(responderNonce: responderNonce, responderKey: s.peer.publicKey, initiatorKey: identity.publicKey);
    if (!bytesEqual(expected, st.commit!)) {
      _endPairing(id, PairingStage.failed, 'Security check failed. Try again.', tell: true);
      return;
    }
    st.peerNonce = responderNonce;
    st.code = pairingCode(
      channelBinding: s.channelBinding,
      initiatorKey: identity.publicKey,
      responderKey: s.peer.publicKey,
      initiatorNonce: st.nonce,
      responderNonce: responderNonce,
    );
    _emit(PairingProgressEvent(deviceId: id, deviceName: s.peer.name, stage: PairingStage.showCode, code: st.code));
  }

  Future<void> _onPairingResponse(PeerSession s, Message m) async {
    final id = s.peer.deviceId;
    final st = _pairing[id];
    if (st == null || !identical(st.session, s)) return;
    if (!m.boolean('accepted')) {
      final reason = m.optStr('reason', max: 40);
      _endPairing(
        id,
        PairingStage.declined,
        reason == 'rate_limited' ? 'Too many tries. Wait a few minutes.' : '${s.peer.name} declined.',
      );
      return;
    }
    if (st.code == null) return; // confirmations only count after the code exchange
    st.peerConfirmed = true;
    await _maybeFinishPairing(id);
  }

  Future<void> _maybeFinishPairing(String id) async {
    final st = _pairing[id];
    if (st == null || !st.myConfirmed || !st.peerConfirmed) return;
    _pairing.remove(id);
    st.timer?.cancel();
    final s = st.session;
    s.weTrust = true;
    s.theyTrust = true;
    await db.updateDevice(id, DevicesCompanion(
      isTrusted: const Value(true),
      pairedAt: Value(_now()),
      publicKey: Value(base64.encode(s.peer.publicKey)),
      fingerprint: Value(s.peer.fingerprint),
    ));
    _trustedIds = {..._trustedIds, id};
    _emit(PairingProgressEvent(deviceId: id, deviceName: s.peer.name, stage: PairingStage.accepted));
    _emit(PairingPromptClosedEvent(id));
    _publishPeers();
    await _onTrustedSession(s);
  }

  /// Stops trusting a device and tells it so. History stays.
  Future<void> forget(String deviceId) async {
    await db.updateDevice(
        deviceId, const DevicesCompanion(isTrusted: Value(false), pairedAt: Value(null), addresses: Value(null)));
    _trustedIds = {..._trustedIds}..remove(deviceId);
    _dropAddresses(deviceId);
    for (final t in await db.unfinishedOutgoing(deviceId)) {
      for (final f in await db.filesOf(t.id)) {
        await transfers.cancel(f.id);
      }
    }
    final s = sessionFor(deviceId);
    if (s != null) {
      await s.send({'type': Msg.unpair}).catchError((_) {});
      s.close(reason: 'unpaired');
    }
    _publishPeers();
  }

  Future<void> _onUnpair(PeerSession s) async {
    await db.updateDevice(
        s.peer.deviceId, const DevicesCompanion(isTrusted: Value(false), pairedAt: Value(null), addresses: Value(null)));
    _trustedIds = {..._trustedIds}..remove(s.peer.deviceId);
    _dropAddresses(s.peer.deviceId);
    s.weTrust = false;
    s.theyTrust = false;
    _emit(ToastEvent('${s.peer.name} removed this device. Pair again to send files.'));
    _publishPeers();
  }

  // ---------------------------------------------------------------------------
  // Files and notes
  // ---------------------------------------------------------------------------

  /// Queues files for a paired device. They go out now if it is connected,
  /// otherwise automatically the next time it shows up.
  Future<String> sendFiles(String deviceId, List<SendSource> sources) async {
    if (!_trustedIds.contains(deviceId)) throw StateError('Pair with this device first.');
    final id = await transfers.queueSend(deviceId, sources);
    if (sessionFor(deviceId) == null) ensureSession(deviceId).ignore();
    return id;
  }

  Future<void> sendNote(String deviceId, String text) async {
    if (!_trustedIds.contains(deviceId)) throw StateError('Pair with this device first.');
    if (text.trim().isEmpty) throw ArgumentError('Write something first.');
    if (text.length > maxNoteChars) throw ArgumentError('That note is too long. Send it as a file instead.');
    final id = newId();
    await db.into(db.notes).insert(NotesCompanion.insert(
          id: id,
          deviceId: Value(deviceId),
          direction: Direction.send,
          body: text,
          status: 'pending',
          createdAt: _now(),
        ));
    final s = sessionFor(deviceId);
    if (s != null && s.trusted) {
      await _flushNotes(s);
    } else {
      ensureSession(deviceId).ignore();
    }
  }

  Future<void> _flushNotes(PeerSession s) async {
    final pending = await db.pendingNotes(s.peer.deviceId);
    _log.fine('Flushing ${pending.length} note(s) to ${s.peer.name}');
    for (final n in pending) {
      if (s.isClosed || !s.trusted) return;
      await s.send({'type': Msg.note, 'noteId': n.id, 'text': n.body, 'created': n.createdAt}).catchError((_) {});
    }
  }

  Future<void> _onNote(PeerSession s, Message m) async {
    final id = m.id('noteId');
    _log.fine('Note $id from ${s.peer.name}');
    final text = m.str('text', max: maxNoteChars);
    final existing = await (db.select(db.notes)..where((n) => n.id.equals(id))).getSingleOrNull();
    if (existing == null) {
      await db.into(db.notes).insert(NotesCompanion.insert(
            id: id,
            deviceId: Value(s.peer.deviceId),
            direction: Direction.receive,
            body: text,
            status: 'received',
            createdAt: _now(),
          ));
    } else if (existing.deviceId != s.peer.deviceId) {
      return; // someone else's id; ignore
    }
    await s.send({'type': Msg.noteAck, 'noteId': id});
  }

  Future<void> deleteNote(String noteId) => (db.delete(db.notes)..where((n) => n.id.equals(noteId))).go();

  // ---------------------------------------------------------------------------
  // Profile and settings
  // ---------------------------------------------------------------------------

  Future<void> rename(String name) async {
    final clean = cleanLabel(name, settings.deviceName);
    settings.deviceName = clean;
    await db.setSetting('device_name', clean);
    for (final s in _sessions.values.where((s) => !s.isClosed)) {
      s.send({'type': Msg.profile, 'name': clean, 'kind': kind}).ignore();
    }
    await _readvertise();
  }

  Future<void> setVisible(bool visible) async {
    settings.visible = visible;
    await db.setSetting('visible', '$visible');
    await _readvertise();
  }

  Future<void> setAskBeforeReceiving(bool ask) async {
    settings.askBeforeReceiving = ask;
    await db.setSetting('ask_before_receiving', '$ask');
  }

  Future<void> _readvertise() async {
    for (final d in discoveries) {
      try {
        await d.stopAdvertising();
        await d.startAdvertising(_advertisement);
      } catch (e) {
        _log.warning('Re-advertising failed: $e');
      }
    }
  }

  Future<void> _onProfile(PeerSession s, Message m) async {
    final name = cleanLabel(m.str('name', max: 200), s.peer.name);
    final k = m.str('kind', max: 20);
    s.peer = s.peer.copyWith(name: name, kind: const {'phone', 'tablet', 'computer'}.contains(k) ? k : s.peer.kind);
    await db.updateDevice(s.peer.deviceId, DevicesCompanion(name: Value(s.peer.name), kind: Value(s.peer.kind)));
  }

  /// Re-checks the network now (e.g. after the OS reports a Wi-Fi change, or
  /// the app comes back to the front). Earlier failures say nothing about
  /// the new network, so every device is retried at once.
  void networkChanged() {
    if (_stopped) return;
    _backoff.clear();
    for (final d in discoveries) {
      d.startAdvertising(_advertisement).ignore();
    }
    _autoConnect();
  }
}
