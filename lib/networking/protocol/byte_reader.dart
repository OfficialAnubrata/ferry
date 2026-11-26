import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import '../../core/constants.dart';
import 'frame.dart';

final _idPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

class EndOfStream implements Exception {
  const EndOfStream();
  @override
  String toString() => 'EndOfStream';
}

/// Reads exact byte counts from a byte stream (such as a socket) with real
/// backpressure: the source is paused whenever nothing is asking for more
/// data than is already buffered, so a fast sender can never make this side
/// buffer more than one frame plus [readAhead] bytes.
///
/// TCP delivers arbitrary slices, so this never assumes that one socket read
/// is one message.
class ByteReader {
  ByteReader(Stream<List<int>> source, {this.readAhead = 256 * 1024}) {
    _sub = source.listen(_onData, onError: _onError, onDone: _onDone, cancelOnError: true);
  }

  final int readAhead;
  final _chunks = ListQueue<Uint8List>();
  late final StreamSubscription<List<int>> _sub;
  int _buffered = 0;
  int _head = 0; // read position inside _chunks.first
  int _needed = 0;
  bool _paused = false;
  bool _done = false;
  Object? _error;
  Completer<void>? _waiter;

  int get buffered => _buffered;

  void _onData(List<int> data) {
    if (data.isEmpty) return;
    final bytes = data is Uint8List ? data : Uint8List.fromList(data);
    _chunks.add(bytes);
    _buffered += bytes.length;
    if (!_paused && _buffered >= _needed + readAhead) {
      _paused = true;
      _sub.pause();
    }
    _wake();
  }

  void _onError(Object error, StackTrace _) {
    _error = error;
    _done = true;
    _wake();
  }

  void _onDone() {
    _done = true;
    _wake();
  }

  void _wake() {
    final w = _waiter;
    _waiter = null;
    w?.complete();
  }

  Future<void> _fill(int n) async {
    _needed = n;
    while (_buffered < n) {
      if (_error != null) throw _error!;
      if (_done) throw const EndOfStream();
      if (_paused) {
        _paused = false;
        _sub.resume();
      }
      final w = _waiter = Completer<void>();
      await w.future;
    }
    _needed = 0;
  }

  /// Reads exactly [n] bytes.
  Future<Uint8List> read(int n) async {
    if (n == 0) return Uint8List(0);
    await _fill(n);
    final first = _chunks.first;
    Uint8List out;
    if (first.length - _head >= n) {
      out = Uint8List.sublistView(first, _head, _head + n);
      _head += n;
      if (_head == first.length) {
        _chunks.removeFirst();
        _head = 0;
      }
    } else {
      out = Uint8List(n);
      var written = 0;
      while (written < n) {
        final chunk = _chunks.first;
        final take = (chunk.length - _head) < (n - written) ? chunk.length - _head : n - written;
        out.setRange(written, written + take, chunk, _head);
        written += take;
        _head += take;
        if (_head == chunk.length) {
          _chunks.removeFirst();
          _head = 0;
        }
      }
    }
    _buffered -= n;
    if (_paused && _buffered < readAhead) {
      _paused = false;
      _sub.resume();
    }
    return out;
  }

  /// Reads exactly [n] bytes into the start of [dst], without allocating.
  Future<void> readInto(Uint8List dst, int n) async {
    if (n == 0) return;
    await _fill(n);
    var written = 0;
    while (written < n) {
      final chunk = _chunks.first;
      final take = (chunk.length - _head) < (n - written) ? chunk.length - _head : n - written;
      dst.setRange(written, written + take, chunk, _head);
      written += take;
      _head += take;
      if (_head == chunk.length) {
        _chunks.removeFirst();
        _head = 0;
      }
    }
    _buffered -= n;
    if (_paused && _buffered < readAhead) {
      _paused = false;
      _sub.resume();
    }
  }

  Future<int> readUint8() async => (await read(1))[0];
  Future<int> readUint16() async => ByteData.sublistView(await read(2)).getUint16(0);
  Future<int> readUint32() async => ByteData.sublistView(await read(4)).getUint32(0);
  Future<int> readUint64() async => ByteData.sublistView(await read(8)).getUint64(0);

  /// Reads one complete frame, enforcing every size limit before allocating.
  /// [maxPayload] bounds data frames (defaults to the protocol maximum).
  Future<Frame> readFrame({int maxPayload = maxChunkSize}) async {
    final type = await readUint8();
    switch (type) {
      case FrameType.control:
        final len = await readUint32();
        if (len == 0 || len > maxControlBytes) {
          throw ProtocolException('too_large', 'Control frame of $len bytes rejected');
        }
        return ControlFrame(FrameCodec.decodeControlBody(await read(len)));
      case FrameType.data:
        final idLen = await readUint16();
        if (idLen == 0 || idLen > maxFileIdBytes) {
          throw ProtocolException('malformed', 'File id length $idLen rejected');
        }
        final idBytes = await read(idLen);
        final fileId = String.fromCharCodes(idBytes);
        if (!_idPattern.hasMatch(fileId)) {
          throw const ProtocolException('malformed', 'Bad file id');
        }
        final chunkIndex = await readUint64();
        final offset = await readUint64();
        final len = await readUint32();
        if (len > maxPayload || len > maxChunkSize) {
          throw ProtocolException('too_large', 'Data frame of $len bytes rejected');
        }
        if (offset < 0 || chunkIndex < 0) {
          throw const ProtocolException('malformed', 'Negative offset');
        }
        // Copy so the payload does not pin a larger socket buffer.
        final payload = await read(len);
        return DataFrame(
          fileId: fileId,
          chunkIndex: chunkIndex,
          offset: offset,
          payload: payload.offsetInBytes == 0 && payload.buffer.lengthInBytes == len
              ? payload
              : Uint8List.fromList(payload),
        );
      default:
        throw ProtocolException('unknown_frame', 'Unknown frame type $type');
    }
  }

  /// Reads one data frame, putting its payload at the start of [dst] (which
  /// also bounds its size). For bulk receivers that reuse their buffers.
  Future<({String fileId, int chunkIndex, int offset, int length})> readDataFrameInto(Uint8List dst) async {
    final type = await readUint8();
    if (type != FrameType.data) throw ProtocolException('unexpected', 'Expected a data frame, got type $type');
    final idLen = await readUint16();
    if (idLen == 0 || idLen > maxFileIdBytes) {
      throw ProtocolException('malformed', 'File id length $idLen rejected');
    }
    final fileId = String.fromCharCodes(await read(idLen));
    if (!_idPattern.hasMatch(fileId)) throw const ProtocolException('malformed', 'Bad file id');
    final chunkIndex = await readUint64();
    final offset = await readUint64();
    final len = await readUint32();
    if (len > dst.length || len > maxChunkSize) {
      throw ProtocolException('too_large', 'Data frame of $len bytes rejected');
    }
    if (offset < 0 || chunkIndex < 0) throw const ProtocolException('malformed', 'Negative offset');
    await readInto(dst, len);
    return (fileId: fileId, chunkIndex: chunkIndex, offset: offset, length: len);
  }

  Future<void> cancel() async {
    _done = true;
    _wake();
    await _sub.cancel();
  }
}
