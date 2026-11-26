/// Parallel data lanes.
///
/// A lane is an extra TLS connection that carries part of one file's bytes.
/// Each lane is driven entirely by its own worker isolate: the TLS work,
/// reading or writing the file at the right offsets, and periodic fsyncs. The
/// UI isolate only receives progress messages. Counting chunks from the
/// starting offset, chunk j travels on lane j mod n, so n lanes run side by
/// side on n cores.
///
/// Why: Dart's TLS moves data through 8 KiB buffers with a round trip to the
/// IO thread for each one. A single connection driven from the UI isolate,
/// which is also busy drawing frames, tops out far below what Wi-Fi can carry.
///
/// Security: the device that dialed the control session also dials the
/// lanes, to the other device's lane listeners. It pins their certificate to
/// the one the session already authenticated (whose SHA-256 is the session's
/// channel binding), so a lane reaches the same device as the session. The
/// listening side admits a lane only with a fresh 32-byte token it sent over
/// the authenticated session, so only that device can open one.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:logging/logging.dart';

import '../core/constants.dart';
import '../networking/protocol/byte_reader.dart';
import '../networking/protocol/frame.dart';
import '../networking/protocol/frame_writer.dart';
import '../networking/protocol/messages.dart';
import '../security/device_identity.dart' show sha256Bytes;

final _log = Logger('lanes');

/// How long a listening lane waits for the other device to connect.
const laneConnectTimeout = Duration(seconds: 10);

bool isDiskFull(FileSystemException e) {
  final code = e.osError?.errorCode;
  if (code == null) return false;
  // ENOSPC (Linux, Android, macOS, iOS) and Windows ERROR_DISK_FULL / ERROR_HANDLE_DISK_FULL.
  return code == 28 || (Platform.isWindows && (code == 112 || code == 39));
}

enum LaneRole { send, receive }

/// Everything a worker needs to run one lane of one file.
class LaneSpec {
  const LaneSpec({
    required this.jobId,
    required this.role,
    required this.fileId,
    required this.path,
    required this.size,
    required this.offset,
    required this.chunk,
    required this.lanes,
    required this.lane,
    required this.token,
    this.host,
    this.port,
    this.certHash,
    required this.checkpointBytes,
    required this.checkpointMs,
    this.delayMs = 0,
  });

  final String jobId;
  final LaneRole role;
  final String fileId;
  final String path;
  final int size; // whole file
  final int offset; // first byte the lanes carry
  final int chunk;
  final int lanes; // n
  final int lane; // k: this lane carries chunks k, k+n, k+2n, ...
  final Uint8List token;

  /// Set when this side dials; null when it listens.
  final String? host;
  final int? port;
  final Uint8List? certHash;

  /// Receiver: fsync and report durable progress at least this often.
  final int checkpointBytes;
  final int checkpointMs;

  /// Test hook: pause after each chunk sent.
  final int delayMs;

  bool get dials => host != null;
  int start(int i) => offset + i * chunk;
  bool has(int i) => start(i) < size;
  int length(int i) => min(chunk, size - start(i));
}

/// How a lane ended. [code] is `ok`, `aborted`, `net`, `protocol`, `io`,
/// `changed` (sender: the file got shorter) or `no_space` (receiver).
class LaneOutcome {
  const LaneOutcome(this.ok, this.code, this.message);
  final bool ok;
  final String code;
  final String message;
  @override
  String toString() => ok ? 'ok' : '$code: $message';
}

/// The UI isolate's handle on one running lane.
class LaneJob {
  LaneJob._(this.spec);
  final LaneSpec spec;

  /// Sender: bytes handed to TLS. Receiver: bytes written.
  int bytes = 0;

  /// Receiver: chunks written, and chunks written and fsynced.
  int written = 0;
  int durable = 0;

  void Function()? onProgress;
  final _ended = Completer<LaneOutcome>();
  Future<LaneOutcome> get ended => _ended.future;
  bool get isEnded => _ended.isCompleted;
}

class _Worker {
  _Worker(this.isolate, this.port, this.listenPort, this.replies);
  final Isolate isolate;
  final SendPort port;
  final int listenPort;
  final ReceivePort replies;
}

