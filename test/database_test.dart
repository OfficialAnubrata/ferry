import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:ferry/data/database/database.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late FerryDatabase db;
  setUp(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    db = FerryDatabase(NativeDatabase.memory());
  });
  tearDown(() => db.close());

  Future<void> device(String id) => db.upsertDevice(DevicesCompanion.insert(
        id: id,
        name: 'Pixel',
        kind: 'phone',
        platform: 'android',
        publicKey: 'AAAA',
        fingerprint: 'ff',
        firstSeen: 1,
      ));

  test('schema has the indexes and enforces foreign keys', () async {
    final idx = await db.customSelect("SELECT name FROM sqlite_master WHERE type = 'index'").get();
    expect(idx.map((r) => r.read<String>('name')), containsAll(['idx_transfers_created', 'idx_transfer_files_transfer']));
    final fk = await db.customSelect('PRAGMA foreign_keys').getSingle();
    expect(fk.data.values.first, 1);
    await expectLater(
      db.into(db.transferFiles).insert(TransferFilesCompanion.insert(
            id: 'f', transferId: 'missing', position: 0, filename: 'a', fileSize: 1, status: 'queued', createdAt: 1)),
      throwsA(anything),
    );
  });

  test('64-bit sizes survive, and clearing history keeps unfinished work', () async {
    await device('d1');
    const big = 5 * 1024 * 1024 * 1024 + 7; // > 32 bits
    for (final (id, status) in [('t1', TransferStatus.done), ('t2', TransferStatus.active)]) {
      await db.into(db.transfers).insert(TransfersCompanion.insert(
          id: id, deviceId: const Value('d1'), direction: Direction.send, status: status, totalBytes: big, createdAt: 1));
      await db.into(db.transferFiles).insert(TransferFilesCompanion.insert(
          id: 'f$id', transferId: id, position: 0, filename: 'x', fileSize: big, status: status == 'done' ? 'done' : 'active', createdAt: 1));
    }
    expect((await db.file('ft1'))!.fileSize, big);
    await db.clearHistory(deviceId: 'd1');
    expect(await db.transfer('t1'), isNull);
    expect(await db.file('ft1'), isNull, reason: 'files cascade with their transfer');
    expect(await db.transfer('t2'), isNotNull);
  });

  test('forgetting history never removes trust records', () async {
    await device('d2');
    await db.updateDevice('d2', const DevicesCompanion(isTrusted: Value(true)));
    await db.clearHistory();
    expect((await db.device('d2'))!.isTrusted, isTrue);
  });
}
