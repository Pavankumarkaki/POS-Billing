/// The database: table wiring, versioned migrations, and connection setup.
///
/// Flutter note for a Go developer: Drift generates `db.g.dart` from the table
/// classes, the way sqlc generates Go from SQL. The generated file holds the
/// row classes (`BillRow`), the companions used for inserts (`BillsCompanion`)
/// and the typed query builders. It is committed, so a fresh clone builds
/// without running the generator. Regenerate with:
///
///     dart run build_runner build --delete-conflicting-outputs
library;

import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

// These look unused here, and are not: db.g.dart is a `part of` this library,
// so the generated row classes and companions resolve Paise, TaxMode,
// BusinessDate and the rest in this file's import scope, not in tables.dart's.
import '../core/business_date.dart';
import '../core/domain.dart';
import '../core/money.dart';
import '../core/tax.dart';
import 'converters.dart';
import 'tables.dart';

part 'db.g.dart';

/// Bumped for every schema change, with a migration step to match. Migration
/// tests walk every version from 1 to here, so this number and the `onUpgrade`
/// below cannot drift apart unnoticed.
const int kSchemaVersion = 4;

/// The file the database lives in, inside the app's own documents directory.
const String kDatabaseFileName = 'pos.sqlite';

@DriftDatabase(
  tables: [
    Outlets,
    TaxProfileHistory,
    Devices,
    Users,
    Categories,
    Items,
    Bills,
    BillLines,
    Payments,
    AuditLog,
    Outbox,
    Settings,
  ],
)
class PosDatabase extends _$PosDatabase {
  PosDatabase(super.e);

  /// Opens the real database file on the device.
  PosDatabase.open() : super(_openOnDevice());

  /// An in-memory database, for tests. Each call is an isolated instance.
  PosDatabase.memory() : super(NativeDatabase.memory());