/// A fixed set of lane workers, each with its own TLS listener. Worker k runs
/// lane k of every file, so the n lanes of a file always use n isolates.
class LanePool {
  LanePool({
    required this.size,
    required this.certificatePem,
    required this.privateKeyPem,
    required this.bindAddress,
  });

  final int size;
  final String certificatePem;
  final String privateKeyPem;
  final InternetAddress bindAddress;

  final _workers = <_Worker>[];
  final _jobs = <String, LaneJob>{};
  Future<bool>? _starting;
  bool _disposed = false;
  int _seq = 0;

  /// Listening port of each worker, in lane order.
  List<int> get ports => debugPorts ?? [for (final w in _workers) w.listenPort];

  /// Test hook: advertise these ports instead (to simulate lanes that a
  /// firewall blocks).
  List<int>? debugPorts;

  /// Starts the workers the first time; false if they cannot run here.
  Future<bool> ready() => _starting ??= _spawnAll();

  Future<bool> _spawnAll() async {
    try {
      final spawned = await Future.wait([for (var k = 0; k < size; k++) _spawn(k)]);
      if (_disposed) {
        for (final w in spawned) {
          w.isolate.kill(priority: Isolate.immediate);
          w.replies.close();
        }
        return false;
      }
      _workers.addAll(spawned);
      return true;
    } catch (e) {
      _log.warning('Data lanes unavailable: $e');
      return false;
    }
  }

  Future<_Worker> _spawn(int k) async {
    final replies = ReceivePort();
    final isolate = await Isolate.spawn(
      _laneMain,
      _WorkerArgs(replies.sendPort, certificatePem, privateKeyPem, bindAddress.address),
      debugName: 'lane$k',
    );
    final first = Completer<List<Object?>>();
    replies.listen((msg) {
      if (!first.isCompleted) {
        first.complete(msg as List<Object?>);
        return;
      }
      _onMessage(msg as List<Object?>);
    });
    final hello = await first.future.timeout(const Duration(seconds: 10));
    if (hello[0] != 'ready') {
      isolate.kill(priority: Isolate.immediate);
      replies.close();
      throw StateError('lane worker failed: ${hello.length > 1 ? hello[1] : hello[0]}');
    }
    return _Worker(isolate, hello[1] as SendPort, hello[2] as int, replies);
  }

  void _onMessage(List<Object?> msg) {
    final job = _jobs[msg[1] as String];
    if (job == null) return;
    switch (msg[0]) {
      case 'progress':
        job
          ..bytes = msg[2] as int
          ..written = msg[3] as int
          ..durable = msg[4] as int;
        job.onProgress?.call();
      case 'end':
        _jobs.remove(job.spec.jobId);
        if (!job._ended.isCompleted) job._ended.complete(LaneOutcome(msg[2] as bool, msg[3] as String, msg[4] as String));
    }
  }

  String newJobId() => 'j${++_seq}';

  /// Starts one lane. [ready] must have returned true.
  LaneJob start(LaneSpec spec) {
    final job = LaneJob._(spec);
    if (_disposed || spec.lane >= _workers.length) {
      job._ended.complete(const LaneOutcome(false, 'aborted', 'Lanes are shut down'));
      return job;
    }
    _jobs[spec.jobId] = job;
    _workers[spec.lane].port.send(spec);
    return job;
  }

  /// Stops a lane and waits until its worker has closed the file and socket.
  Future<LaneOutcome> abort(LaneJob job) {
    if (!job.isEnded && !_disposed) {
      _workers[job.spec.lane].port.send(['abort', job.spec.jobId]);
    }
    return job.ended;
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final pending = _jobs.values.toList();
    for (final j in pending) {
      _workers[j.spec.lane].port.send(['abort', j.spec.jobId]);
    }
    await Future.wait(pending.map((j) => j.ended)).timeout(const Duration(seconds: 3), onTimeout: () => const []);
    for (final j in _jobs.values) {
      if (!j._ended.isCompleted) j._ended.complete(const LaneOutcome(false, 'aborted', 'Lanes are shut down'));
    }
    _jobs.clear();
    for (final w in _workers) {
      w.isolate.kill(priority: Isolate.immediate);
      w.replies.close();
    }
    _workers.clear();
  }
}

