/// Bringing a phone that has been billing for months up to date.
///
/// Milestone 5. Two different problems wear the same face here, and only one
/// of them is about speed.
///
/// **The queue may not be the whole history.** Every bill since phase 1 was
/// written with an outbox row in the same transaction, so ordinarily the
/// queue is complete. Ordinarily is not always: a restore from a backup taken
/// mid-day, a database carried over from a build before the outbox existed,
/// or any future path that writes a bill without one, leaves bills that
/// nothing will ever send. Those are invisible, because a queue that drains
/// to zero looks finished. [SyncBackfill.enqueueMissing] finds them by
/// invoice number and queues them from the stored rows.
///
/// **The queue may be enormous.** A restaurant that has been billing for six
/// months has thousands of bills, and Firestore's free tier allows 20,000
/// writes a day (SYNC.md §4). Going flat out risks spending the whole day's
/// quota in a minute and leaving the evening's real billing unable to sync at
/// all, which is the opposite of what a backfill is for. So a run is batched,
/// paced, budgeted against the quota day, cancellable, and resumable: nothing
/// here holds state that a restart would lose, because the queue itself is
/// the state.
library;

import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';

import '../core/domain.dart';
import '../data/bill_repository.dart';
import '../data/db.dart';
import '../data/settings_repository.dart';
import 'outbox_drainer.dart';

/// How many writes a backfill may spend in one quota day.
///
/// The free tier allows 20,000. This leaves a quarter of it for the evening's
/// ordinary billing, because a backfill that starves the live queue has got
/// its priorities backwards: today's bills matter more than March's.
///
/// Checked between batches rather than between writes, so a run can overshoot
/// by up to one batch of fifty. Against a margin of five thousand that does
/// not matter, and counting each write would mean a settings write per bill.
const int kDailyWriteBudget = 15000;

/// How long to wait between batches.
///
/// Not about the daily quota, which the budget handles, but about the burst:
/// fifty writes land as fifty round trips, and a phone on a restaurant's wifi
/// doing that in a tight loop for ten minutes gets warm and drops packets.
const Duration kBatchPause = Duration(milliseconds: 400);

/// Which day a write counts against, as `yyyy-mm-dd`.
///
/// Firestore's free quota resets at midnight Pacific, not local midnight and
/// not UTC midnight, so a budget kept on any other day boundary would reset
/// at the wrong moment and could exhaust the real quota before lunch.
///
/// Fixed at UTC-8 rather than following daylight saving. The error is one
/// hour, twice a year, and it falls the safe way: for that hour the budget
/// believes it is still yesterday and keeps spending against the old day's
/// allowance, which is conservative.
String quotaDay(DateTime now) {
  final pacific = now.toUtc().subtract(const Duration(hours: 8));
  final m = pacific.month.toString().padLeft(2, '0');
  final d = pacific.day.toString().padLeft(2, '0');
  return '${pacific.year}-$m-$d';
}

/// Why a run stopped.
enum BackfillStop {
  /// The queue is empty. This is the one the owner wants.
  finished,

  /// Today's share of the free quota is spent. The rest goes tomorrow and
  /// nothing is lost.
  outOfBudget,

  /// The server stopped answering. The queue is intact.
  unreachable,

  /// The owner pressed stop.
  cancelled,

  /// Something refused every bill it was offered, so pressing on would only
  /// burn quota refusing them again.
  refused,
}

/// Where a run got to.
class BackfillProgress {
  const BackfillProgress({
    required this.queued,
    required this.sent,
    required this.rejected,
    required this.running,
    this.stop,
  });

  const BackfillProgress.idle()
    : queued = 0,
      sent = 0,
      rejected = 0,
      running = false,
      stop = null;

  /// How many bills were waiting when the run started, including any this
  /// run queued itself. The denominator the owner watches.
  final int queued;

  final int sent;
  final int rejected;
  final bool running;

  /// Null while running.
  final BackfillStop? stop;

  int get done => sent + rejected;
  int get remaining => queued - done < 0 ? 0 : queued - done;

  /// 0 to 1, or null when there was nothing to do.
  double? get fraction => queued == 0 ? null : (done / queued).clamp(0, 1);

