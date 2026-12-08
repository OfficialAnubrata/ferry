import 'package:drift/drift.dart';

part 'database.g.dart';

/// Peers this device has seen with an authenticated handshake. The identity
/// key lives here (public), never a private key.
///
/// Addresses of unpaired devices are never stored. A paired device keeps
/// the last few addresses where a session with it came up ([addresses]),
/// because discovery cannot reach every network: broadcast and mDNS stop at
/// routers, so a phone on one router's Wi-Fi and a desktop on another
/// router's LAN only find each other again through a remembered address.
/// Forgetting the device erases them.
@DataClassName('DeviceRow')
class Devices extends Table {
  TextColumn get id => text()(); // derived from the public key
  TextColumn get name => text()();
  TextColumn get kind => text()();
  TextColumn get platform => text()();
  TextColumn get publicKey => text()(); // base64 Ed25519
  TextColumn get fingerprint => text()(); // hex SHA-256 of the key
  BoolColumn get isTrusted => boolean().withDefault(const Constant(false))();
  IntColumn get firstSeen => integer()();
  IntColumn get lastSeen => integer().nullable()();
  IntColumn get pairedAt => integer().nullable()();
  TextColumn get addresses => text().nullable()(); // paired only; JSON, see RememberedAddresses

  @override
  Set<Column> get primaryKey => {id};
}

