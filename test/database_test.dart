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

  test('upgrading from schema 1 keeps paired devices and adds remembered addresses', () async {
    final old = FerryDatabase(NativeDatabase.memory(setup: (raw) {
      // The devices table as version 1 created it.
      raw.execute('CREATE TABLE devices (id TEXT NOT NULL PRIMARY KEY, name TEXT NOT NULL, kind TEXT NOT NULL, '
          'platform TEXT NOT NULL, public_key TEXT NOT NULL, fingerprint TEXT NOT NULL, '
          'is_trusted INTEGER NOT NULL DEFAULT 0 CHECK (is_trusted IN (0, 1)), first_seen INTEGER NOT NULL, '
          'last_seen INTEGER NULL, paired_at INTEGER NULL)');
      raw.execute("INSERT INTO devices (id, name, kind, platform, public_key, fingerprint, is_trusted, first_seen) "
          "VALUES ('d1', 'Pixel', 'phone', 'android', 'AAAA', 'ff', 1, 1)");
      raw.execute('PRAGMA user_version = 1');
    }));
    addTearDown(old.close);
    final row = (await old.device('d1'))!;
    expect(row.isTrusted, isTrue);
    expect(row.addresses, isNull);
    await old.updateDevice('d1', const DevicesCompanion(addresses: Value('[{"a":"192.168.3.100","p":48765}]')));
    expect((await old.device('d1'))!.addresses, contains('192.168.3.100'));
  });

  test('an upsert from a new session keeps the remembered addresses', () async {
    await device('d1');
    await db.updateDevice('d1', const DevicesCompanion(addresses: Value('[]')));
    await device('d1');
    expect((await db.device('d1'))!.addresses, '[]');
  });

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
