import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'frame.dart';

/// Serializes every write to a socket. Dart's IOSink forbids `add` while a
/// `flush` is pending, and several parts of a session (pings, acks, file data)
/// write concurrently, so each frame is queued and written as one unit.
///
/// Awaiting the returned future gives backpressure: it completes only once the
/// frame has been handed to the OS socket buffer.
class FrameWriter {
  FrameWriter(this._sink);

  final IOSink _sink;
  Future<void> _tail = Future.value();
  bool _closed = false;

  bool get isClosed => _closed;

  Future<void> sendControl(Map<String, Object?> body) {
    final bytes = FrameCodec.encodeControl(body);
    return _enqueue(() => _sink.add(bytes));
  }

  Future<void> sendData({
    required String fileId,
    required int chunkIndex,
    required int offset,
    required Uint8List payload,
  }) {
    final header = FrameCodec.encodeDataHeader(
      fileId: fileId,
      chunkIndex: chunkIndex,
      offset: offset,
      payloadLength: payload.length,
    );
    return _enqueue(() {
      _sink.add(header);
      _sink.add(payload);
    });
  }

  Future<void> _enqueue(void Function() write) {
    final next = _tail.then((_) async {
      if (_closed) throw const SocketException.closed();
      write();
      await _sink.flush();
    });
    _tail = next.then((_) {}, onError: (_) {});
    return next;
  }

  /// Marks the writer closed; queued writes fail fast.
  void close() {
    _closed = true;
  }
}
