import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:logging/logging.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;

import '../core/constants.dart';
import '../data/database/database.dart';
import '../domain/models.dart';
import '../networking/connection/session.dart';
import '../networking/protocol/frame.dart';
import '../networking/protocol/messages.dart';
import '../security/pairing.dart' show randomNonce;
import 'file_names.dart';
import 'integrity_checker.dart';
import 'lanes.dart';

export 'lanes.dart' show isDiskFull;

final _log = Logger('transfers');

int _now() => DateTime.now().millisecondsSinceEpoch;

String newId() {
  final b = randomNonce().sublist(0, 12);
  return b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
}

/// Returns free bytes at a path, or null when the platform cannot tell.
typedef FreeSpaceProbe = Future<int?> Function(String directory);

/// The receiver reads back what it wrote and hashes it in steps of this size.
const _hashStep = 8 * 1024 * 1024;

/// One file being received. Kept in memory across short disconnections so a
/// network blip does not force re-hashing gigabytes on resume.
class _Incoming {
  _Incoming({
    required this.fileId,
    required this.transferId,
    required this.deviceId,
    required this.size,
    required this.tempPath,
    required this.raf,
    required this.hasher,
    required int offset,
  })  : next = offset,
        written = offset,
        durable = offset;
  final String fileId;
  final String transferId;
  final String deviceId;
  final int size;
  final String tempPath;
  final RandomAccessFile raf;
  final Hasher hasher;

  /// Where the next data frame on the session must start. Runs ahead of
  /// [written] by the writes still queued for the disk.
  int next;

  /// Every byte below this is in the partial file.
  int written;

  /// ... and fsynced, with the offset persisted: where a restart resumes.
  int durable;

  /// Bytes fed to [hasher], read back from the partial file.
  int hashed = 0;
  Future<void> hashing = Future.value();
  Future<void> persisting = Future.value();

  int sinceCheckpoint = 0;
  DateTime lastCheckpoint = DateTime.now();
  int queuedWrites = 0;
  bool verifying = false;
  Completer<void> verified = Completer<void>()..complete();
  PeerSession? session;
  Future<void> lock = Future.value();
  _LaneRecv? lanes;
}

/// Lanes delivering one incoming file.
class _LaneRecv {
  _LaneRecv({required this.id, required this.start, required this.chunk, required this.n, required this.size});
  final String id;
  final int start, chunk, n, size;
  final jobs = <LaneJob>[];

  /// Set when this side stops them (cancel, disconnect, a new attempt).
  bool stopping = false;

  /// Completes once every lane has ended: true if every byte arrived.
  final done = Completer<bool>();

  /// End of the contiguous run of chunks from [start] for which [chunks]
  /// (chunks written, or chunks fsynced, per lane) says they are there.
  int contiguous(int Function(LaneJob) chunks) {
    if (jobs.length < n) return start;
    final counts = [for (final j in jobs) chunks(j)];
    final total = (size - start + chunk - 1) ~/ chunk;
    var i = counts.reduce(min) * n;
    while (i < total && counts[i % n] > i ~/ n) {
      i++;
    }
    return min(size, start + i * chunk);
  }
}

/// SHA-256 of a file being sent, computed from the file on a worker while
/// its bytes go out, so hashing never holds up the network. Kept across
/// pauses and reconnects.
class _OutgoingHash {
  _OutgoingHash._(this._hasher, this.digest);

  factory _OutgoingHash.start(String path, int size) {
    final h = Hasher.start(fileSize: size);
    final digest = h.then((x) async {
      await x.addRange(path, 0, size);
      return x.finish();
    });
    h.ignore();
    digest.ignore();
    return _OutgoingHash._(h, digest);
  }

  final Future<Hasher> _hasher;
  final Future<String> digest;

  void dispose() => _hasher.then((h) => h.dispose(), onError: (_) {}).ignore();
}

/// Lets user actions and the receiver's messages stop a file mid-send.
class _Stop {
  final _done = Completer<String>();
  String? _reason;
  Message? message;

  /// The lane attempt in progress, so a stale lane_abort is ignored.
  String? lanesId;

  Future<String> get future => _done.future;
  String? get reason => _reason;

  /// [reason] is `pause`, `cancel`, `result` (the receiver answered early,
  /// with [m]) or `lanes` (the receiver's lanes failed).
  void fire(String reason, [Message? m]) {
    if (_done.isCompleted) return;
    _reason = reason;
    message = m;
    _done.complete(reason);
  }
}

/// How the data phase of one attempt at a file ended.
enum _Sent { all, paused, ended, lanesFailed }

class _Live {
  _Live(this.size);
  final int size;
  int bytes = 0;
  final samples = <(int, int)>[]; // (ms, bytes)

  void update(int value) {
    bytes = value;
    final t = _now();
    samples.add((t, value));
    while (samples.length > 2 && t - samples.first.$1 > 4000) {
      samples.removeAt(0);
    }
  }

  double get rate {
    if (samples.length < 2) return 0;
    final (t0, b0) = samples.first;
    final (t1, b1) = samples.last;
    if (_now() - t1 > 3000 || t1 <= t0) return 0;
    return max(0, (b1 - b0) / ((t1 - t0) / 1000));
  }
}

class _SessionGone implements Exception {
  const _SessionGone();
}

/// Waits for a specific reply on a specific session; fails if it closes.
class _Waiters {
  final _map = <String, (PeerSession, Completer<Message>)>{};

  Future<Message> wait(PeerSession s, String key) {
    final c = Completer<Message>();
    // A reply nobody awaits any more (the sender gave up first) must not
    // surface as an uncaught error.
    c.future.ignore();
    _map[key]?.$2.completeError(const _SessionGone());
    _map[key] = (s, c);
    if (s.isClosed) {
      _map.remove(key);
      return Future.error(const _SessionGone());
    }
    return c.future;
  }

  bool complete(String key, Message m) {
    final w = _map.remove(key);
    if (w == null) return false;
    w.$2.complete(m);
    return true;
  }

  void failSession(PeerSession s) {
    final keys = [for (final e in _map.entries) if (identical(e.value.$1, s)) e.key];
    for (final k in keys) {
      _map.remove(k)!.$2.completeError(const _SessionGone());
    }
  }
}

/// Sends and receives files over authenticated sessions, with persistence,
/// resume and integrity checks. Has no Flutter dependency.
///
/// Big files travel on parallel data lanes (see lanes.dart) when both
/// devices support them; everything else, and the fallback when lanes cannot
/// connect, goes over the session itself. Both paths are pipelined: the
/// sender reads ahead while a chunk is on the wire, the receiver keeps
/// reading while the disk catches up, and both hash off the critical path.
class TransferManager {
  TransferManager({
    required this.db,
    required this.sessionFor,
    required this.receiveDir,
    required this.shouldAsk,
    required this.emit,
    this.freeSpace,
    this.chunkSize = defaultChunkSize,
    this.lanes,
    this.laneChunk = laneChunkSize,
    this.laneMinBytes = defaultLaneMinBytes,
  });

  final FerryDatabase db;
  final PeerSession? Function(String deviceId) sessionFor;
  final String Function() receiveDir;
  final Future<bool> Function(String deviceId) shouldAsk;
  final void Function(NodeEvent) emit;
  final FreeSpaceProbe? freeSpace;
  final int chunkSize;
  final LanePool? lanes;
  final int laneChunk;
  final int laneMinBytes;

  /// Durability policy: fsync + persist the resume offset this often.
  int checkpointEveryBytes = checkpointBytes;
  Duration checkpointEvery = checkpointInterval;