// -----------------------------------------------------------------------------
// Worker isolate
// -----------------------------------------------------------------------------

class _WorkerArgs {
  const _WorkerArgs(this.toMain, this.certPem, this.keyPem, this.bindHost);
  final SendPort toMain;
  final String certPem;
  final String keyPem;
  final String bindHost;
}

Future<void> _laneMain(_WorkerArgs a) async {
  final inbox = ReceivePort();
  final SecureServerSocket server;
  try {
    final ctx = SecurityContext(withTrustedRoots: false)
      ..useCertificateChainBytes(utf8.encode(a.certPem))
      ..usePrivateKeyBytes(utf8.encode(a.keyPem));
    ctx.minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3;
    server = await SecureServerSocket.bind(a.bindHost, 0, ctx);
  } catch (e) {
    a.toMain.send(['failed', '$e']);
    inbox.close();
    return;
  }
  final w = _LaneWorker(a.toMain);
  server.listen(w.onAccept, onError: (Object _) {});
  a.toMain.send(['ready', inbox.sendPort, server.port]);
  await for (final msg in inbox) {
    if (msg is LaneSpec) {
      w.start(msg);
    } else if (msg is List && msg[0] == 'abort') {
      w.abort(msg[1] as String);
    }
  }
}

class _Aborted implements Exception {
  const _Aborted();
}

class _Running {
  _Running(this.spec);
  final LaneSpec spec;
  bool aborted = false;
  bool ended = false;
  Socket? socket;
  Timer? acceptTimer;
  int bytes = 0;
  int written = 0;
  int durable = 0;
  DateTime lastReport = DateTime.fromMillisecondsSinceEpoch(0);
}

class _LaneWorker {
  _LaneWorker(this.toMain);
  final SendPort toMain;
  final _jobs = <String, _Running>{};
  final _waitingForConnection = <String, _Running>{}; // base64 token -> job
  final _hitsByIp = <String, List<DateTime>>{};
  int _handshaking = 0;

  late final SecurityContext _clientContext = SecurityContext(withTrustedRoots: false)
    ..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3;

  void start(LaneSpec spec) {
    final j = _Running(spec);
    _jobs[spec.jobId] = j;
    if (spec.dials) {
      _dial(j);
    } else {
      _waitingForConnection[base64.encode(spec.token)] = j;
      j.acceptTimer = Timer(laneConnectTimeout, () => _end(j, false, 'net', 'The other device did not open its lane'));
    }
  }

  void abort(String jobId) {
    final j = _jobs[jobId];
    if (j == null) return;
    j.aborted = true;
    final s = j.socket;
    if (s != null) {
      s.destroy(); // pending reads and writes fail; _run reports the end
    } else if (!j.spec.dials) {
      _end(j, false, 'aborted', '');
    }
  }

  void onAccept(SecureSocket sock) {
    // Like the main listener: a few handshakes at a time, and a cap per
    // address, since anyone on the network can connect before the token
    // check.
    final ip = sock.remoteAddress.address;
    final now = DateTime.now();
    final hits = (_hitsByIp[ip] ??= [])..removeWhere((t) => now.difference(t) > const Duration(minutes: 1));
    hits.add(now);
    if (_hitsByIp.length > 256) _hitsByIp.removeWhere((k, _) => k != ip);
    if (_handshaking >= 16 || hits.length > maxConnectionsPerIpPerMinute * 2) {
      sock.destroy();
      return;
    }
    _handshaking++;
    var counted = true;
    void handshakeOver() {
      if (counted) _handshaking--;
      counted = false;
    }

    final reader = ByteReader(sock, readAhead: 1 << 20);
    () async {
      _Running? j;
      try {
        sock.setOption(SocketOption.tcpNoDelay, true);
        final f = await reader.readFrame(maxPayload: 0).timeout(const Duration(seconds: 10));
        if (f is! ControlFrame) throw const ProtocolException('unexpected', 'Expected lane_hello');
        final m = Message(f.body);
        if (m.type != Msg.laneHello) throw const ProtocolException('unexpected', 'Expected lane_hello');
        final key = base64.encode(m.bytes('token', length: 32));
        final candidate = _waitingForConnection[key];
        if (candidate == null || candidate.spec.lane != m.integer('lane', max: maxLanes) || candidate.spec.fileId != m.id('fileId')) {
          throw const ProtocolException('unknown_lane', 'No such lane');
        }
        _waitingForConnection.remove(key); // single use
        candidate.acceptTimer?.cancel();
        j = candidate;
      } catch (_) {
        handshakeOver();
        sock.destroy();
        await reader.cancel().catchError((_) {});
        return;
      }
      handshakeOver();
      await _run(j, sock, reader, FrameWriter(sock));
    }();
  }