  @override
  int get schemaVersion => kSchemaVersion;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          await m.createAll();
          await _createIndexes();
        },
        onUpgrade: (m, from, to) async {
          for (var v = from; v < to; v++) {
            switch (v) {
              case 1:
                // v1 had UNIQUE(device_id, device_seq), which collides on the
                // first bill of a new financial year because the sequence
                // restarts each April. Widened to include fy.
                //
                // SQLite cannot alter a constraint, so the table is
                // recreated and the rows copied.
                //
                // `newColumns` is not optional here, and it is the part that
                // will catch out whoever adds schema v4. TableMigration
                // builds the new table from the table's CURRENT definition
                // and then copies every one of its columns across from the
                // old one. Any column added in a LATER version does not
                // exist in a v1 database, so it has to be declared as new or
                // the copy fails with "no such column". Add a column to
                // `bill` in v4 and it belongs in this list too.
                await m.alterTable(TableMigration(
                  bills,
                  newColumns: [
                    bills.outletName,
                    bills.outletAddress,
                    bills.outletPhone,
                    bills.outletFssaiNo,
                    bills.outletGstin,
                    bills.outletSacCode,
                    bills.tokenNo,
                  ],
                ));
              case 2:
                // The outlet header, snapshotted onto each bill. See the note
                // on those columns in tables.dart: once Settings could change
                // the tax type, the FSSAI number and the GSTIN, rebuilding a
                // reprint's header from the outlet row started producing
                // documents that were wrong.
                //
                // Added nullable and NOT backfilled. Backfilling would stamp
                // today's details onto bills issued under different ones,
                // which is the very thing being fixed. Null means "not
                // recorded", and the print path falls back to the outlet row,
                // which is exactly what those bills did before.
                // Only the ones that are missing. A database coming from v1
                // has already been through case 1, which recreates `bill`
                // with TableMigration, and TableMigration builds the table
                // from its CURRENT definition: the v3 columns are there
                // before this step runs. Adding them again fails, and that
                // path is how an upgrade from the very first build arrives.
                final existing = await _columnsOf('bill');
                for (final column in [
                  bills.outletName,
                  bills.outletAddress,
                  bills.outletPhone,
                  bills.outletFssaiNo,
                  bills.outletGstin,
                  bills.outletSacCode,
                ]) {
                  if (!existing.contains(column.name)) {
                    await m.addColumn(bills, column);
                  }
                }
              case 3:
                // The daily token number. Nullable and not backfilled: old
                // bills printed no token, and a reprint should not invent
                // one. Checked first for the same reason as case 2: a
                // database coming from v1 already has it.
                final existing = await _columnsOf('bill');
                if (!existing.contains(bills.tokenNo.name)) {
                  await m.addColumn(bills, bills.tokenNo);
                }
              default:
                // A schemaVersion raised without a matching step fails loudly
                // rather than leaving a database half a version behind.
                throw StateError(
                  'No migration from schema v$v to v${v + 1}. '
                  'Add one in PosDatabase.migration.',
                );
            }
          }
          await _createIndexes();
        },
        beforeOpen: (details) async {
          // Drift does not turn these on for you, and SQLite defaults them off
          // per connection. Without the first, the references declared in
          // tables.dart would be documentation rather than constraints.
          await customStatement('PRAGMA foreign_keys = ON');

          // Write-ahead logging: a reader never blocks the writer, so printing
          // or a report cannot stall the next sale.
          await customStatement('PRAGMA journal_mode = WAL');

          // Wait rather than fail if the nightly backup is mid-read.
          await customStatement('PRAGMA busy_timeout = 5000');

          if (details.wasCreated) {
            await customStatement('PRAGMA user_version = $kSchemaVersion');
          }
        },
      );

  /// The column names a table actually has right now.
  Future<Set<String>> _columnsOf(String table) async {
    final rows = await customSelect('PRAGMA table_info($table)').get();
    return {for (final r in rows) r.read<String>('name')};
  }

  /// Indexes for the queries the app actually runs: the bills list for a day,
  /// reports over a date range, the item grid, and the audit trail for a bill.
  Future<void> _createIndexes() async {
    const statements = [
      // Reports and the bills list, both of which filter by business day.
      'CREATE INDEX IF NOT EXISTS idx_bill_business_date '
          'ON bill (business_date, status)',
      // The financial-year sequence lookup.
      'CREATE INDEX IF NOT EXISTS idx_bill_device_fy '
          'ON bill (device_id, fy, device_seq)',
      // Looking a bill up by the number a customer quotes.
      'CREATE INDEX IF NOT EXISTS idx_bill_invoice_no ON bill (invoice_no)',
      // Pulling a bill's lines, and the item-wise report.
      'CREATE INDEX IF NOT EXISTS idx_bill_line_bill ON bill_line (bill_id)',
      'CREATE INDEX IF NOT EXISTS idx_bill_line_item ON bill_line (item_id)',
      // Payment-mode breakdown.
      'CREATE INDEX IF NOT EXISTS idx_payment_bill ON payment (bill_id)',
      // The item grid: active items in a category, in sort order.
      'CREATE INDEX IF NOT EXISTS idx_item_category '
          'ON item (category_id, is_active, sort)',
      // The audit trail for one bill, and the log in time order.
      'CREATE INDEX IF NOT EXISTS idx_audit_entity '
          'ON audit_log (entity, entity_id)',
      'CREATE INDEX IF NOT EXISTS idx_audit_at ON audit_log (at)',
      // Whatever a sync phase has not sent yet.
      'CREATE INDEX IF NOT EXISTS idx_outbox_unsent '
          'ON outbox (sent_at, created_at)',
    ];
    for (final sql in statements) {
      await customStatement(sql);
    }
  }
}

QueryExecutor _openOnDevice() {
  return LazyDatabase(() async {
    final dir = await getApplicationDocumentsDirectory();
    final file = File(p.join(dir.path, kDatabaseFileName));
    return NativeDatabase.createInBackground(file);
  });
}