  /// Test hook: slows sending so tests can interrupt a transfer on loopback.
  /// Lanes are slowed so that all of them together keep about this pace.
  Duration debugChunkDelay = Duration.zero;

  final _waiters = _Waiters();
  final _pumping = <String>{};
  final _pumpAgain = <String>{};
  final _accepted = Expando<Set<String>>();
  final _lanesBroken = Expando<bool>();
  final _pausedOut = <String>{};
  final _cancelledOut = <String>{};
  final _stops = <String, _Stop>{};
  final _outHashes = <String, _OutgoingHash>{};
  final _retries = <String, int>{};
  final _incoming = <String, _Incoming>{};
  final _live = <String, _Live>{};
  final _progress = StreamController<Map<String, FileProgress>>.broadcast();
  Timer? _progressTimer;
  bool _disposed = false;

  Stream<Map<String, FileProgress>> get progress => _progress.stream;

  Map<String, FileProgress> get progressSnapshot => {
        for (final e in _live.entries) e.key: FileProgress(bytes: e.value.bytes, rate: e.value.rate, size: e.value.size),
      };

  String get partialDir => p.join(receiveDir(), '.ferry-partial');

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  /// After a restart nothing is in flight: put interrupted work back in line
  /// and drop partial files nobody references.
  Future<void> recover() async {
    await db.customStatement(
      "UPDATE transfer_files SET status = 'queued' WHERE status IN ('active', 'verifying')",
    );
    await db.customStatement(
      "UPDATE transfer_files SET status = 'queued' WHERE status = 'awaiting' AND transfer_id IN "
      "(SELECT id FROM transfers WHERE direction = 'send')",
    );
    await db.customStatement(
      "UPDATE transfers SET status = 'queued' WHERE status IN ('active', 'awaiting') AND direction = 'send'",
    );
    await cleanupPartials();
    var idle = true;
    _progressTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (!_progress.hasListener) return;
      // One empty update after the last file, so listeners (the screen and
      // Wi-Fi locks) learn that nothing is moving any more.
      if (_live.isEmpty && idle) return;
      idle = _live.isEmpty;
      _progress.add(progressSnapshot);
    });
  }

  /// Deletes partial files that no unfinished transfer needs.
  Future<int> cleanupPartials() async {
    final dir = Directory(partialDir);
    if (!await dir.exists()) return 0;
    final keep = <String>{};
    for (final t in await db.unfinishedIncoming()) {
      for (final f in await db.filesOf(t.id)) {
        if (f.tempPath != null) keep.add(p.normalize(f.tempPath!));
      }
    }
    var removed = 0;
    await for (final e in dir.list()) {
      if (e is File && !keep.contains(p.normalize(e.path)) && !_incoming.values.any((s) => s.tempPath == e.path)) {
        try {
          await e.delete();
          removed++;
        } catch (_) {}
      }
    }
    return removed;
  }

  Future<void> dispose() async {
    _disposed = true;
    _progressTimer?.cancel();
    for (final st in _incoming.values.toList()) {
      final l = st.lanes;
      if (l != null) await _stopLanes(st, l).timeout(const Duration(seconds: 3), onTimeout: () {});
      await st.lock;
      await _checkpoint(st, send: false).catchError((_) {});
      await st.raf.close().catchError((_) => st.raf);
      st.hasher.dispose();
    }
    _incoming.clear();
    for (final h in _outHashes.values) {
      h.dispose();
    }
    _outHashes.clear();
    unawaited(_progress.close());
  }

  void onSessionReady(PeerSession s) {
    if (s.trusted) kick(s.peer.deviceId);
  }

  Future<void> onSessionClosed(PeerSession s) async {
    _waiters.failSession(s);
    for (final st in _incoming.values.where((x) => identical(x.session, s) && !x.verifying).toList()) {
      st.session = null;
      final l = st.lanes;
      if (l != null) await _stopLanes(st, l);
      await _withLock(st, () => _checkpoint(st, send: false)).catchError((_) {});
      // A new session may already have picked the file up again.
      if (st.session == null) {
        await db.updateFile(st.fileId, const TransferFilesCompanion(status: Value(FileStatus.queued)));
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Sending
  // ---------------------------------------------------------------------------

  Future<String> queueSend(String deviceId, List<SendSource> sources) async {
    if (sources.isEmpty) throw ArgumentError('Nothing to send');
    if (sources.length > maxFilesPerTransfer) throw ArgumentError('Too many files');
    final transferId = newId();
    final now = _now();
    await db.transaction(() async {
      await db.into(db.transfers).insert(TransfersCompanion.insert(
            id: transferId,
            deviceId: Value(deviceId),
            direction: Direction.send,
            status: TransferStatus.queued,
            totalBytes: sources.fold(0, (a, s) => a + s.size),
            createdAt: now,
          ));
      var i = 0;
      for (final s in sources) {
        await db.into(db.transferFiles).insert(TransferFilesCompanion.insert(
              id: newId(),
              transferId: transferId,
              position: i++,
              filename: safeFileName(s.name),
              relativeDir: Value(s.relativeDir.isEmpty ? null : s.relativeDir.join('/')),
              fileSize: s.size,
              mimeType: Value(s.mime ?? lookupMimeType(s.name)),
              sourcePath: Value(s.path),
              sourceModified: Value(s.modifiedMs),
              status: FileStatus.queued,
              createdAt: now,
            ));
      }
    });
    kick(deviceId);
    return transferId;
  }

  /// Starts (or restarts) the sequential send loop for a device.
  void kick(String deviceId) {
    if (_disposed) return;
    if (_pumping.contains(deviceId)) {
      _pumpAgain.add(deviceId);
      return;
    }
    _pumping.add(deviceId);
    _pump(deviceId).catchError((Object e, StackTrace st) {
      if (e is! _SessionGone) _log.warning('Send loop for $deviceId stopped', e, st);
    }).whenComplete(() {
      _pumping.remove(deviceId);
      if (_pumpAgain.remove(deviceId)) kick(deviceId);
    });
  }

  Future<void> _pump(String deviceId) async {
    final s = sessionFor(deviceId);
    if (s == null || !s.trusted || s.isClosed) return;
    try {
      for (final t in await db.unfinishedOutgoing(deviceId)) {
        if (s.isClosed) return;
        await _runOutgoing(s, t);
      }
    } on _SessionGone {
      await _requeueOutgoing(deviceId);
    } on SocketException {
      await _requeueOutgoing(deviceId);
    }
  }

  Future<void> _requeueOutgoing(String deviceId) async {
    for (final t in await db.unfinishedOutgoing(deviceId)) {
      await db.updateTransfer(t.id, const TransfersCompanion(status: Value(TransferStatus.queued)));
      for (final f in await db.filesOf(t.id)) {
        if (f.status == FileStatus.active || f.status == FileStatus.awaiting || f.status == FileStatus.verifying) {
          await db.updateFile(f.id, const TransferFilesCompanion(status: Value(FileStatus.queued)));
        }
      }
    }
  }

  Future<void> _runOutgoing(PeerSession s, TransferRow t) async {
    var files = await db.filesOf(t.id);
    bool sendable(TransferFileRow f) => !FileStatus.finished.contains(f.status) && f.status != FileStatus.paused;
    if (!files.any(sendable)) return _settle(t.id);

    final accepted = _accepted[s] ??= <String>{};
    if (!accepted.contains(t.id)) {
      await db.updateTransfer(t.id, const TransfersCompanion(status: Value(TransferStatus.awaiting)));
      for (final f in files.where(sendable)) {
        await db.updateFile(f.id, const TransferFilesCompanion(status: Value(FileStatus.awaiting)));
      }
      final reply = _waiters.wait(s, 'offer:${t.id}');
      await s.send({
        'type': Msg.transferRequest,
        'transferId': t.id,
        'totalBytes': t.totalBytes,
        'files': [
          for (final f in files)
            {
              'fileId': f.id,
              'name': f.filename,
              'size': f.fileSize,
              if (f.mimeType != null) 'mime': f.mimeType,
              if (f.relativeDir != null) 'path': f.relativeDir!.split('/'),
            },
        ],
      });
      final m = await reply;
      if (m.type == Msg.transferReject) {
        final reason = m.optStr('reason', max: 40) ?? 'declined';
        final status = reason == 'cancelled' ? FileStatus.cancelled : FileStatus.rejected;
        for (final f in files.where((f) => !FileStatus.finished.contains(f.status))) {
          await db.updateFile(f.id, TransferFilesCompanion(status: Value(status), error: Value(_rejectText(reason, s))));
        }
        await _settle(t.id);
        emit(ToastEvent('${s.peer.name} ${reason == 'no_space' ? 'has no room for' : 'declined'} '
            '${files.length == 1 ? '“${files.first.filename}”' : '${files.length} files'}.', isError: true));
        return;
      }
      for (final id in m.strings('done', max: maxFilesPerTransfer, maxLen: 64)) {
        if (files.any((f) => f.id == id)) {
          await db.updateFile(id, TransferFilesCompanion(status: const Value(FileStatus.done), completedAt: Value(_now())));
        }
      }
      for (final id in m.strings('cancelled', max: maxFilesPerTransfer, maxLen: 64)) {
        if (files.any((f) => f.id == id)) {
          await db.updateFile(id, const TransferFilesCompanion(status: Value(FileStatus.cancelled)));
        }
      }
      accepted.add(t.id);
      await db.updateTransfer(t.id, const TransfersCompanion(status: Value(TransferStatus.active)));
      files = await db.filesOf(t.id);
      for (final f in files.where((f) => f.status == FileStatus.awaiting)) {
        await db.updateFile(f.id, const TransferFilesCompanion(status: Value(FileStatus.queued)));
      }
      files = await db.filesOf(t.id);
    }

    for (final f in files) {
      if (s.isClosed) throw const _SessionGone();
      final fresh = await db.file(f.id);
      if (fresh == null || !sendable(fresh)) continue;
      await _sendFile(s, t, fresh);
    }
    await _settle(t.id);
  }

  String _rejectText(String reason, PeerSession s) => switch (reason) {
        'no_space' => 'Not enough space on ${s.peer.name}',
        'cancelled' => 'Cancelled on ${s.peer.name}',
        'invalid' => '${s.peer.name} could not accept these files',
        _ => 'Declined on ${s.peer.name}',
      };

  void _forgetOutgoing(String fileId) {
    _outHashes.remove(fileId)?.dispose();
    _live.remove(fileId);
  }

  Future<void> _failOut(PeerSession s, TransferFileRow f, String message, {bool tellPeer = true}) async {
    _forgetOutgoing(f.id);
    _retries.remove(f.id);
    await db.updateFile(f.id, TransferFilesCompanion(status: const Value(FileStatus.failed), error: Value(message)));
    if (tellPeer) {
      await s.send({'type': Msg.cancel, 'transferId': f.transferId, 'fileId': f.id, 'reason': 'failed'}).catchError((_) {});
    }
    emit(ToastEvent('Couldn’t send “${f.filename}”. $message', isError: true));
  }

  Future<void> _sendFile(PeerSession s, TransferRow t, TransferFileRow f) async {
    final src = File(f.sourcePath ?? '');
    if (f.sourcePath == null || !await src.exists()) {
      return _failOut(s, f, 'The original file is no longer there.');
    }
    final stat = await src.stat();
    if (stat.size != f.fileSize || (f.sourceModified != null && stat.modified.millisecondsSinceEpoch != f.sourceModified)) {
      return _failOut(s, f, 'The file changed after it was queued. Send it again.');
    }
    _cancelledOut.remove(f.id);
    final hash = _outHashes[f.id] ??= _OutgoingHash.start(src.path, f.fileSize);
    final key = 'file:${f.id}';
    var laneFailures = 0;

    while (true) {
      var reply = _waiters.wait(s, key);
      await s.send({'type': Msg.fileStart, 'transferId': t.id, 'fileId': f.id});
      final ready = await reply;
      if (ready.type == Msg.fileResult || ready.type == Msg.cancel) {
        _forgetOutgoing(f.id);
        return _applyResult(s, f, ready);
      }
      if (ready.optBool('done')) {
        _forgetOutgoing(f.id);
        await db.updateFile(f.id, TransferFilesCompanion(status: const Value(FileStatus.done), completedAt: Value(_now())));
        return;
      }
      final offset = ready.integer('offset', max: f.fileSize);
      await db.updateFile(f.id, const TransferFilesCompanion(status: Value(FileStatus.active)));
      final live = _live[f.id] ??= _Live(f.fileSize);
      live.update(offset);

      final stop = _stops[f.id] = _Stop();
      final _Sent sent;
      try {
        final viaLanes = lanes != null &&
            s.peer.lanes > 0 &&
            laneFailures < 2 &&
            _lanesBroken[s] != true &&
            f.fileSize - offset >= laneMinBytes;
        sent = viaLanes
            ? await _sendViaLanes(s, t, f, offset, live, stop)
            : await _sendOnSession(s, t, f, src, offset, live, stop);
      } finally {
        if (identical(_stops[f.id], stop)) _stops.remove(f.id);
      }
      if (sent == _Sent.lanesFailed) {
        laneFailures++;
        continue; // ask the receiver where to resume, then carry on
      }
      if (sent == _Sent.paused) return; // the hash and progress wait for the resume
      if (sent == _Sent.ended) {
        _forgetOutgoing(f.id);
        return;
      }

      final String digest;
      try {
        digest = await hash.digest;
      } catch (e) {
        _log.warning('Could not hash ${f.filename}: $e');
        return _failOut(s, f, 'The file could not be read.');
      }
      await db.updateFile(f.id, const TransferFilesCompanion(status: Value(FileStatus.verifying)));
      reply = _waiters.wait(s, key);
      await s.send({'type': Msg.fileComplete, 'transferId': t.id, 'fileId': f.id, 'sha256': digest});
      final result = await reply;
      final reason = result.type == Msg.fileResult && result.optBool('ok') == false ? result.optStr('reason', max: 40) : null;
      if (reason == 'hash_mismatch' || reason == 'incomplete') {
        final n = (_retries[f.id] ?? 0) + 1;
        _retries[f.id] = n;
        if (n <= 1) {
          await db.updateFile(f.id, const TransferFilesCompanion(status: Value(FileStatus.queued)));
          final again = await db.file(f.id);
          if (again != null) return _sendFile(s, t, again);
        }
        return _failOut(s, f, reason == 'incomplete' ? 'Part of it went missing twice.' : 'It arrived damaged twice.');
      }
      _retries.remove(f.id);
      _forgetOutgoing(f.id);
      return _applyResult(s, f, result, digest: digest);
    }
  }

  /// Ends the data phase early if the user or the receiver asked to.
  Future<_Sent?> _checkStop(PeerSession s, TransferRow t, TransferFileRow f, _Stop stop) async {
    if (_cancelledOut.contains(f.id)) return _Sent.ended;
    if (stop.reason == 'result') {
      await _applyResult(s, f, stop.message!);
      return _Sent.ended;
    }
    if (_pausedOut.contains(f.id)) {
      await s.send({'type': Msg.pause, 'transferId': t.id, 'fileId': f.id});
      return _Sent.paused;
    }
    if (stop.reason == 'lanes') return _Sent.lanesFailed;
    return null;
  }

  /// File data as data frames on the session itself.
  Future<_Sent> _sendOnSession(
      PeerSession s, TransferRow t, TransferFileRow f, File src, int offset, _Live live, _Stop stop) async {
    final raf = await src.open();
    Future<Uint8List>? next;
    try {
      if (offset > 0) await raf.setPosition(offset);
      var index = offset ~/ chunkSize;
      if (offset < f.fileSize) next = raf.read(min(chunkSize, f.fileSize - offset));
      while (next != null) {
        final want = min(chunkSize, f.fileSize - offset);
        final data = await next;
        next = null;
        if (data.length != want) {
          await _failOut(s, f, 'The file got shorter while it was being sent.');
          return _Sent.ended;
        }
        final after = offset + data.length;
        // Read the next chunk while this one is on the wire.
        if (after < f.fileSize) next = raf.read(min(chunkSize, f.fileSize - after));
        final stopped = await _checkStop(s, t, f, stop);
        if (stopped != null) return stopped;
        if (s.isClosed) throw const _SessionGone();
        await s.sendData(f.id, index, offset, data);
        offset = after;
        index++;
        live.update(offset);
        if (debugChunkDelay > Duration.zero) await Future<void>.delayed(debugChunkDelay);
      }
      return await _checkStop(s, t, f, stop) ?? _Sent.all;
    } finally {
      if (next != null) await next.then((_) {}, onError: (_) {});
      await raf.close();
    }
  }

  /// File data on parallel lanes. Returns [_Sent.lanesFailed] when they
  /// could not be set up or broke, and the caller carries on from wherever
  /// the receiver says the file now stands.
  Future<_Sent> _sendViaLanes(
      PeerSession s, TransferRow t, TransferFileRow f, int offset, _Live live, _Stop stop) async {
    final pool = lanes!;
    if (!await pool.ready()) {
      _lanesBroken[s] = true;
      return _Sent.lanesFailed;
    }
    final chunks = (f.fileSize - offset + laneChunk - 1) ~/ laneChunk;
    final n = min(min(pool.size, s.peer.lanes), chunks);
    // The device that dialed the session dials the lanes too.
    final dial = !s.isServer;
    final lanesId = newId();
    stop.lanesId = lanesId;
    final myToken = randomNonce();
    final jobs = <LaneJob>[];
    LaneJob startLane(int k, Uint8List token, {int? port}) => pool.start(LaneSpec(
          jobId: pool.newJobId(),
          role: LaneRole.send,
          fileId: f.id,
          path: f.sourcePath!,
          size: f.fileSize,
          offset: offset,
          chunk: laneChunk,
          lanes: n,
          lane: k,
          token: token,
          host: dial ? s.remoteAddress.address : null,
          port: port,
          certHash: dial ? s.channelBinding : null,
          checkpointBytes: checkpointEveryBytes,
          checkpointMs: checkpointEvery.inMilliseconds,
          delayMs: debugChunkDelay.inMilliseconds * n,
        ));
    Future<void> stopAll() => Future.wait(jobs.map(pool.abort));

    try {
      if (!dial) {
        for (var k = 0; k < n; k++) {
          jobs.add(startLane(k, myToken));
        }
      }
      final reply = _waiters.wait(s, 'lane:${f.id}');
      await s.send({
        'type': Msg.laneOffer,
        'transferId': t.id,
        'fileId': f.id,
        'lanesId': lanesId,
        'offset': offset,
        'lanes': n,
        'chunk': laneChunk,
        if (!dial) 'token': b64(myToken),
        if (!dial) 'ports': pool.ports.take(n).toList(),
      });
      final m = await reply.timeout(const Duration(seconds: 15));
      if (m.type == Msg.laneDecline) {
        await stopAll();
        return _Sent.lanesFailed;
      }
      if (dial) {
        final token = m.bytes('token', length: 32);
        final ports = m.ints('ports', max: maxLanes, minValue: 1, maxValue: 65535);
        if (ports.length < n) throw const ProtocolException('invalid', 'lane_accept has too few ports');
        for (var k = 0; k < n; k++) {
          jobs.add(startLane(k, token, port: ports[k]));
        }
      }
      void onProgress() => live.update(min(f.fileSize, offset + jobs.fold<int>(0, (a, j) => a + j.bytes)));
      for (final j in jobs) {
        j.onProgress = onProgress;
      }

      final allEnded = Future.wait(
        jobs.map((j) => j.ended.then((o) => o.ok ? o : throw o)),
        eagerError: true,
      );
      final event = await Future.any<Object?>([
        allEnded.then<Object?>((_) => null, onError: (Object e) => e),
        stop.future,
        s.done.then((_) => const _SessionGone()),
      ]);
      if (event == null) return _Sent.all;
      await stopAll();
      if (event is _SessionGone) throw event;
      final nothingMoved = jobs.every((j) => j.bytes == 0);
      if (event is LaneOutcome) {
        if (event.code == 'changed') {
          await _failOut(s, f, event.message);
          return _Sent.ended;
        }
        if (event.code == 'io') {
          await _failOut(s, f, 'The file could not be read.');
          return _Sent.ended;
        }
        if (s.isClosed) throw const _SessionGone();
        _log.info('Lanes for ${f.filename} failed ($event); continuing on the session');
        // So the receiver's lanes stop waiting for data.
        await s.send({'type': Msg.laneAbort, 'transferId': t.id, 'fileId': f.id, 'lanesId': lanesId}).catchError((_) {});
        // Lanes that never got going probably can't on this network (a
        // firewall, say); don't make every file wait for them.
        if (event.code == 'net' && nothingMoved) _lanesBroken[s] = true;
        return _Sent.lanesFailed;
      }
      if (stop.reason == 'lanes' && nothingMoved) _lanesBroken[s] = true;
      return await _checkStop(s, t, f, stop) ?? _Sent.lanesFailed;
    } on TimeoutException {
      await stopAll();
      return _Sent.lanesFailed;
    } catch (_) {
      await stopAll();
      rethrow;
    }
  }

  Future<void> _applyResult(PeerSession s, TransferFileRow f, Message m, {String? digest}) async {
    if (m.type == Msg.cancel) {
      await db.updateFile(f.id, TransferFilesCompanion(
        status: const Value(FileStatus.cancelled),
        error: Value('Cancelled on ${s.peer.name}'),
      ));
      return;
    }
    if (m.boolean('ok')) {
      await db.updateFile(f.id, TransferFilesCompanion(
        status: const Value(FileStatus.done),
        sha256: Value(digest),
        completedAt: Value(_now()),
        error: const Value(null),
      ));
      _retries.remove(f.id);
      return;
    }
    final reason = m.optStr('reason', max: 40) ?? 'failed';
    switch (reason) {
      case 'no_space':
        await _failOut(s, f, 'Not enough space on ${s.peer.name}.', tellPeer: false);
      case 'cancelled':
        await db.updateFile(f.id, TransferFilesCompanion(
          status: const Value(FileStatus.cancelled),
          error: Value('Cancelled on ${s.peer.name}'),
        ));
      default:
        await _failOut(s, f, '${s.peer.name} couldn’t save it.', tellPeer: false);
    }
  }

  Future<void> _settle(String transferId) async {
    final files = await db.filesOf(transferId);
    if (files.isEmpty) return;
    final done = files.where((f) => f.status == FileStatus.done).fold<int>(0, (a, f) => a + f.fileSize);
    if (!files.every((f) => FileStatus.finished.contains(f.status))) {
      await db.updateTransfer(transferId, TransfersCompanion(transferredBytes: Value(done)));
      return;
    }
    final statuses = files.map((f) => f.status).toSet();
    final status = statuses.length == 1
        ? statuses.single
        : statuses.contains(FileStatus.failed)
            ? TransferStatus.failed
            : TransferStatus.done;
    await db.updateTransfer(transferId, TransfersCompanion(
      status: Value(status),
      transferredBytes: Value(done),
      completedAt: Value(_now()),
    ));
  }

  // ---------------------------------------------------------------------------
  // User actions
  // ---------------------------------------------------------------------------

  Future<void> pause(String fileId) async {
    final f = await db.file(fileId);
    final t = f == null ? null : await db.transfer(f.transferId);
    if (f == null || t == null || t.direction != Direction.send || FileStatus.finished.contains(f.status)) return;
    _pausedOut.add(fileId);
    _stops[fileId]?.fire('pause');
    await db.updateFile(fileId, const TransferFilesCompanion(status: Value(FileStatus.paused)));
  }

  Future<void> resume(String fileId) async {
    final f = await db.file(fileId);
    final t = f == null ? null : await db.transfer(f.transferId);
    if (f == null || t == null || t.direction != Direction.send) return;
    _pausedOut.remove(fileId);
    if (f.status == FileStatus.paused || f.status == FileStatus.failed) {
      await db.updateFile(fileId, const TransferFilesCompanion(status: Value(FileStatus.queued), error: Value(null)));
      await db.updateTransfer(t.id, TransfersCompanion(status: const Value(TransferStatus.queued), completedAt: const Value(null)));
      final s = t.deviceId == null ? null : sessionFor(t.deviceId!);
      if (s != null && !s.isClosed) {
        await s.send({'type': Msg.resume, 'transferId': t.id, 'fileId': fileId}).catchError((_) {});
      }
    }
    if (t.deviceId != null) kick(t.deviceId!);
  }

  Future<void> cancel(String fileId) async {
    final f = await db.file(fileId);
    final t = f == null ? null : await db.transfer(f.transferId);
    if (f == null || t == null || FileStatus.finished.contains(f.status)) return;
    if (t.direction == Direction.send) {
      _cancelledOut.add(fileId);
      _pausedOut.remove(fileId);
      _stops[fileId]?.fire('cancel');
      _forgetOutgoing(fileId);
    } else {
      await _dropIncoming(fileId);
    }
    await db.updateFile(fileId, const TransferFilesCompanion(status: Value(FileStatus.cancelled), error: Value('Cancelled')));
    final s = t.deviceId == null ? null : sessionFor(t.deviceId!);
    if (s != null && !s.isClosed) {
      await s.send({'type': Msg.cancel, 'transferId': t.id, 'fileId': fileId}).catchError((_) {});
      // Release a sender that is waiting for a reply about this file.
      _waiters.complete('file:$fileId', Message({'type': Msg.cancel, 'transferId': t.id, 'fileId': fileId}));
    }
    await _settle(t.id);
  }

  /// Removes an item from history (cancelling it first if it is unfinished).
  Future<void> remove(String fileId) async {
    final f = await db.file(fileId);
    if (f == null) return;
    if (!FileStatus.finished.contains(f.status)) await cancel(fileId);
    await (db.delete(db.transferFiles)..where((x) => x.id.equals(fileId))).go();
    if ((await db.filesOf(f.transferId)).isEmpty) {
      await (db.delete(db.transfers)..where((x) => x.id.equals(f.transferId))).go();
    } else {
      await _settle(f.transferId);
    }
  }

  /// Answer for an offer that waited for the user's approval.
  Future<void> answerOffer(String transferId, bool accept) async {
    final t = await db.transfer(transferId);
    if (t == null || t.direction != Direction.receive || t.status != TransferStatus.awaiting) return;
    final s = t.deviceId == null ? null : sessionFor(t.deviceId!);
    if (accept) {
      await db.updateTransfer(transferId, const TransfersCompanion(status: Value(TransferStatus.queued)));
      await db.customStatement(
        "UPDATE transfer_files SET status = 'queued' WHERE transfer_id = ? AND status = 'awaiting'",
        [transferId],
      );
      if (s != null) await s.send({'type': Msg.transferAccept, 'transferId': transferId, 'done': <String>[], 'cancelled': <String>[]}).catchError((_) {});
    } else {
      await db.customStatement(
        "UPDATE transfer_files SET status = 'rejected', error = 'Declined' WHERE transfer_id = ?",
        [transferId],
      );
      await _settle(transferId);
      if (s != null) await s.send({'type': Msg.transferReject, 'transferId': transferId, 'reason': 'declined'}).catchError((_) {});
    }
  }

  // ---------------------------------------------------------------------------
  // Receiving and protocol dispatch
  // ---------------------------------------------------------------------------

  static const handledTypes = {
    Msg.transferRequest, Msg.transferAccept, Msg.transferReject, Msg.fileStart, Msg.fileReady,
    Msg.chunkAck, Msg.fileComplete, Msg.fileResult, Msg.pause, Msg.resume, Msg.cancel,
    Msg.laneOffer, Msg.laneAccept, Msg.laneDecline, Msg.laneAbort,
  };

  Future<void> handle(PeerSession s, Frame frame) async {
    if (frame is DataFrame) return _onData(s, frame);
    final m = Message((frame as ControlFrame).body);
    switch (m.type) {
      case Msg.transferRequest:
        await _onOffer(s, m);
      case Msg.transferAccept || Msg.transferReject:
        _waiters.complete('offer:${m.id('transferId')}', m);
      case Msg.fileStart:
        await _onFileStart(s, m);
      case Msg.fileReady || Msg.fileResult:
        final id = m.id('fileId');
        // A result while data is flowing: the receiver stopped early (out
        // of space, could not write).
        if (!_waiters.complete('file:$id', m) && m.type == Msg.fileResult) _stops[id]?.fire('result', m);
      case Msg.chunkAck:
        break; // durable progress on the receiver; the UI uses live progress
      case Msg.fileComplete:
        await _onFileComplete(s, m);
      case Msg.pause:
        await _setIncomingStatus(s, m.id('fileId'), FileStatus.paused);
      case Msg.resume:
        await _setIncomingStatus(s, m.id('fileId'), FileStatus.queued);
      case Msg.cancel:
        await _onCancel(s, m);
      case Msg.laneOffer:
        await _onLaneOffer(s, m);
      case Msg.laneAccept || Msg.laneDecline:
        _waiters.complete('lane:${m.id('fileId')}', m);
      case Msg.laneAbort:
        _onLaneAbort(s, m);
    }
  }

  Future<void> _setIncomingStatus(PeerSession s, String fileId, String status) async {
    final f = await db.file(fileId);
    final t = f == null ? null : await db.transfer(f.transferId);
    if (f == null || t == null || t.deviceId != s.peer.deviceId || FileStatus.finished.contains(f.status)) return;
    await db.updateFile(fileId, TransferFilesCompanion(status: Value(status)));
  }

  Future<void> _onOffer(PeerSession s, Message m) async {
    final transferId = m.id('transferId');
    Future<void> reject(String reason) =>
        s.send({'type': Msg.transferReject, 'transferId': transferId, 'reason': reason});

    final offered = <({String id, String name, int size, String? mime, List<String> dirs})>[];
    try {
      final seen = <String>{};
      for (final f in m.objects('files', max: maxFilesPerTransfer)) {
        final id = f.id('fileId');
        if (!seen.add(id)) throw const FormatException('duplicate file id');
        final dirs = f.has('path') ? safeRelativeDir(f.strings('path', max: maxPathDepth)) : const <String>[];
        offered.add((
          id: id,
          name: safeFileName(f.str('name', max: 1024)),
          size: f.integer('size', max: maxFileSize),
          mime: f.optStr('mime', max: 255),
          dirs: dirs,
        ));
      }
      if (offered.isEmpty) throw const FormatException('no files');
    } on FormatException {
      return reject('invalid');
    } on ProtocolException {
      return reject('invalid');
    }
    final total = offered.fold<int>(0, (a, f) => a + f.size);

    final existing = await db.transfer(transferId);
    if (existing != null) {
      if (existing.deviceId != s.peer.deviceId || existing.direction != Direction.receive) return reject('invalid');
      final rows = await db.filesOf(transferId);
      final byId = {for (final r in rows) r.id: r};
      for (final o in offered) {
        final r = byId[o.id];
        if (r != null && r.fileSize != o.size) return reject('invalid');
      }
      if (existing.status == TransferStatus.awaiting) {
        return _ask(s, transferId, offered.map((o) => OfferedFile(name: o.name, size: o.size, relativeDir: o.dirs.join('/'))).toList(), total);
      }
      if (existing.status == TransferStatus.rejected) return reject('declined');
      if (rows.every((r) => r.status == FileStatus.cancelled)) return reject('cancelled');
      await s.send({
        'type': Msg.transferAccept,
        'transferId': transferId,
        'done': [for (final r in rows) if (r.status == FileStatus.done) r.id],
        'cancelled': [for (final r in rows) if (r.status == FileStatus.cancelled || r.status == FileStatus.failed) r.id],
      });
      return;
    }

    final probe = freeSpace;
    if (probe != null) {
      final free = await probe(receiveDir());
      if (free != null && total + minFreeSpaceBytes > free) return reject('no_space');
    }

    final ask = await shouldAsk(s.peer.deviceId);
    final now = _now();
    try {
      await db.transaction(() async {
        await db.into(db.transfers).insert(TransfersCompanion.insert(
              id: transferId,
              deviceId: Value(s.peer.deviceId),
              direction: Direction.receive,
              status: ask ? TransferStatus.awaiting : TransferStatus.queued,
              totalBytes: total,
              createdAt: now,
            ));
        var i = 0;
        for (final o in offered) {
          await db.into(db.transferFiles).insert(TransferFilesCompanion.insert(
                id: o.id,
                transferId: transferId,
                position: i++,
                filename: o.name,
                relativeDir: Value(o.dirs.isEmpty ? null : o.dirs.join('/')),
                fileSize: o.size,
                mimeType: Value(o.mime ?? lookupMimeType(o.name)),
                status: ask ? FileStatus.awaiting : FileStatus.queued,
                createdAt: now,
              ));
        }
      });
    } catch (e) {
      _log.warning('Could not record offer $transferId: $e');
      return reject('invalid');
    }
    if (ask) {
      return _ask(s, transferId, offered.map((o) => OfferedFile(name: o.name, size: o.size, relativeDir: o.dirs.join('/'))).toList(), total);
    }
    await s.send({'type': Msg.transferAccept, 'transferId': transferId, 'done': <String>[], 'cancelled': <String>[]});
  }

  Future<void> _ask(PeerSession s, String transferId, List<OfferedFile> files, int total) async {
    final ev = IncomingOfferEvent(
      transferId: transferId,
      deviceId: s.peer.deviceId,
      deviceName: s.peer.name,
      files: files,
      totalBytes: total,
    );
    emit(ev);
    // Never block the read loop on a person.
    unawaited(ev.decision.future.then((ok) => answerOffer(transferId, ok)));
  }

  Future<T> _withLock<T>(_Incoming st, Future<T> Function() body) {
    final run = st.lock.then((_) => body());
    st.lock = run.then((_) {}, onError: (_) {});
    return run;
  }

  /// Feeds the hasher what is on disk, reading it back a step behind the
  /// writes (or up to [upTo]).
  void _hashBehind(_Incoming st, {int? upTo}) {
    final target = upTo ?? st.written;
    if (target <= st.hashed) return;
    if (upTo == null && target - st.hashed < _hashStep) return;
    final from = st.hashed;
    st.hashed = target;
    st.hashing = st.hashing.then((_) => st.hasher.addRange(st.tempPath, from, target - from));
    st.hashing.ignore(); // a failure surfaces when the file is verified
  }

  void _persistDurable(_Incoming st) {
    st.persisting = st.persisting
        .then((_) => db.updateFile(st.fileId, TransferFilesCompanion(resumeOffset: Value(st.durable))))
        .catchError((Object e) => _log.fine('Could not save progress for ${st.fileId}: $e'));
  }

  Future<void> _onFileStart(PeerSession s, Message m) async {
    final fileId = m.id('fileId');
    final transferId = m.id('transferId');
    Future<void> fail(String reason) =>
        s.send({'type': Msg.fileResult, 'transferId': transferId, 'fileId': fileId, 'ok': false, 'reason': reason});

    final cur = _incoming[fileId];
    if (cur != null && cur.verifying) await cur.verified.future; // then answer from the outcome

    final row = await db.file(fileId);
    final t = row == null ? null : await db.transfer(row.transferId);
    if (row == null || t == null || t.id != transferId || t.deviceId != s.peer.deviceId || t.direction != Direction.receive) {
      return fail('unknown');
    }
    if (t.status == TransferStatus.awaiting) return fail('not_accepted');
    if (row.status == FileStatus.done) {
      return s.send({'type': Msg.fileReady, 'transferId': transferId, 'fileId': fileId, 'offset': row.fileSize, 'done': true});
    }
    if (row.status == FileStatus.cancelled || row.status == FileStatus.rejected) return fail('cancelled');

    var st = _incoming[fileId];
    if (st == null) {
      try {
        await Directory(partialDir).create(recursive: true);
        final tempPath = row.tempPath ?? p.join(partialDir, '$fileId.part');
        final file = File(tempPath);
        final length = await file.exists() ? await file.length() : 0;
        final offset = row.tempPath == null ? 0 : min(row.resumeOffset, min(length, row.fileSize));
        final raf = await file.open(mode: FileMode.append);
        await raf.truncate(offset);
        await raf.setPosition(offset);
        final hasher = await Hasher.start(fileSize: row.fileSize);
        st = _Incoming(
          fileId: fileId,
          transferId: transferId,
          deviceId: s.peer.deviceId,
          size: row.fileSize,
          tempPath: tempPath,
          raf: raf,
          hasher: hasher,
          offset: offset,
        );
        _incoming[fileId] = st;
        // What is already on disk gets hashed in the background, so resuming
        // a big file does not hold up the session.
        _hashBehind(st, upTo: offset);
        await db.updateFile(fileId, TransferFilesCompanion(tempPath: Value(tempPath), resumeOffset: Value(offset)));
      } on FileSystemException catch (e) {
        _log.warning('Cannot open partial file: $e');
        if (isDiskFull(e)) {
          await db.updateFile(fileId, const TransferFilesCompanion(status: Value(FileStatus.failed), error: Value('Not enough space')));
          return fail('no_space');
        }
        return fail('io');
      }
    } else {
      final existing = st;
      final l = existing.lanes;
      if (l != null) await _stopLanes(existing, l);
      // Continue right after the last byte known to be written.
      await _withLock(existing, () => existing.raf.setPosition(existing.written));
      existing.next = existing.written;
    }
    st.session = s;
    (_live[fileId] ??= _Live(st.size)).update(st.written);
    await db.updateFile(fileId, const TransferFilesCompanion(status: Value(FileStatus.active)));
    await db.updateTransfer(transferId, const TransfersCompanion(status: Value(TransferStatus.active)));
    await s.send({'type': Msg.fileReady, 'transferId': transferId, 'fileId': fileId, 'offset': st.written});
  }

  Future<void> _onData(PeerSession s, DataFrame f) async {
    final st = _incoming[f.fileId];
    if (st == null || !identical(st.session, s) || st.verifying) return; // cancelled or unknown: drop
    if (st.lanes != null) {
      throw const ProtocolException('unexpected', 'File data on the session while lanes are open');
    }
    if (f.offset != st.next) {
      throw ProtocolException('bad_offset', 'Expected offset ${st.next}, got ${f.offset}');
    }
    final len = f.payload.length;
    if (len == 0 || st.next + len > st.size) {
      throw const ProtocolException('bad_length', 'Chunk does not fit the file');
    }
    st.next += len;
    st.queuedWrites++;
    final write = _withLock(st, () => _writeFromSession(s, st, f.payload, f.offset + len));
    // Keep reading the socket while the disk catches up, but at most a
    // couple of chunks ahead.
    if (st.queuedWrites > 2) await write;
  }

  /// Never throws: it runs detached from the read loop.
  Future<void> _writeFromSession(PeerSession s, _Incoming st, Uint8List data, int end) async {
    try {
      if (!identical(_incoming[st.fileId], st)) return;
      await st.raf.writeFrom(data);
      st.written = end;
      st.sinceCheckpoint += data.length;
      _live[st.fileId]?.update(end);
      _hashBehind(st);
      if (st.sinceCheckpoint >= checkpointEveryBytes || DateTime.now().difference(st.lastCheckpoint) >= checkpointEvery) {
        await _checkpoint(st);
      }
    } on FileSystemException catch (e) {
      _log.warning('Writing ${st.fileId} failed: $e');
      // Clean up once this write has released the lock.
      unawaited(_failIncoming(s, st, isDiskFull(e) ? 'no_space' : 'io'));
    } catch (e) {
      _log.warning('Writing ${st.fileId} failed: $e');
      unawaited(_failIncoming(s, st, 'io'));
    } finally {
      st.queuedWrites--;
    }
  }

  /// Durability policy: data is fsynced *before* the resume offset that
  /// covers it is persisted, and only then acknowledged.
  Future<void> _checkpoint(_Incoming st, {bool send = true}) async {
    await st.raf.flush();
    st.durable = st.written;
    st.sinceCheckpoint = 0;
    st.lastCheckpoint = DateTime.now();
    _persistDurable(st);
    await st.persisting;
    final s = st.session;
    if (send && s != null && !s.isClosed) {
      s.send({'type': Msg.chunkAck, 'fileId': st.fileId, 'offset': st.durable}).ignore();
    }
  }

  /// Gives up on a file that cannot be written, and tells the sender.
  Future<void> _failIncoming(PeerSession s, _Incoming st, String reason) async {
    if (!identical(_incoming[st.fileId], st)) return;
    await _dropIncoming(st.fileId);
    final noSpace = reason == 'no_space';
    await db.updateFile(st.fileId, TransferFilesCompanion(
      status: const Value(FileStatus.failed),
      error: Value(noSpace ? 'Not enough space' : 'Couldn’t save the file'),
    ));
    await _settle(st.transferId);
    if (noSpace) emit(const ToastEvent('Ran out of space while receiving. The partial file was removed.', isError: true));
    if (!s.isClosed) {
      await s.send({'type': Msg.fileResult, 'transferId': st.transferId, 'fileId': st.fileId, 'ok': false, 'reason': reason})
          .catchError((_) {});
    }
  }

  // --- Lanes, receiving side ---------------------------------------------------

  Future<void> _onLaneOffer(PeerSession s, Message m) async {
    final transferId = m.id('transferId');
    final fileId = m.id('fileId');
    final lanesId = m.id('lanesId');
    Future<void> decline() => s.send({'type': Msg.laneDecline, 'transferId': transferId, 'fileId': fileId});
    final pool = lanes;
    final st = _incoming[fileId];
    if (pool == null || st == null || !identical(st.session, s) || st.transferId != transferId || st.lanes != null || st.verifying) {
      return decline();
    }
    final offset = m.integer('offset', max: st.size);
    final n = m.integer('lanes', min: 1, max: maxLanes);
    final chunk = m.integer('chunk', min: 64 * 1024, max: maxChunkSize);
    await st.lock; // whatever came over the session is written first
    if (offset != st.written || st.next != st.written || n > pool.size || !await pool.ready()) return decline();
    if (st.lanes != null || !identical(_incoming[fileId], st) || !identical(st.session, s)) return decline();

    // The device that dialed the session dials the lanes; we listen if we
    // accepted the session.
    final listen = s.isServer;
    final Uint8List token;
    var ports = const <int>[];
    if (listen) {
      token = randomNonce();
    } else {
      token = m.bytes('token', length: 32);
      ports = m.ints('ports', max: maxLanes, minValue: 1, maxValue: 65535);
      if (ports.length < n) return decline();
    }
    final recv = _LaneRecv(id: lanesId, start: offset, chunk: chunk, n: n, size: st.size);
    st.lanes = recv;
    for (var k = 0; k < n; k++) {
      final job = pool.start(LaneSpec(
        jobId: pool.newJobId(),
        role: LaneRole.receive,
        fileId: fileId,
        path: st.tempPath,
        size: st.size,
        offset: offset,
        chunk: chunk,
        lanes: n,
        lane: k,
        token: token,
        host: listen ? null : s.remoteAddress.address,
        port: listen ? null : ports[k],
        certHash: listen ? null : s.channelBinding,
        // An fsync on any lane flushes the whole file, so lanes don't divide
        // the budget between them.
        checkpointBytes: max(chunk, checkpointEveryBytes),
        checkpointMs: checkpointEvery.inMilliseconds,
      ));
      job.onProgress = () => _onLaneProgress(st, recv);
      recv.jobs.add(job);
    }
    unawaited(_watchLanes(s, st, recv));
    await s.send({
      'type': Msg.laneAccept,
      'transferId': transferId,
      'fileId': fileId,
      if (listen) 'token': b64(token),
      if (listen) 'ports': pool.ports.take(n).toList(),
    });
  }

  void _onLaneProgress(_Incoming st, _LaneRecv recv) {
    if (!identical(st.lanes, recv)) return;
    final moved = recv.jobs.fold<int>(0, (a, j) => a + j.bytes);
    _live[st.fileId]?.update(min(st.size, recv.start + moved));
    final written = recv.contiguous((j) => j.written);
    if (written > st.written) {
      st.written = written;
      st.next = written;
      _hashBehind(st);
    }
    final durable = recv.contiguous((j) => j.durable);
    if (durable > st.durable) {
      st.durable = durable;
      _persistDurable(st);
      final s = st.session;
      if (s != null && !s.isClosed) s.send({'type': Msg.chunkAck, 'fileId': st.fileId, 'offset': durable}).ignore();
    }
  }

  Future<void> _watchLanes(PeerSession s, _Incoming st, _LaneRecv recv) async {
    LaneOutcome? failure;
    await Future.wait(recv.jobs.map((j) => j.ended.then((o) async {
          if (o.ok || failure != null) return;
          failure = o;
          // One lane failing ends them all; the sender resumes from what arrived.
          await Future.wait(recv.jobs.map(lanes!.abort));
        })));
    _onLaneProgress(st, recv);
    if (identical(st.lanes, recv)) st.lanes = null;
    final f = failure;
    if (!recv.done.isCompleted) recv.done.complete(f == null && st.written == st.size);
    if (f == null || recv.stopping) return;
    _log.info('Lanes for ${st.fileId} ended: $f');
    if (f.code == 'no_space' || f.code == 'io') return _failIncoming(s, st, f.code);
    if (!s.isClosed) {
      await s.send({'type': Msg.laneAbort, 'transferId': st.transferId, 'fileId': st.fileId, 'lanesId': recv.id})
          .catchError((_) {});
    }
  }

  Future<void> _stopLanes(_Incoming st, _LaneRecv l) async {
    l.stopping = true;
    await Future.wait(l.jobs.map(lanes!.abort));
    await l.done.future;
  }

  void _onLaneAbort(PeerSession s, Message m) {
    final fileId = m.id('fileId');
    final lanesId = m.optStr('lanesId', max: 64);
    final stop = _stops[fileId];
    if (stop != null && stop.lanesId != null && stop.lanesId == lanesId) stop.fire('lanes');
    final st = _incoming[fileId];
    final l = st?.lanes;
    if (st != null && l != null && identical(st.session, s) && l.id == lanesId) {
      l.stopping = true;
      for (final j in l.jobs) {
        lanes!.abort(j).ignore();
      }
    }
  }

  // --- Completion --------------------------------------------------------------

  Future<void> _sendResult(PeerSession s, String transferId, String fileId, bool ok, {String? reason, String? name}) async {
    if (s.isClosed) return;
    await s.send({
      'type': Msg.fileResult,
      'transferId': transferId,
      'fileId': fileId,
      'ok': ok,
      'reason': ?reason,
      'name': ?name,
    }).catchError((_) {});
  }

  Future<void> _onFileComplete(PeerSession s, Message m) async {
    final fileId = m.id('fileId');
    final transferId = m.id('transferId');
    final expected = m.str('sha256', min: 64, max: 64).toLowerCase();
    final st = _incoming[fileId];
    if (st == null || !identical(st.session, s) || st.verifying) {
      return _sendResult(s, transferId, fileId, false, reason: 'unknown');
    }
    if (st.lanes == null && st.next != st.size) {
      throw ProtocolException('incomplete', 'File ended at ${st.next} of ${st.size}');
    }
    st.verifying = true;
    st.verified = Completer<void>();
    // Finishing the hash can take a moment; never hold up the session.
    unawaited(_verifyAndCommit(s, st, transferId, expected));
  }

  Future<void> _verifyAndCommit(PeerSession s, _Incoming st, String transferId, String expected) async {
    final fileId = st.fileId;
    try {
      final l = st.lanes;
      if (l != null) await l.done.future;
      await st.lock;
      if (!identical(_incoming[fileId], st)) return; // cancelled meanwhile
      if (st.written != st.size) {
        st.verifying = false;
        await _sendResult(s, transferId, fileId, false, reason: 'incomplete');
        return;
      }
      await db.updateFile(fileId, const TransferFilesCompanion(status: Value(FileStatus.verifying)));
      _hashBehind(st, upTo: st.size);
      var digest = '';
      try {
        await st.hashing;
        digest = await st.hasher.finish();
      } catch (e) {
        _log.warning('Could not hash $fileId: $e');
        st.hasher.dispose();
      }
      await _withLock(st, () async {
        await st.raf.flush();
        await st.raf.close();
      });
      if (!identical(_incoming[fileId], st)) return;
      _incoming.remove(fileId);
      _live.remove(fileId);

      if (digest != expected) {
        _log.warning('Hash mismatch for $fileId');
        await File(st.tempPath).delete().catchError((_) => File(st.tempPath));
        await db.updateFile(fileId, const TransferFilesCompanion(
          status: Value(FileStatus.queued),
          resumeOffset: Value(0),
          tempPath: Value(null),
        ));
        await _sendResult(s, transferId, fileId, false, reason: 'hash_mismatch');
        return;
      }

      final row = (await db.file(fileId))!;
      try {
        final dirs = row.relativeDir == null ? const <String>[] : row.relativeDir!.split('/');
        final target = resolveInside(receiveDir(), dirs, row.filename);
        await Directory(p.dirname(target)).create(recursive: true);
        final finalPath = uniquePath(p.dirname(target), row.filename);
        await _move(st.tempPath, finalPath);
        await db.updateFile(fileId, TransferFilesCompanion(
          status: const Value(FileStatus.done),
          destinationPath: Value(finalPath),
          tempPath: const Value(null),
          sha256: Value(digest),
          resumeOffset: Value(row.fileSize),
          completedAt: Value(_now()),
        ));
        await _settle(transferId);
        await _sendResult(s, transferId, fileId, true, name: p.basename(finalPath));
      } on FileSystemException catch (e) {
        _log.warning('Commit failed for $fileId: $e');
        await db.updateFile(fileId, TransferFilesCompanion(status: const Value(FileStatus.failed), error: Value(isDiskFull(e) ? 'Not enough space' : 'Couldn’t save the file')));
        await _sendResult(s, transferId, fileId, false, reason: isDiskFull(e) ? 'no_space' : 'io');
      }
    } catch (e, stack) {
      _log.warning('Finishing $fileId failed', e, stack);
    } finally {
      if (!st.verified.isCompleted) st.verified.complete();
    }
  }

  Future<void> _move(String from, String to) async {
    try {
      await File(from).rename(to); // atomic within one volume
    } on FileSystemException {
      // Receive folder moved to another volume mid-transfer.
      await File(from).copy(to);
      await File(from).delete();
    }
  }

  Future<void> _onCancel(PeerSession s, Message m) async {
    final transferId = m.id('transferId');
    final t = await db.transfer(transferId);
    if (t == null || t.deviceId != s.peer.deviceId) return;
    final fileIds = m.has('fileId')
        ? [m.id('fileId')]
        : [for (final f in await db.filesOf(transferId)) f.id];
    for (final id in fileIds) {
      final f = await db.file(id);
      if (f == null || f.transferId != transferId || FileStatus.finished.contains(f.status)) continue;
      if (t.direction == Direction.send) {
        _cancelledOut.add(id);
        if (!_waiters.complete('file:$id', m)) _stops[id]?.fire('result', m);
      } else {
        await _dropIncoming(id);
      }
      final failed = m.optStr('reason', max: 40) == 'failed';
      await db.updateFile(id, TransferFilesCompanion(
        status: Value(failed ? FileStatus.failed : FileStatus.cancelled),
        error: Value(failed ? '${s.peer.name} couldn’t send it' : 'Cancelled on ${s.peer.name}'),
      ));
    }
    await _settle(transferId);
  }

  Future<void> _dropIncoming(String fileId) async {
    final st = _incoming.remove(fileId);
    _live.remove(fileId);
    String? temp = st?.tempPath;
    if (st != null) {
      final l = st.lanes;
      if (l != null) await _stopLanes(st, l);
      await _withLock(st, () async {
        await st.raf.close().catchError((_) => st.raf);
      });
      st.hasher.dispose();
      await st.hashing.catchError((_) {});
    } else {
      temp = (await db.file(fileId))?.tempPath;
    }
    if (temp != null) {
      try {
        await File(temp).delete();
      } catch (_) {}
    }
    await db.updateFile(fileId, const TransferFilesCompanion(tempPath: Value(null), resumeOffset: Value(0)));
  }

  /// Test hook: files currently open for receiving.
  int get debugIncomingCount => _incoming.length;
}