  /// What to show the owner. Plain, because this screen is read by somebody
  /// deciding whether their records are safe.
  String get summary {
    if (running) return 'Sent $sent of $queued...';
    return switch (stop) {
      null => '',
      BackfillStop.finished when sent == 0 && rejected == 0 =>
        'Nothing was waiting.',
      BackfillStop.finished =>
        'Done. $sent sent${rejected > 0 ? ', $rejected refused' : ''}.',
      BackfillStop.outOfBudget =>
        'Sent $sent. That is as much as the free daily allowance covers; '
            'the rest will go tomorrow and nothing is lost.',
      BackfillStop.unreachable =>
        'Sent $sent, then lost the connection. The rest are still here.',
      BackfillStop.cancelled => 'Stopped after $sent. The rest are still here.',
      BackfillStop.refused =>
        'Sent $sent. The server refused $rejected, which stay on this phone.',
    };
  }
}

/// Finds bills nothing would ever send, and empties a large queue politely.
class SyncBackfill {
  SyncBackfill(
    this._db, {
    required OutboxDrainer drainer,
    required SettingsRepository settings,
    Future<void> Function(Duration)? sleep,
    DateTime Function()? clock,
    this.pause = kBatchPause,
    this.dailyBudget = kDailyWriteBudget,
  })  :
        // A private initializing formal would name these arguments
        // `_drainer` and `_settings`, which is not an API anyone should have
        // to call. Same reasoning as `OutboxDrainer`.
        // ignore: prefer_initializing_formals
        _drainer = drainer,
       // ignore: prefer_initializing_formals
       _settings = settings,
       _sleep = sleep ?? Future<void>.delayed,
       _now = clock ?? DateTime.now;

  final PosDatabase _db;
  final OutboxDrainer _drainer;
  final SettingsRepository _settings;
  final Future<void> Function(Duration) _sleep;
  final DateTime Function() _now;

  final Duration pause;
  final int dailyBudget;

  bool _running = false;

  /// How many bills exist with no `bill_created` entry in the outbox.
  ///
  /// Matched on invoice number, because the queued payload does not carry the
  /// bill's id: it carries `invoice_no`, which is unique within a financial
  /// year and is what a human would cross-reference anyway.
  Future<int> missingCount() async {
    final row = await _db
        .customSelect(
          'SELECT COUNT(*) AS n FROM bill b WHERE NOT EXISTS ('
          '  SELECT 1 FROM outbox o'
          '  WHERE o.entity = ?'
          "    AND json_valid(o.payload)"
          "    AND json_extract(o.payload, '\$.op') = 'bill_created'"
          "    AND json_extract(o.payload, '\$.bill.invoice_no') = b.invoice_no"
          ')',
          variables: [Variable<String>(AuditEntity.bill.wireName)],
        )
        .getSingle();
    return row.read<int>('n');
  }

  /// Queues every bill that has no outbox entry, oldest first.
  ///
  /// Idempotent twice over: it only looks at bills with nothing queued, and
  /// the row it writes is keyed on the bill's own id, so a second run inserts
  /// nothing rather than queueing a duplicate. The `opId` becomes the
  /// Firestore document id, which is why that matters: a duplicate here is a
  /// duplicate bill in the cloud copy of the tax records.
  ///
  /// [createdAt] on the queued row is the bill's own time, not now, so a
  /// backfilled bill drains in the order it was rung up.
  Future<int> enqueueMissing({int page = 200}) async {
    var queued = 0;

    while (true) {
      final ids = await _missingBillIds(limit: page);
      if (ids.isEmpty) return queued;

      final bills = await (_db.select(
        _db.bills,
      )..where((b) => b.id.isIn(ids))).get();
      final lines =
          await (_db.select(_db.billLines)
                ..where((l) => l.billId.isIn(ids))
                ..orderBy([(l) => OrderingTerm.asc(l.id)]))
              .get();
      final payments =
          await (_db.select(_db.payments)
                ..where((p) => p.billId.isIn(ids))
                ..orderBy([(p) => OrderingTerm.asc(p.id)]))
              .get();

      final linesFor = <String, List<BillLineRow>>{};
      for (final l in lines) {
        linesFor.putIfAbsent(l.billId, () => []).add(l);
      }
      final paymentsFor = <String, List<PaymentRow>>{};
      for (final p in payments) {
        paymentsFor.putIfAbsent(p.billId, () => []).add(p);
      }

      await _db.batch((b) {
        for (final bill in bills) {
          b.insert(
            _db.outbox,
            OutboxCompanion.insert(
              opId: bill.id,
              entity: AuditEntity.bill,
              payload: jsonEncode({
                'op': 'bill_created',
                'bill': billJsonFromRows(
                  bill: bill,
                  lines: linesFor[bill.id] ?? const [],
                  payments: paymentsFor[bill.id] ?? const [],
                ),
              }),
              createdAt: bill.createdAt,
            ),
            mode: InsertMode.insertOrIgnore,
          );
        }
      });

      queued += bills.length;
      if (bills.length < page) return queued;
    }
  }

