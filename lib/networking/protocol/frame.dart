import 'dart:convert';
import 'dart:typed_data';

import '../../core/constants.dart';

/// Ferry wire framing (all integers big-endian / network byte order).
///
/// Control frame:  type(1)=0x01 | length(4) | UTF-8 JSON object
/// Data frame:     type(1)=0x02 | fileIdLen(2) | fileId | chunkIndex(8) |
///                 offset(8) | payloadLen(4) | payload
///
/// Every length is checked against a hard limit before any memory is
/// allocated for the body.
abstract final class FrameType {
  static const int control = 0x01;
  static const int data = 0x02;
}

class ProtocolException implements Exception {
  const ProtocolException(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => 'ProtocolException($code): $message';
}

sealed class Frame {
  const Frame();
}

class ControlFrame extends Frame {
  const ControlFrame(this.body);
  final Map<String, Object?> body;
  String get type => body['type'] as String;
}

class DataFrame extends Frame {
  const DataFrame({
    required this.fileId,
    required this.chunkIndex,
    required this.offset,
    required this.payload,
  });
  final String fileId;
  final int chunkIndex;
  final int offset;
  final Uint8List payload;
}

abstract final class FrameCodec {
  static Uint8List encodeControl(Map<String, Object?> body) {
    final type = body['type'];
    if (type is! String || type.isEmpty) {
      throw ArgumentError('Control message needs a type');
    }
    final json = utf8.encode(jsonEncode(body));
    if (json.length > maxControlBytes) {
      throw const ProtocolException('too_large', 'Control message too large');
    }
    final out = Uint8List(5 + json.length);
    final view = ByteData.sublistView(out);
    view.setUint8(0, FrameType.control);
    view.setUint32(1, json.length);
    out.setRange(5, out.length, json);
    return out;
  }

  /// Header only; the payload is written separately so it is never copied.
  static Uint8List encodeDataHeader({
    required String fileId,
    required int chunkIndex,
    required int offset,
    required int payloadLength,
  }) {
    final id = utf8.encode(fileId);
    if (id.isEmpty || id.length > maxFileIdBytes) {
      throw ArgumentError('Bad file id');
    }
    if (payloadLength < 0 || payloadLength > maxChunkSize) {
      throw ArgumentError('Bad payload length');
    }
    final out = Uint8List(1 + 2 + id.length + 8 + 8 + 4);
    final view = ByteData.sublistView(out);
    var p = 0;
    view.setUint8(p, FrameType.data);
    p += 1;
    view.setUint16(p, id.length);
    p += 2;
    out.setRange(p, p + id.length, id);
    p += id.length;
    view.setUint64(p, chunkIndex);
    p += 8;
    view.setUint64(p, offset);
    p += 8;
    view.setUint32(p, payloadLength);
    return out;
  }

  static Map<String, Object?> decodeControlBody(Uint8List bytes) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const ProtocolException('malformed', 'Control message is not valid JSON');
    }
    if (decoded is! Map<String, Object?>) {
      throw const ProtocolException('malformed', 'Control message must be an object');
    }
    final type = decoded['type'];
    if (type is! String || type.isEmpty || type.length > 40) {
      throw const ProtocolException('malformed', 'Control message has no type');
    }
    return decoded;
  }
}
