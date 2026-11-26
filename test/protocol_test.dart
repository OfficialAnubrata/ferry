import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:ferry/core/constants.dart';
import 'package:ferry/networking/protocol/byte_reader.dart';
import 'package:ferry/networking/protocol/frame.dart';
import 'package:ferry/networking/protocol/messages.dart';
import 'package:flutter_test/flutter_test.dart';

/// Splits [bytes] into random-sized slices, as TCP may deliver them.
Stream<List<int>> fragmented(Uint8List bytes, {int seed = 1, int maxSlice = 7}) async* {
  final r = Random(seed);
  var i = 0;
  while (i < bytes.length) {
    final n = min(bytes.length - i, 1 + r.nextInt(maxSlice));
    yield Uint8List.sublistView(bytes, i, i + n);
    i += n;
  }
}

Uint8List dataFrame(String id, int idx, int offset, Uint8List payload) {
  final h = FrameCodec.encodeDataHeader(fileId: id, chunkIndex: idx, offset: offset, payloadLength: payload.length);
  return Uint8List.fromList([...h, ...payload]);
}

void main() {
  group('framing', () {
    test('control and data frames survive arbitrary fragmentation', () async {
      final payload = Uint8List.fromList(List.generate(5000, (i) => i % 251));
      final bytes = Uint8List.fromList([
        ...FrameCodec.encodeControl({'type': 'ping', 'n': 1, 'text': 'héllo ✓'}),
        ...dataFrame('abc_123', 7, 28 * 1024 * 1024, payload),
        ...FrameCodec.encodeControl({'type': 'pong'}),
      ]);
      for (var seed = 0; seed < 20; seed++) {
        final r = ByteReader(fragmented(bytes, seed: seed, maxSlice: 1 + seed * 50));
        final a = await r.readFrame() as ControlFrame;
        expect(a.body, {'type': 'ping', 'n': 1, 'text': 'héllo ✓'});
        final d = await r.readFrame() as DataFrame;
        expect(d.fileId, 'abc_123');
        expect(d.chunkIndex, 7);
        expect(d.offset, 28 * 1024 * 1024);
        expect(d.payload, payload);
        expect(((await r.readFrame()) as ControlFrame).type, 'pong');
        await expectLater(r.readFrame(), throwsA(isA<EndOfStream>()));
      }
    });

    test('data header uses the documented big-endian layout', () {
      final h = FrameCodec.encodeDataHeader(fileId: 'ab', chunkIndex: 0x0102, offset: 0x030405, payloadLength: 0x0607);
      expect(h, [
        0x02, // type
        0x00, 0x02, // id length
        0x61, 0x62, // "ab"
        0, 0, 0, 0, 0, 0, 0x01, 0x02, // chunk index
        0, 0, 0, 0, 0, 0x03, 0x04, 0x05, // offset
        0, 0, 0x06, 0x07, // payload length
      ]);
      final c = FrameCodec.encodeControl({'type': 'x'});
      expect(c.sublist(0, 5), [0x01, 0, 0, 0, c.length - 5]);
    });

    test('oversized control frame is rejected from its header alone', () async {
      final ctrl = StreamController<List<int>>();
      final r = ByteReader(ctrl.stream);
      final f = r.readFrame();
      // type + a length just over the limit; no body is ever sent.
      final len = maxControlBytes + 1;
      ctrl.add([FrameType.control, len >> 24, (len >> 16) & 255, (len >> 8) & 255, len & 255]);
      await expectLater(f, throwsA(isA<ProtocolException>().having((e) => e.code, 'code', 'too_large')));
      await ctrl.close();
    });

    test('oversized data payload is rejected before allocation', () async {
      final h = FrameCodec.encodeDataHeader(fileId: 'f', chunkIndex: 0, offset: 0, payloadLength: 16);
      // Patch the length field to 64 MiB.
      final bad = Uint8List.fromList(h);
      ByteData.sublistView(bad).setUint32(bad.length - 4, 64 * 1024 * 1024);
      final r = ByteReader(Stream.value(bad));
      await expectLater(r.readFrame(), throwsA(isA<ProtocolException>()));
    });

    test('unknown frame types, bad ids and bad JSON are rejected', () async {
      await expectLater(ByteReader(Stream.value([0x09])).readFrame(), throwsA(isA<ProtocolException>()));

      final badId = Uint8List.fromList([0x02, 0x00, 0x03, ...'../'.codeUnits]);
      await expectLater(ByteReader(Stream.value(badId)).readFrame(), throwsA(isA<ProtocolException>()));

      final notJson = Uint8List.fromList([0x01, 0, 0, 0, 3, ...'{x]'.codeUnits]);
      await expectLater(ByteReader(Stream.value(notJson)).readFrame(), throwsA(isA<ProtocolException>()));

      final noType = FrameCodec.encodeControl({'type': 'x'});
      final arr = Uint8List.fromList([0x01, 0, 0, 0, 2, ...'[]'.codeUnits]);
      expect(noType, isNotEmpty);
      await expectLater(ByteReader(Stream.value(arr)).readFrame(), throwsA(isA<ProtocolException>()));
    });

    test('truncated stream ends with EndOfStream, not a partial frame', () async {
      final full = FrameCodec.encodeControl({'type': 'ping'});
      final r = ByteReader(Stream.value(full.sublist(0, full.length - 2)));
      await expectLater(r.readFrame(), throwsA(isA<EndOfStream>()));
    });

    test('reader applies backpressure instead of buffering a fast sender', () async {
      final ctrl = StreamController<List<int>>();
      final r = ByteReader(ctrl.stream, readAhead: 1024);
      for (var i = 0; i < 4; i++) {
        ctrl.add(Uint8List(1024));
      }
      await Future<void>.delayed(Duration.zero);
      expect(ctrl.isPaused, isTrue, reason: 'source must pause once read-ahead is full');
      expect(r.buffered, lessThanOrEqualTo(4096));
      await r.read(4096);
      await Future<void>.delayed(Duration.zero);
      expect(ctrl.isPaused, isFalse);
      await r.cancel();
    });
  });

  group('messages', () {
    test('unknown message types are rejected', () {
      expect(() => Message({'type': 'format_disk'}), throwsA(isA<ProtocolException>()));
    });

    test('validators reject wrong types, ranges and sizes', () {
      final m = Message({
        'type': Msg.transferRequest,
        'transferId': 'abc',
        'size': -1,
        'name': 'x' * 300,
        'nonce': 'AAAA',
        'files': [1],
      });
      expect(m.id('transferId'), 'abc');
      expect(() => m.integer('size'), throwsA(isA<ProtocolException>()));
      expect(() => m.str('name'), throwsA(isA<ProtocolException>()));
      expect(() => m.bytes('nonce', length: 32), throwsA(isA<ProtocolException>()));
      expect(() => m.objects('files', max: 10), throwsA(isA<ProtocolException>()));
      expect(() => m.str('missing'), throwsA(isA<ProtocolException>()));
      expect(() => Message({'type': Msg.cancel, 'transferId': '../x'}).id('transferId'), throwsA(isA<ProtocolException>()));
    });
  });
}