  Future<List<String>> _missingBillIds({required int limit}) async {
    final rows = await _db
        .customSelect(
          'SELECT b.id AS id FROM bill b WHERE NOT EXISTS ('
          '  SELECT 1 FROM outbox o'
          '  WHERE o.entity = ?'
          "    AND json_valid(o.payload)"
          "    AND json_extract(o.payload, '\$.op') = 'bill_created'"
          "    AND json_extract(o.payload, '\$.bill.invoice_no') = b.invoice_no"
          ') ORDER BY b.created_at LIMIT ?',
          variables: [
            Variable<String>(AuditEntity.bill.wireName),
            Variable<int>(limit),
          ],
        )
        .get();
    return [for (final r in rows) r.read<String>('id')];
  }

  /// What is left of today's share of the free quota.
  Future<int> remainingBudget() async {
    final today = quotaDay(_now());
    final day = await _settings.read(SettingKeys.syncWritesDay);
    if (day != today) return dailyBudget;
    final spent = int.tryParse(
      await _settings.read(SettingKeys.syncWritesCount) ?? '',
    );
    final left = dailyBudget - (spent ?? 0);
    return left < 0 ? 0 : left;
  }

  Future<void> _spend(int writes) async {
    if (writes <= 0) return;
    final today = quotaDay(_now());
    final day = await _settings.read(SettingKeys.syncWritesDay);
    final spent = day == today
        ? int.tryParse(await _settings.read(SettingKeys.syncWritesCount) ?? '')
        : 0;
    await _settings.write(SettingKeys.syncWritesDay, today);
    await _settings.write(
      SettingKeys.syncWritesCount,
      '${(spent ?? 0) + writes}',
    );
  }

  /// Empties the queue, in batches, within today's budget.
  ///
  /// Queues anything missing first, so the number the owner is shown is the
  /// real total rather than the part that happened to be queued already.
  Future<BackfillProgress> run({
    void Function(BackfillProgress) onProgress = _ignore,
  }) async {
    if (_running) return const BackfillProgress.idle();
    _running = true;

    try {
      await enqueueMissing();

      final queued = await _drainer.pendingCount();
      var sent = 0;
      var rejected = 0;

      BackfillProgress snapshot({bool running = true, BackfillStop? stop}) =>
          BackfillProgress(
            queued: queued,
            sent: sent,
            rejected: rejected,
            running: running,
            stop: stop,
          );

      onProgress(snapshot());

      while (true) {
        if (!_running) {
          return snapshot(running: false, stop: BackfillStop.cancelled);
        }

        // Asked before the budget, so a run that empties the queue using
        // exactly the last of today's allowance reports success rather than
        // telling the owner it ran out with nothing left to send.
        if (await _drainer.pendingCount() == 0) {
          return snapshot(running: false, stop: BackfillStop.finished);
        }

        if (await remainingBudget() <= 0) {
          return snapshot(running: false, stop: BackfillStop.outOfBudget);
        }

        final before = sent;
        final result = await _drainer.drainOnce();
        sent += result.sent;
        rejected += result.rejected;
        await _spend(result.sent);
        onProgress(snapshot());

        if (result.stopped) {
          return snapshot(running: false, stop: BackfillStop.unreachable);
        }
        if (!result.didSomething) {
          return snapshot(running: false, stop: BackfillStop.finished);
        }
        if (sent == before && result.rejected > 0) {
          // A whole batch refused. Pressing on spends quota being refused
          // again; the drainer steps over them within a run, so the next
          // pass would simply find the next batch of the same.
          return snapshot(running: false, stop: BackfillStop.refused);
        }

        await _sleep(pause);
      }
    } finally {
      _running = false;
    }
  }

  /// Asks [run] to stop after the batch it is on. Nothing is lost.
  void stop() => _running = false;

  bool get isRunning => _running;
}

void _ignore(BackfillProgress _) {}