  Future<void> _dial(_Running j) async {
    final spec = j.spec;
    try {
      final sock = await SecureSocket.connect(
        spec.host,
        spec.port!,
        context: _clientContext,
        // Only the certificate the session already authenticated.
        onBadCertificate: (c) => _hashMatches(c.der, spec.certHash!),
        timeout: const Duration(seconds: 6),
      );
      final cert = sock.peerCertificate;
      if (cert == null || !_hashMatches(cert.der, spec.certHash!)) {
        sock.destroy();
        throw const HandshakeException('The lane reached a different device');
      }
      if (j.aborted) {
        sock.destroy();
        throw const _Aborted();
      }
      sock.setOption(SocketOption.tcpNoDelay, true);
      final reader = ByteReader(sock, readAhead: 1 << 20);
      final writer = FrameWriter(sock);
      await writer.sendControl({
        'type': Msg.laneHello,
        'token': base64.encode(spec.token),
        'fileId': spec.fileId,
        'lane': spec.lane,
      });
      await _run(j, sock, reader, writer);
    } on _Aborted {
      _end(j, false, 'aborted', '');
    } catch (e) {
      _end(j, false, j.aborted ? 'aborted' : 'net', '$e');
    }
  }

  static bool _hashMatches(List<int> der, Uint8List expected) {
    final h = sha256Bytes(der);
    if (h.length != expected.length) return false;
    var diff = 0;
    for (var i = 0; i < h.length; i++) {
      diff |= h[i] ^ expected[i];
    }
    return diff == 0;
  }

  Future<void> _run(_Running j, Socket sock, ByteReader reader, FrameWriter writer) async {
    j.socket = sock;
    try {
      if (j.aborted) throw const _Aborted();
      if (j.spec.role == LaneRole.send) {
        await _send(j, reader, writer);
      } else {
        await _receive(j, reader, writer);
      }
      _end(j, true, 'ok', '');
    } on _Aborted {
      _end(j, false, 'aborted', '');
    } on _Changed catch (e) {
      _end(j, false, 'changed', e.message);
    } on FileSystemException catch (e) {
      _end(j, false, isDiskFull(e) ? 'no_space' : 'io', e.message);
    } on ProtocolException catch (e) {
      _end(j, false, j.aborted ? 'aborted' : 'protocol', e.message);
    } catch (e) {
      _end(j, false, j.aborted ? 'aborted' : 'net', '$e');
    } finally {
      writer.close();
      sock.destroy();
      await reader.cancel().catchError((_) {});
    }
  }

