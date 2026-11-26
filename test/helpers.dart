import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:ferry/data/database/database.dart';
import 'package:ferry/domain/models.dart';
import 'package:ferry/networking/discovery/discovery_service.dart';
import 'package:ferry/node/ferry_node.dart';
import 'package:ferry/security/device_identity.dart';
import 'package:ferry/transfer_engine/transfer_manager.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

bool _logging = false;

/// A Ferry node on loopback with its own database, keys and folders.
class TestNode {
  TestNode._(this.name, this.dir, this.keys, this.dbFile, this.node, this.chunkSize, this.freeSpace, this.discoveries, this.lanes);

  final String name;
  final Directory dir;
  final MemoryKeyStore keys;
  final File dbFile;
  FerryNode node;
  final int chunkSize;
  final FreeSpaceProbe? freeSpace;
  final List<DiscoveryService> discoveries;
  final int lanes;
  final events = <NodeEvent>[];
  StreamSubscription<NodeEvent>? _sub;

  String get inbox => p.join(dir.path, 'inbox');
  String get id => node.deviceId;
  FerryDatabase get db => node.db;

  static Future<TestNode> create(
    String name, {
    int chunkSize = 256 * 1024,
    bool ask = false,
    FreeSpaceProbe? freeSpace,
    List<DiscoveryService> discoveries = const [],
    bool autoAcceptPairing = true,
    int lanes = 4,
  }) async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    if (Platform.environment['FERRY_LOG'] == '1' && !_logging) {
      _logging = true;
      Logger.root.level = Level.ALL;
      // ignore: avoid_print
      Logger.root.onRecord.listen((r) => print('${r.time.toIso8601String().substring(17)} [${r.loggerName}] ${r.message}${r.error != null ? ' ${r.error}' : ''}'));
    }
    final dir = await Directory.systemTemp.createTemp('ferry-$name-');
    final keys = MemoryKeyStore();
    final dbFile = File(p.join(dir.path, 'ferry.sqlite'));
    final t = TestNode._(name, dir, keys, dbFile, _build(name, dir, keys, dbFile, chunkSize, ask, freeSpace, discoveries, lanes),
        chunkSize, freeSpace, discoveries, lanes);
    await t._start(autoAcceptPairing);
    return t;
  }

  static FerryNode _build(String name, Directory dir, MemoryKeyStore keys, File dbFile, int chunkSize, bool ask,
          FreeSpaceProbe? freeSpace, List<DiscoveryService> discoveries, int lanes) =>
      FerryNode(
        db: FerryDatabase(NativeDatabase(dbFile)),
        keyStore: keys,
        settings: NodeSettings(deviceName: name, askBeforeReceiving: ask),
        receiveDir: () => p.join(dir.path, 'inbox'),
        kind: 'computer',
        platform: 'linux',
        bindAddress: InternetAddress.loopbackIPv4,
        preferredPort: 0,
        chunkSize: chunkSize,
        freeSpace: freeSpace,
        discoveries: discoveries,
        lanes: lanes,
        // Small lane chunks, so tests can catch a file part-way.
        laneChunk: chunkSize,
      );

  bool autoAccept = true;

  Future<void> _start(bool autoAcceptPairing) async {
    autoAccept = autoAcceptPairing;
    await node.start();
    node.transfers
      ..checkpointEveryBytes = 1024 * 1024
      ..checkpointEvery = const Duration(milliseconds: 200);
    _sub = node.events.listen((e) {
      events.add(e);
      if (!autoAccept) return;
      if (e is PairingPromptEvent) node.answerPairing(e.deviceId, true);
      if (e is PairingProgressEvent && e.stage == PairingStage.showCode) node.answerPairing(e.deviceId, true);
    });
  }

  /// Simulates the process dying and starting again with the same disk.
  Future<void> restart() async {
    await stop();
    node = _build(name, dir, keys, dbFile, chunkSize, node.settings.askBeforeReceiving, freeSpace, discoveries, lanes);
    await _start(autoAccept);
  }

  Future<void> stop() async {
    await _sub?.cancel();
    await node.stop();
    await node.db.close();
  }

  Future<void> dispose() async {
    try {
      await stop();
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  }

  Future<String> makeFile(String name, int size, {int seed = 7}) async {
    final f = File(p.join(dir.path, 'outbox', name));
    await f.parent.create(recursive: true);
    // One reused block, each write awaited: memory tests measure from here,
    // so making the file must not leave hundreds of MiB for the GC.
    final raf = await f.open(mode: FileMode.write);
    final r = Random(seed);
    final block = Uint8List(1 << 20);
    for (var i = 0; i < block.length; i++) {
      block[i] = r.nextInt(256);
    }
    var left = size;
    var n = 0;
    while (left > 0) {
      final take = min(left, block.length);
      // Vary each block so repeated content can't hide offset bugs.
      if (take >= 8) ByteData.sublistView(block).setUint64(0, n++);
      await raf.writeFrom(block, 0, take);
      left -= take;
    }
    await raf.close();
    return f.path;
  }

  Future<SendSource> source(String path, {List<String> dirs = const []}) async {
    final st = await File(path).stat();
    return SendSource(
      path: path,
      name: p.basename(path),
      size: st.size,
      modifiedMs: st.modified.millisecondsSinceEpoch,
      relativeDir: dirs,
    );
  }

  Future<List<TransferFileRow>> files() => db.select(db.transferFiles).get();
}

/// Connects [a] to [b] by address and pairs them, as a user would.
Future<void> connectAndPair(TestNode a, TestNode b) async {
  await a.node.connectManual('127.0.0.1', b.node.port);
  await a.node.pair(b.id);
  await waitFor(() => a.node.sessionFor(b.id)?.trusted == true && b.node.sessionFor(a.id)?.trusted == true,
      what: 'pairing');
}

Future<void> waitFor(FutureOr<bool> Function() cond, {Duration timeout = const Duration(seconds: 30), String what = 'condition'}) async {
  final end = DateTime.now().add(timeout);
  while (true) {
    if (await cond()) return;
    if (DateTime.now().isAfter(end)) throw TimeoutException('Timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

Future<String> statusOf(TestNode n, String fileId) async => (await n.db.file(fileId))?.status ?? 'missing';

/// A TCP relay that can silently stop forwarding without closing either side,
/// the way a connection looks when Wi-Fi drops or a phone powers off: no FIN,
/// no RST, just silence.
class Blackhole {
  Blackhole._(this._server);
  final ServerSocket _server;
  final _sockets = <Socket>[];
  bool _cut = false;

  int get port => _server.port;

  static Future<Blackhole> start(int targetPort) async {
    final b = Blackhole._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));
    b._server.listen((client) async {
      final upstream = await Socket.connect(InternetAddress.loopbackIPv4, targetPort);
      b._sockets.addAll([client, upstream]);
      void pipe(Socket from, Socket to) {
        from.listen(
          (d) {
            if (!b._cut) to.add(d);
          },
          onDone: () {
            if (!b._cut) to.destroy();
          },
          onError: (_) {},
          cancelOnError: true,
        );
      }

      pipe(client, upstream);
      pipe(upstream, client);
    });
    return b;
  }

  /// From now on nothing gets through in either direction, not even a close.
  void cut() => _cut = true;

  Future<void> close() async {
    for (final s in _sockets) {
      s.destroy();
    }
    await _server.close();
  }
}