/// One batch of files sent or received together.
@DataClassName('TransferRow')
class Transfers extends Table {
  TextColumn get id => text()();
  TextColumn get deviceId => text().nullable().references(Devices, #id, onDelete: KeyAction.setNull)();
  TextColumn get direction => text()(); // send | receive
  TextColumn get status => text()(); // see TransferStatus
  IntColumn get totalBytes => integer()();
  IntColumn get transferredBytes => integer().withDefault(const Constant(0))();
  IntColumn get createdAt => integer()();
  IntColumn get completedAt => integer().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

@DataClassName('TransferFileRow')
class TransferFiles extends Table {
  TextColumn get id => text()();
  TextColumn get transferId => text().references(Transfers, #id, onDelete: KeyAction.cascade)();
  IntColumn get position => integer()();
  TextColumn get filename => text()(); // sanitized display name
  TextColumn get relativeDir => text().nullable()(); // sanitized, '/'-joined
  IntColumn get fileSize => integer()();
  TextColumn get mimeType => text().nullable()();
  TextColumn get sha256 => text().nullable()(); // set once verified
  TextColumn get sourcePath => text().nullable()(); // sender only
  IntColumn get sourceModified => integer().nullable()(); // sender only, ms
  TextColumn get destinationPath => text().nullable()(); // receiver, after commit
  TextColumn get tempPath => text().nullable()(); // receiver .part file
  IntColumn get resumeOffset => integer().withDefault(const Constant(0))(); // receiver-verified
  TextColumn get status => text()(); // see FileStatus
  TextColumn get error => text().nullable()();
  IntColumn get createdAt => integer()();
  IntColumn get completedAt => integer().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

@DataClassName('NoteRow')
class Notes extends Table {
  TextColumn get id => text()();
  TextColumn get deviceId => text().nullable().references(Devices, #id, onDelete: KeyAction.setNull)();
  TextColumn get direction => text()(); // send | receive
  TextColumn get body => text()();
  TextColumn get status => text()(); // pending | delivered | received
  IntColumn get createdAt => integer()();
  IntColumn get deliveredAt => integer().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

@DataClassName('SettingRow')
class Settings extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

abstract final class FileStatus {
  static const queued = 'queued'; // waiting for its turn or for the peer
  static const awaiting = 'awaiting'; // offered; peer has not answered yet
  static const active = 'active';
  static const paused = 'paused';
  static const verifying = 'verifying';
  static const done = 'done';
  static const failed = 'failed';
  static const cancelled = 'cancelled';
  static const rejected = 'rejected';

  static const finished = {done, failed, cancelled, rejected};
}

abstract final class TransferStatus {
  static const queued = 'queued';
  static const awaiting = 'awaiting';
  static const active = 'active';
  static const done = 'done';
  static const failed = 'failed';
  static const cancelled = 'cancelled';
  static const rejected = 'rejected';

  static const finished = {done, failed, cancelled, rejected};
}

abstract final class Direction {
  static const send = 'send';
  static const receive = 'receive';
}

/// A file row together with the transfer it belongs to.
class FileWithTransfer {
  const FileWithTransfer(this.file, this.transfer);
  final TransferFileRow file;
  final TransferRow transfer;
}

@DriftDatabase(tables: [Devices, Transfers, TransferFiles, Notes, Settings])
class FerryDatabase extends _$FerryDatabase {
  FerryDatabase(super.e);

  @override
  int get schemaVersion => 2;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          await m.createAll();
          await customStatement('CREATE INDEX IF NOT EXISTS idx_transfers_created ON transfers(created_at DESC)');
          await customStatement('CREATE INDEX IF NOT EXISTS idx_transfers_device ON transfers(device_id)');
          await customStatement('CREATE INDEX IF NOT EXISTS idx_transfer_files_transfer ON transfer_files(transfer_id)');
          await customStatement('CREATE INDEX IF NOT EXISTS idx_notes_device ON notes(device_id, created_at)');
        },
        onUpgrade: (m, from, to) async {
          // One step per version.
          if (from < 2) await m.addColumn(devices, devices.addresses);
        },
        beforeOpen: (details) async {
          await customStatement('PRAGMA foreign_keys = ON');
        },
      );

  // ---- devices ----------------------------------------------------------------
  Future<DeviceRow?> device(String id) =>
      (select(devices)..where((d) => d.id.equals(id))).getSingleOrNull();

  Stream<List<DeviceRow>> watchDevices() =>
      (select(devices)..orderBy([(d) => OrderingTerm.desc(d.lastSeen)])).watch();

  Future<List<DeviceRow>> trustedDevices() =>
      (select(devices)..where((d) => d.isTrusted.equals(true))).get();

  Future<void> upsertDevice(DevicesCompanion row) => into(devices).insertOnConflictUpdate(row);

  Future<void> updateDevice(String id, DevicesCompanion row) =>
      (update(devices)..where((d) => d.id.equals(id))).write(row);

  // ---- transfers ----------------------------------------------------------------
  Future<TransferRow?> transfer(String id) =>
      (select(transfers)..where((t) => t.id.equals(id))).getSingleOrNull();

  Future<List<TransferFileRow>> filesOf(String transferId) => (select(transferFiles)
        ..where((f) => f.transferId.equals(transferId))
        ..orderBy([(f) => OrderingTerm.asc(f.position)]))
      .get();

  Future<TransferFileRow?> file(String id) =>
      (select(transferFiles)..where((f) => f.id.equals(id))).getSingleOrNull();

  Future<void> updateFile(String id, TransferFilesCompanion row) =>
      (update(transferFiles)..where((f) => f.id.equals(id))).write(row);

  Future<void> updateTransfer(String id, TransfersCompanion row) =>
      (update(transfers)..where((t) => t.id.equals(id))).write(row);

  /// Outgoing transfers that still have work to do for [deviceId].
  Future<List<TransferRow>> unfinishedOutgoing(String deviceId) => (select(transfers)
        ..where((t) =>
            t.deviceId.equals(deviceId) &
            t.direction.equals(Direction.send) &
            t.status.isNotIn(TransferStatus.finished))
        ..orderBy([(t) => OrderingTerm.asc(t.createdAt)]))
      .get();

  Future<List<TransferRow>> unfinishedIncoming() => (select(transfers)
        ..where((t) => t.direction.equals(Direction.receive) & t.status.isNotIn(TransferStatus.finished)))
      .get();

  Stream<List<FileWithTransfer>> watchFiles({String? deviceId}) {
    final q = select(transferFiles).join([innerJoin(transfers, transfers.id.equalsExp(transferFiles.transferId))]);
    if (deviceId != null) q.where(transfers.deviceId.equals(deviceId));
    q.orderBy([OrderingTerm.asc(transferFiles.createdAt), OrderingTerm.asc(transferFiles.position)]);
    return q.watch().map((rows) => [
          for (final r in rows) FileWithTransfer(r.readTable(transferFiles), r.readTable(transfers)),
        ]);
  }

  // ---- notes ----------------------------------------------------------------------
  Stream<List<NoteRow>> watchNotes({String? deviceId}) {
    final q = select(notes)..orderBy([(n) => OrderingTerm.asc(n.createdAt)]);
    if (deviceId != null) q.where((n) => n.deviceId.equals(deviceId));
    return q.watch();
  }

  Future<List<NoteRow>> pendingNotes(String deviceId) => (select(notes)
        ..where((n) => n.deviceId.equals(deviceId) & n.status.equals('pending'))
        ..orderBy([(n) => OrderingTerm.asc(n.createdAt)]))
      .get();

  // ---- settings ---------------------------------------------------------------------
  Future<String?> setting(String key) async =>
      (await (select(settings)..where((s) => s.key.equals(key))).getSingleOrNull())?.value;

  Future<void> setSetting(String key, String value) =>
      into(settings).insertOnConflictUpdate(SettingsCompanion.insert(key: key, value: value));

  // ---- history ------------------------------------------------------------------------
  /// Removes finished items from history. Files on disk are never touched.
  Future<void> clearHistory({String? deviceId}) => transaction(() async {
        final finished = TransferStatus.finished.toList();
        final tq = select(transfers)..where((t) => t.status.isIn(finished));
        if (deviceId != null) tq.where((t) => t.deviceId.equals(deviceId));
        final ids = (await tq.get()).map((t) => t.id).toList();
        await (delete(transfers)..where((t) => t.id.isIn(ids))).go();
        final nq = delete(notes)..where((n) => n.status.isNotIn(['pending']));
        if (deviceId != null) nq.where((n) => n.deviceId.equals(deviceId));
        await nq.go();
      });
}
