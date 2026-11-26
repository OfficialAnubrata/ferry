import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:ferry/core/constants.dart';
import 'package:ferry/data/database/database.dart';
import 'package:ferry/domain/models.dart';
import 'package:ferry/networking/protocol/messages.dart';
import 'package:ferry/transfer_engine/integrity_checker.dart';
import 'package:ferry/transfer_engine/lanes.dart' show laneConnectTimeout;
import 'package:ferry/transfer_engine/transfer_manager.dart' show FreeSpaceProbe;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'helpers.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late TestNode a, b;
  var lanes = 4;

  Future<void> setUpPair({int chunk = 256 * 1024, bool ask = false, FreeSpaceProbe? space}) async {
    a = await TestNode.create('Laptop', chunkSize: chunk, lanes: lanes);
    b = await TestNode.create('Phone', chunkSize: chunk, ask: ask, freeSpace: space, lanes: lanes);
    await connectAndPair(a, b);
  }

  setUp(() => lanes = 4);
  tearDown(() async {
    await a.dispose();
    await b.dispose();
  });

  Future<List<TransferFileRow>> sentFiles(String transferId) => a.db.filesOf(transferId);

  Future<void> waitDone(String transferId, {Duration timeout = const Duration(seconds: 60)}) => waitFor(
    () async => (await a.db.transfer(transferId))?.status == TransferStatus.done,
    timeout: timeout,
    what: 'transfer $transferId',
  );

  // Every test runs twice: files of 8 MiB and up on parallel lanes, and
  // everything on the session (the path used when lanes can't connect).
  for (final mode in [4, 0]) {
    group(mode == 0 ? 'on the session:' : 'on lanes:', () {
      setUp(() => lanes = mode);

      test('several files, including empty, Unicode and foldered ones, arrive intact', () async {
        await setUpPair();
        final paths = [
          await a.makeFile('empty.bin', 0),
          await a.makeFile('Résumé final ✓.pdf', 1234),
          await a.makeFile('video.mp4', 3 * 1024 * 1024 + 17),
          await a.makeFile('day1.jpg', 40000),
        ];
        final sources = [
          for (final path in paths.take(3)) await a.source(path),
          await a.source(paths[3], dirs: ['Trip', 'Day 1']),
        ];
        final tid = await a.node.sendFiles(b.id, sources);
        await waitDone(tid);

        final received = await b.files();
        expect(received.map((f) => f.status).toSet(), {FileStatus.done});
        for (final f in received) {
          final original = paths.firstWhere((x) => p.basename(x) == f.filename);
          expect(await sha256OfFile(f.destinationPath!), await sha256OfFile(original), reason: f.filename);
          expect(f.sha256, await sha256OfFile(original));
        }
        final foldered = received.firstWhere((f) => f.filename == 'day1.jpg');
        expect(foldered.destinationPath, p.join(b.inbox, 'Trip', 'Day 1', 'day1.jpg'));
        // Sender sees the delivery receipt.
        expect((await sentFiles(tid)).every((f) => f.status == FileStatus.done), isTrue);
        // No partial files are left behind.
        expect(await Directory(p.join(b.inbox, '.ferry-partial')).list().toList(), isEmpty);
      });

      test('an existing name is never overwritten', () async {
        await setUpPair();
        await Directory(b.inbox).create(recursive: true);
        await File(p.join(b.inbox, 'notes.txt')).writeAsString('mine');
        final path = await a.makeFile('notes.txt', 100);
        await waitDone(await a.node.sendFiles(b.id, [await a.source(path)]));
        await waitDone(await a.node.sendFiles(b.id, [await a.source(path)]));
        expect(await File(p.join(b.inbox, 'notes.txt')).readAsString(), 'mine');
        expect(File(p.join(b.inbox, 'notes (1).txt')).existsSync(), isTrue);
        expect(File(p.join(b.inbox, 'notes (2).txt')).existsSync(), isTrue);
      });

      test('notes go both ways with delivery receipts, and wait for offline devices', () async {
        await setUpPair();
        await a.node.sendNote(b.id, 'Hotspot password: see https://example.org/lab');
        await b.node.sendNote(a.id, 'Got it 👍');
        await waitFor(
          () async => (await a.db.select(a.db.notes).get()).where((n) => n.status == 'delivered').length == 1,
        );
        final atB = await b.db.select(b.db.notes).get();
        expect(atB.map((n) => n.body), containsAll(['Hotspot password: see https://example.org/lab', 'Got it 👍']));

        // B goes away; a note written meanwhile is delivered when it comes back.
        await b.restart();
        await a.node.sendNote(b.id, 'sent while you were gone');
        expect((await a.db.select(a.db.notes).get()).where((n) => n.status == 'pending'), hasLength(1));
        await a.node.connectManual('127.0.0.1', b.node.port);
        await waitFor(
          () async => (await b.db.select(b.db.notes).get()).any((n) => n.body == 'sent while you were gone'),
        );
        await waitFor(
          () async => (await a.db.select(a.db.notes).get())
              .where((n) => n.direction == Direction.send)
              .every((n) => n.status == 'delivered'),
        );
      });

      test('a dropped connection resumes from the receiver’s verified offset', () async {
        await setUpPair(chunk: 256 * 1024);
        a.node.transfers.debugChunkDelay = const Duration(milliseconds: 4);
        final path = await a.makeFile('big.bin', 48 * 1024 * 1024);
        final tid = await a.node.sendFiles(b.id, [await a.source(path)]);
        final fid = (await sentFiles(tid)).single.id;
        // Wait until a good part has been written, then cut the network.
        await waitFor(() async => ((await b.db.file(fid))?.resumeOffset ?? 0) > 8 * 1024 * 1024, what: 'progress');
        a.node.sessionFor(b.id)!.socket.destroy();
        await waitFor(() => a.node.sessionFor(b.id) == null && b.node.sessionFor(a.id) == null, what: 'disconnect');
        final saved = (await b.db.file(fid))!.resumeOffset;
        expect(saved, greaterThan(0));
        expect(File((await b.db.file(fid))!.tempPath!).lengthSync(), greaterThanOrEqualTo(saved));

        // The sender reconnects by itself (trusted device, still nearby).
        await waitDone(tid);
        final row = (await b.db.file(fid))!;
        expect(await sha256OfFile(row.destinationPath!), await sha256OfFile(path));
      });

      test('a receiver that crashes mid-transfer resumes after restarting', () async {
        await setUpPair(chunk: 256 * 1024);
        a.node.transfers.debugChunkDelay = const Duration(milliseconds: 4);
        final path = await a.makeFile('movie.mkv', 40 * 1024 * 1024);
        final tid = await a.node.sendFiles(b.id, [await a.source(path)]);
        final fid = (await sentFiles(tid)).single.id;
        await waitFor(() async => ((await b.db.file(fid))?.resumeOffset ?? 0) > 6 * 1024 * 1024, what: 'progress');
        await b.restart(); // process dies; same disk, same keys
        final afterRestart = (await b.db.file(fid))!;
        expect(afterRestart.status, FileStatus.queued);
        expect(afterRestart.resumeOffset, greaterThan(0));
        await a.node.connectManual('127.0.0.1', b.node.port);
        await waitDone(tid);
        expect(await sha256OfFile((await b.db.file(fid))!.destinationPath!), await sha256OfFile(path));
      });

      test('a sender that restarts picks its queue back up', () async {
        await setUpPair(chunk: 256 * 1024);
        a.node.transfers.debugChunkDelay = const Duration(milliseconds: 4);
        final path = await a.makeFile('archive.zip', 24 * 1024 * 1024);
        final tid = await a.node.sendFiles(b.id, [await a.source(path)]);
        final fid = (await sentFiles(tid)).single.id;
        await waitFor(() async => ((await b.db.file(fid))?.resumeOffset ?? 0) > 2 * 1024 * 1024, what: 'progress');
        final bPort = b.node.port;
        await a.restart();
        await a.node.connectManual('127.0.0.1', bPort);
        await waitDone(tid);
        expect(await sha256OfFile((await b.db.file(fid))!.destinationPath!), await sha256OfFile(path));
      });

      test('a partial file corrupted on disk is caught by the hash and re-sent', () async {
        await setUpPair(chunk: 256 * 1024);
        a.node.transfers.debugChunkDelay = const Duration(milliseconds: 4);
        final path = await a.makeFile('data.bin', 20 * 1024 * 1024);
        final tid = await a.node.sendFiles(b.id, [await a.source(path)]);
        final fid = (await sentFiles(tid)).single.id;
        await waitFor(() async => ((await b.db.file(fid))?.resumeOffset ?? 0) > 4 * 1024 * 1024, what: 'progress');
        await b.restart();
        // Flip bytes inside the already-received part.
        final temp = (await b.db.file(fid))!.tempPath!;
        final raf = await File(temp).open(mode: FileMode.append);
        await raf.setPosition(1000);
        await raf.writeFrom(List.filled(64, 0xEE));
        await raf.close();
        await a.node.connectManual('127.0.0.1', b.node.port);
        await waitDone(tid);
        final row = (await b.db.file(fid))!;
        expect(await sha256OfFile(row.destinationPath!), await sha256OfFile(path));
      });

      test('a truncated partial file resumes from what is really on disk', () async {
        await setUpPair(chunk: 256 * 1024);
        a.node.transfers.debugChunkDelay = const Duration(milliseconds: 4);
        final path = await a.makeFile('t.bin', 16 * 1024 * 1024);
        final tid = await a.node.sendFiles(b.id, [await a.source(path)]);
        final fid = (await sentFiles(tid)).single.id;
        await waitFor(() async => ((await b.db.file(fid))?.resumeOffset ?? 0) > 4 * 1024 * 1024, what: 'progress');
        await b.restart();
        final temp = (await b.db.file(fid))!.tempPath!;
        final raf = await File(temp).open(mode: FileMode.append);
        await raf.truncate(1024 * 1024 + 3);
        await raf.close();
        await a.node.connectManual('127.0.0.1', b.node.port);
        await waitDone(tid);
        expect(await sha256OfFile((await b.db.file(fid))!.destinationPath!), await sha256OfFile(path));
      });

      test('pause, resume and cancel', () async {
        await setUpPair(chunk: 128 * 1024);
        a.node.transfers.debugChunkDelay = const Duration(milliseconds: 4);
        final p1 = await a.makeFile('one.bin', 24 * 1024 * 1024);
        final p2 = await a.makeFile('two.bin', 24 * 1024 * 1024, seed: 9);
        final tid = await a.node.sendFiles(b.id, [await a.source(p1), await a.source(p2)]);
        final ids = (await sentFiles(tid)).map((f) => f.id).toList();

        await waitFor(() async => ((await b.db.file(ids[0]))?.resumeOffset ?? 0) > 1024 * 1024, what: 'progress');
        await a.node.transfers.pause(ids[0]);
        await waitFor(() async => await statusOf(b, ids[0]) == FileStatus.paused, what: 'paused on receiver');
        final pausedAt = (await b.db.file(ids[0]))!.resumeOffset;

        // Like v1's queue, a paused file lets the next one go first.
        await waitFor(() async => (await b.db.file(ids[1]))?.status == FileStatus.active, what: 'second starts');
        await waitFor(
          () async => ((await b.db.file(ids[1]))?.resumeOffset ?? 0) > 1024 * 1024,
          what: 'second progress',
        );
        // The receiver cancels the second file part-way.
        await b.node.transfers.cancel(ids[1]);
        await waitFor(() async => await statusOf(a, ids[1]) == FileStatus.cancelled, what: 'cancel reaches sender');
        expect((await b.db.file(ids[1]))!.tempPath, isNull, reason: 'partial file is deleted');

        // Resuming continues from where the first file stopped, not from zero.
        await a.node.transfers.resume(ids[0]);
        await waitFor(() async => await statusOf(a, ids[0]) == FileStatus.done, what: 'first file');
        expect(pausedAt, greaterThan(0));
        expect(await sha256OfFile((await b.db.file(ids[0]))!.destinationPath!), await sha256OfFile(p1));
        expect((await a.db.transfer(tid))!.status, TransferStatus.done);
      });

      test('“ask before receiving” prompts, and a decline reaches the sender', () async {
        await setUpPair(ask: true);
        final path = await a.makeFile('secret.txt', 10);
        final tid = await a.node.sendFiles(b.id, [await a.source(path)]);
        await waitFor(() => b.events.whereType<IncomingOfferEvent>().isNotEmpty, what: 'offer');
        final offer = b.events.whereType<IncomingOfferEvent>().single;
        expect(offer.deviceName, 'Laptop');
        expect(offer.files.single.name, 'secret.txt');
        offer.decision.complete(false);
        await waitFor(() async => (await a.db.transfer(tid))?.status == TransferStatus.rejected);

        final tid2 = await a.node.sendFiles(b.id, [await a.source(path)]);
        await waitFor(() => b.events.whereType<IncomingOfferEvent>().length == 2);
        b.events.whereType<IncomingOfferEvent>().last.decision.complete(true);
        await waitDone(tid2);
      });

      test('a file that cannot fit is refused up front', () async {
        await setUpPair(space: (_) async => 10 * 1024 * 1024);
        final path = await a.makeFile('huge.bin', 20 * 1024 * 1024);
        final tid = await a.node.sendFiles(b.id, [await a.source(path)]);
        await waitFor(() async => (await a.db.transfer(tid))?.status == TransferStatus.rejected);
        final f = (await sentFiles(tid)).single;
        expect(f.error, contains('Not enough space'));
      });

      test('a source file that changes after queuing is not sent', () async {
        await setUpPair();
        final path = await a.makeFile('draft.txt', 100);
        final src = await a.source(path);
        await b.stop(); // receiver offline, so it stays queued
        final tid = await a.node.transfers.queueSend(b.id, [src]);
        await File(path).writeAsString('edited', mode: FileMode.append);
        await b.restart();
        await a.node.connectManual('127.0.0.1', b.node.port);
        await waitFor(() async => (await a.db.transfer(tid))?.status == TransferStatus.failed);
        expect((await sentFiles(tid)).single.error, contains('changed'));
      });

      test('malicious offers: traversal folders are refused, names are sanitized', () async {
        await setUpPair();
        final s = a.node.sessionFor(b.id)!;
        await s.send({
          'type': Msg.transferRequest,
          'transferId': 'evil1',
          'totalBytes': 3,
          'files': [
            {
              'fileId': 'f1',
              'name': 'x.txt',
              'size': 3,
              'path': ['..', '..', 'etc'],
            },
          ],
        });
        await s.send({
          'type': Msg.transferRequest,
          'transferId': 'evil2',
          'totalBytes': 3,
          'files': [
            {'fileId': 'f2', 'name': '../../../etc/passwd', 'size': 3},
            {'fileId': 'f3', 'name': 'C:\\Windows\\win.ini', 'size': 3},
          ],
        });
        await waitFor(() async => (await b.db.transfer('evil2')) != null);
        expect(await b.db.transfer('evil1'), isNull, reason: 'folder traversal must be rejected outright');
        final names = (await b.db.filesOf('evil2')).map((f) => f.filename).toList();
        expect(names, ['passwd', 'win.ini']);
      });

      test('untrusted peers cannot send files at all', () async {
        a = await TestNode.create('Stranger');
        b = await TestNode.create('Phone');
        await a.node.connectManual('127.0.0.1', b.node.port);
        final s = a.node.sessionFor(b.id)!;
        expect(s.trusted, isFalse);
        await s
            .send({
              'type': Msg.transferRequest,
              'transferId': 'sneaky',
              'totalBytes': 1,
              'files': [
                {'fileId': 'f', 'name': 'a', 'size': 1},
              ],
            })
            .catchError((_) {});
        await waitFor(() => b.node.sessionFor(a.id) == null, what: 'receiver drops the session');
        expect(await b.db.transfer('sneaky'), isNull);
      });

      test('garbage on the wire is dropped without hurting other peers', () async {
        await setUpPair();
        final raw = await SecureSocket.connect('127.0.0.1', b.node.port, onBadCertificate: (_) => true);
        raw.add(List.generate(5000, (i) => i * 7 % 256));
        await raw.flush();
        await raw.drain<void>().timeout(const Duration(seconds: 20), onTimeout: () {});
        raw.destroy();
        final path = await a.makeFile('still-fine.txt', 999);
        await waitDone(await a.node.sendFiles(b.id, [await a.source(path)]));
      });
    });
  }

  for (final towardListener in [true, false]) {
    test(
      'lanes that cannot connect fall back to the session (${towardListener ? 'sending to' : 'receiving from'} the listening side)',
      () async {
        await setUpPair(chunk: 256 * 1024);
        // A dialed B, so A dials the lanes and B listens. B advertises ports
        // nobody listens on, as if a firewall dropped them.
        final dead = <int>[];
        for (var i = 0; i < 4; i++) {
          final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
          dead.add(s.port);
          await s.close();
        }
        b.node.debugLanePool!.debugPorts = dead;
        final (from, to) = towardListener ? (a, b) : (b, a);
        final path = await from.makeFile('clip.mov', 12 * 1024 * 1024);
        final started = DateTime.now();
        final tid = await from.node.sendFiles(to.id, [await from.source(path)]);
        await waitFor(
          () async => (await from.db.transfer(tid))?.status == TransferStatus.done,
          timeout: const Duration(seconds: 30),
          what: 'fallback delivery',
        );
        expect(
          DateTime.now().difference(started),
          lessThan(laneConnectTimeout),
          reason: 'falls back without waiting out the lane timeout',
        );
        final got = (await to.files()).single;
        expect(await sha256OfFile(got.destinationPath!), await sha256OfFile(path));

        // Later files on this connection skip the lanes straight away.
        final path2 = await from.makeFile('clip2.mov', 12 * 1024 * 1024, seed: 3);
        final t2 = DateTime.now();
        final tid2 = await from.node.sendFiles(to.id, [await from.source(path2)]);
        await waitFor(() async => (await from.db.transfer(tid2))?.status == TransferStatus.done, what: 'second file');
        expect(DateTime.now().difference(t2), lessThan(const Duration(seconds: 5)));
      },
    );
  }

  test('memory stays bounded while streaming a large file', () async {
    // Production chunk sizes (1 MiB on the session and on each lane).
    await setUpPair(chunk: defaultChunkSize);
    final path = await a.makeFile('large.bin', 512 * 1024 * 1024);
    final before = ProcessInfo.currentRss;
    var peak = before;
    final timer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      if (ProcessInfo.currentRss > peak) peak = ProcessInfo.currentRss;
    });
    final tid = await a.node.sendFiles(b.id, [await a.source(path)]);
    await waitDone(tid, timeout: const Duration(minutes: 3));
    timer.cancel();
    final growthMb = (peak - before) / (1024 * 1024);
    // ignore: avoid_print
    print('peak RSS growth: ${growthMb.toStringAsFixed(0)} MiB');
    // Both sender and receiver run in this one process. A whole-file buffer
    // would add 512 MiB or more; bounded chunks add a few tens.
    expect(growthMb, lessThan(160), reason: 'peak RSS grew by ${growthMb.toStringAsFixed(0)} MiB');
    final fid = (await sentFiles(tid)).single.id;
    expect(await sha256OfFile((await b.db.file(fid))!.destinationPath!), await sha256OfFile(path));
  }, timeout: const Timeout(Duration(minutes: 4)));
}
