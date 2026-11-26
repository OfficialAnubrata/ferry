import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Incremental SHA-256 of a file that is being streamed.
///
/// Bytes come either from memory ([add]) or straight from disk
/// ([addRange]). The receiver hashes what it has written, reading it back a
/// little behind the writes, so the digest covers exactly what is on disk and
/// hashing never holds up the network. On resume, the bytes already on disk
/// are hashed the same way, in the background.
abstract class Hasher {
  /// Files up to this size are hashed inline; bigger ones on a worker
  /// isolate so hashing never blocks the UI.
  static const inlineLimit = 16 * 1024 * 1024;

  static Future<Hasher> start({required int fileSize, String? prefixPath, int prefixLength = 0}) async {
    final h = fileSize <= inlineLimit ? _InlineHasher() : await _IsolateHasher.spawn();
    if (prefixPath != null && prefixLength > 0) await h.addPrefix(prefixPath, prefixLength);
    return h;
  }

  Future<void> addPrefix(String path, int length) => addRange(path, 0, length);

  /// Hashes [length] bytes of the file at [path], starting at [start]. Calls
  /// must not overlap; chain them.
  Future<void> addRange(String path, int start, int length);
  Future<void> add(Uint8List chunk);
  Future<String> finish();
  void dispose();
}

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

Future<void> _readRange(String path, int start, int length, void Function(Uint8List) onBlock) async {
  if (length <= 0) return;
  final raf = await File(path).open();
  // One block, reused: the hash copies what it needs before the next read.
  final buffer = Uint8List(length < 1 << 20 ? length : 1 << 20);
  try {
    if (start > 0) await raf.setPosition(start);
    var left = length;
    while (left > 0) {
      final n = await raf.readInto(buffer, 0, left < buffer.length ? left : buffer.length);
      if (n == 0) throw FileSystemException('File is shorter than expected', path);
      onBlock(Uint8List.sublistView(buffer, 0, n));
      left -= n;
    }
  } finally {
    await raf.close();
  }
}

class _InlineHasher extends Hasher {
  final _sink = _DigestSink();
  late final ByteConversionSink _input = sha256.startChunkedConversion(_sink);

  @override
  Future<void> addRange(String path, int start, int length) => _readRange(path, start, length, _input.add);

  @override
  Future<void> add(Uint8List chunk) async => _input.add(chunk);

  @override
  Future<String> finish() async {
    _input.close();
    return _sink.value.toString();
  }

  @override
  void dispose() {}
}

class _IsolateHasher extends Hasher {
  _IsolateHasher._(this._isolate, this._toWorker, this._replies);

  static const _maxInFlight = 3;

  final Isolate _isolate;
  final SendPort _toWorker;
  final StreamIterator<Object?> _replies;
  int _inFlight = 0;

  static Future<_IsolateHasher> spawn() async {
    final port = ReceivePort();
    final isolate = await Isolate.spawn(_worker, port.sendPort, debugName: 'sha256');
    final replies = StreamIterator<Object?>(port);
    await replies.moveNext();
    return _IsolateHasher._(isolate, replies.current as SendPort, replies);
  }

  Future<Object?> _next() async {
    if (!await _replies.moveNext()) throw StateError('Hash worker stopped');
    final r = _replies.current;
    if (r is List && r.isNotEmpty && r[0] == 'error') throw FileSystemException(r[1] as String);
    return r;
  }

  @override
  Future<void> addRange(String path, int start, int length) async {
    while (_inFlight > 0) {
      await _next();
      _inFlight--;
    }
    _toWorker.send(['range', path, start, length]);
    await _next();
  }

  @override
  Future<void> add(Uint8List chunk) async {
    while (_inFlight >= _maxInFlight) {
      await _next();
      _inFlight--;
    }
    _toWorker.send(TransferableTypedData.fromList([chunk]));
    _inFlight++;
  }

  @override
  Future<String> finish() async {
    while (_inFlight > 0) {
      await _next();
      _inFlight--;
    }
    _toWorker.send('finish');
    final digest = await _next() as String;
    dispose();
    return digest;
  }

  @override
  void dispose() {
    _replies.cancel();
    _isolate.kill(priority: Isolate.immediate);
  }

  static Future<void> _worker(SendPort reply) async {
    final inbox = ReceivePort();
    reply.send(inbox.sendPort);
    final sink = _DigestSink();
    final input = sha256.startChunkedConversion(sink);
    await for (final msg in inbox) {
      if (msg is TransferableTypedData) {
        input.add(msg.materialize().asUint8List());
        reply.send(1);
      } else if (msg is List && msg[0] == 'range') {
        try {
          await _readRange(msg[1] as String, msg[2] as int, msg[3] as int, input.add);
          reply.send(1);
        } catch (e) {
          reply.send(['error', '$e']);
        }
      } else if (msg == 'finish') {
        input.close();
        reply.send(sink.value.toString());
        inbox.close();
      }
    }
  }
}

/// Hashes a whole file on a worker isolate.
Future<String> sha256OfFile(String path) => Isolate.run(() async {
      final sink = _DigestSink();
      final input = sha256.startChunkedConversion(sink);
      await for (final block in File(path).openRead()) {
        input.add(block);
      }
      input.close();
      return sink.value.toString();
    });