  Future<void> _send(_Running j, ByteReader reader, FrameWriter writer) async {
    final s = j.spec;
    final raf = await File(s.path).open();
    // Two buffers in turn: one being sent while the next chunk is read into
    // the other. A buffer is reused only after its send has been flushed.
    final buffers = [Uint8List(s.chunk), Uint8List(s.chunk)];
    var turn = 0;
    Future<Uint8List>? next;
    Future<Uint8List> readChunk(int i) async {
      final buf = buffers[turn];
      turn ^= 1;
      await raf.setPosition(s.start(i));
      final n = await raf.readInto(buf, 0, s.length(i));
      if (n != s.length(i)) throw const _Changed('The file got shorter while it was being sent.');
      return Uint8List.sublistView(buf, 0, n);
    }

    try {
      var i = s.lane;
      if (s.has(i)) next = readChunk(i);
      while (next != null) {
        final data = await next;
        next = null;
        final cur = i;
        i += s.lanes;
        if (s.has(i)) next = readChunk(i); // read ahead while this chunk is on the wire
        if (j.aborted) throw const _Aborted();
        await writer.sendData(fileId: s.fileId, chunkIndex: cur, offset: s.start(cur), payload: data);
        j.bytes += data.length;
        _report(j);
        if (s.delayMs > 0) await Future<void>.delayed(Duration(milliseconds: s.delayMs));
      }
      _report(j, force: true);
      // The receiver confirms once everything is on its disk.
      final f = await reader.readFrame(maxPayload: 0).timeout(const Duration(minutes: 2));
      if (f is! ControlFrame || f.body['type'] != Msg.laneEnd) {
        throw const ProtocolException('unexpected', 'Expected lane_end');
      }
    } finally {
      if (next != null) await next.then((_) {}, onError: (_) {});
      await raf.close();
    }
  }

  Future<void> _receive(_Running j, ByteReader reader, FrameWriter writer) async {
    final s = j.spec;
    // Append mode opens without truncating; every write is positioned.
    final raf = await File(s.path).open(mode: FileMode.append);
    // Two buffers in turn: the next chunk arrives in one while the other is
    // written. A buffer is refilled only after its write has finished.
    final buffers = [Uint8List(s.chunk), Uint8List(s.chunk)];
    var turn = 0;
    Future<void> writing = Future.value();
    var sinceSync = 0;
    var lastSync = DateTime.now();
    try {
      var i = s.lane;
      while (s.has(i)) {
        final start = s.start(i), len = s.length(i);
        final buf = buffers[turn];
        turn ^= 1;
        final f = await reader.readDataFrameInto(buf);
        if (f.fileId != s.fileId || f.offset != start || f.length != len) {
          throw ProtocolException('bad_chunk', 'Lane ${s.lane} expected $len bytes at $start');
        }
        await writing; // one write in flight while the next chunk arrives
        if (j.aborted) throw const _Aborted();
        writing = () async {
          await raf.setPosition(start);
          await raf.writeFrom(buf, 0, len);
          j.written++;
          j.bytes += len;
          sinceSync += len;
          if (sinceSync >= s.checkpointBytes || DateTime.now().difference(lastSync).inMilliseconds >= s.checkpointMs) {
            await raf.flush();
            j.durable = j.written;
            sinceSync = 0;
            lastSync = DateTime.now();
            _report(j, force: true);
          } else {
            _report(j);
          }
        }();
        i += s.lanes;
      }
      await writing;
      await raf.flush();
      j.durable = j.written;
      _report(j, force: true);
    } finally {
      await writing.then((_) {}, onError: (_) {});
      await raf.close();
    }
    await writer.sendControl({'type': Msg.laneEnd});
    // Let the sender read lane_end and hang up first, so closing here cannot
    // reset the connection under it.
    try {
      await reader.read(1).timeout(const Duration(seconds: 5));
    } catch (_) {}
  }

  void _report(_Running j, {bool force = false}) {
    final now = DateTime.now();
    if (!force && now.difference(j.lastReport).inMilliseconds < 50) return;
    j.lastReport = now;
    toMain.send(['progress', j.spec.jobId, j.bytes, j.written, j.durable]);
  }

  void _end(_Running j, bool ok, String code, String message) {
    if (j.ended) return;
    j.ended = true;
    j.acceptTimer?.cancel();
    _jobs.remove(j.spec.jobId);
    _waitingForConnection.removeWhere((_, v) => identical(v, j));
    toMain.send(['progress', j.spec.jobId, j.bytes, j.written, j.durable]);
    toMain.send(['end', j.spec.jobId, ok, code, message]);
  }
}

class _Changed implements Exception {
  const _Changed(this.message);
  final String message;
}
