/// Reads the outbox and pushes it at a [SyncTarget].
///
/// The outbox has been written since phase 1 and read by nothing:
/// `bill_repository` and `menu_repository` insert a row inside the same
/// transaction as the change itself, so a queued entry exists if and only if
/// the change was committed. This is the reader.
///
/// The property that matters more than any other here: **billing never waits
/// for this.** The drainer runs off the billing path entirely, a failure is a
/// row that stays unsent, and the app keeps taking money for days offline
/// with the queue growing behind it. There is a test for that, because it is
/// the kind of guarantee that quietly stops being true.
///
/// Retry state is held in memory rather than in the table, so there is no
/// migration for milestone 1. The cost is that a restart retries immediately
/// instead of continuing a backoff, which is harmless: the work is
/// idempotent and an extra attempt is cheaper than a schema change.
library;

import 'dart:async';

import 'package:drift/drift.dart';

import '../core/domain.dart';
import '../data/db.dart';
import 'sync_target.dart';

/// What one pass over the queue did.
class DrainResult {
  const DrainResult({
    required this.sent,
    required this.rejected,
    required this.stopped,
    this.detail,
  });

  /// Entries the target accepted.
  final int sent;

  /// Entries the target refused outright. Stepped over, not retried, and
  /// left unsent in the table so a later version can deal with them once
  /// there is somewhere to record why.
  final int rejected;

  /// True when the pass gave up early because the target asked to be tried
  /// again later. The queue is intact and nothing was lost.
  final bool stopped;

  /// The reason the pass stopped, for the log.
  final String? detail;

  bool get didSomething => sent > 0 || rejected > 0;
}

/// How long to wait after [attempt] consecutive failed passes.
///
/// Doubling from two seconds to a five minute ceiling. The ceiling matters:
/// a restaurant with no internet for a whole service should not be retrying
/// every two seconds for four hours and flattening the battery, and nothing
/// is urgent here because the bills are already safe on the device.
Duration defaultBackoff(int attempt) {
  if (attempt <= 0) return Duration.zero;
  const ceiling = Duration(minutes: 5);
  final seconds = 2 << (attempt - 1).clamp(0, 10);
  final backoff = Duration(seconds: seconds);
  return backoff > ceiling ? ceiling : backoff;
}

class OutboxDrainer {
  OutboxDrainer(
    this._db, {
    required SyncTarget target,
    Duration Function(int attempt)? backoff,
    Future<void> Function(Duration)? sleep,
    this.batchSize = 50,
    this.entities = const {AuditEntity.bill},
  })  :
        // A private initializing formal would name the argument `_target`,
        // which is not an API anyone should have to call.
        // ignore: prefer_initializing_formals
        _target = target,
        _backoff = backoff ?? defaultBackoff,
        _sleep = sleep ?? Future<void>.delayed;

  final PosDatabase _db;
  final SyncTarget _target;
  final Duration Function(int) _backoff;
  final Future<void> Function(Duration) _sleep;

  /// How many entries one pass will attempt. Bounded so a first backfill of
  /// thousands of bills cannot run away: SYNC.md §4 notes that an exhausted
  /// free quota stops responding until midnight Pacific.
  final int batchSize;

  /// Which kinds of entry this drainer sends.
  ///
  /// Bills only, by default, because that is SYNC.md's layer A.
  ///
  /// The goal is full replication, so this filter widens at milestone 7 to
  /// carry menu and settings changes as well. Until then `menu_repository`
  /// writes to the same outbox and those rows would reach a target with
  /// nowhere to put them, so they stay queued and unsent rather than being
  /// refused and skipped.
  final Set<AuditEntity> entities;

  /// opIds the target has refused. Kept for this run only, so they are
  /// stepped over instead of blocking everything behind them.
  final Set<String> _rejected = <String>{};

  bool _running = false;
  int _consecutiveFailures = 0;

  /// How many entries are waiting, for the Settings card.
  ///
  /// A COUNT rather than a length: a backfill asks this between every batch,
  /// and on a phone with a year of bills loading every queued payload into
  /// memory to measure the list would cost more than sending it.
  Future<int> pendingCount() async {
    final wanted = entities.map((e) => e.wireName).toList();
    final count = _db.outbox.opId.count();
    final query = _db.selectOnly(_db.outbox)
      ..addColumns([count])
      ..where(_db.outbox.sentAt.isNull() & _db.outbox.entity.isIn(wanted));
    final row = await query.getSingle();
    return row.read(count) ?? 0;
  }

  /// One pass over the queue, oldest first.
  ///
  /// Never throws. A target that throws anyway is treated as a transient
  /// failure, because the alternative is an unhandled error on a background
  /// timer taking the app down mid-sale.
  Future<DrainResult> drainOnce() async {
    final rows = await _unsent(limit: batchSize);

    var sent = 0;
    var rejected = 0;

    for (final row in rows) {
      if (_rejected.contains(row.opId)) continue;

      late final SyncResult result;
      try {
        result = await _target.send(OutboxEntry(
          opId: row.opId,
          entity: row.entity,
          payload: row.payload,
          createdAt: row.createdAt,
        ));
      } on Object catch (e) {
        return DrainResult(
          sent: sent,
          rejected: rejected,
          stopped: true,
          detail: 'the target threw: $e',
        );
      }

      switch (result.outcome) {
        case SyncOutcome.sent:
          await _markSent(row.opId);
          sent++;
        case SyncOutcome.rejected:
          // Stepped over rather than retried for ever. One bad row must not
          // hold up every bill behind it.
          _rejected.add(row.opId);
          rejected++;
        case SyncOutcome.retryLater:
          return DrainResult(
            sent: sent,
            rejected: rejected,
            stopped: true,
            detail: result.detail,
          );
      }
    }

    return DrainResult(sent: sent, rejected: rejected, stopped: false);
  }

  /// Drains, then keeps draining, backing off while the target is unhappy.
  ///
  /// Returns when [stop] is called. Awaiting this is for tests and for a
  /// deliberate "sync now": nothing on the billing path waits for it.
  Future<void> run() async {
    if (_running) return;
    _running = true;

    while (_running) {
      final result = await drainOnce();

      if (result.stopped) {
        _consecutiveFailures++;
      } else {
        _consecutiveFailures = 0;
        // Nothing left to do: wait a beat rather than spin.
        if (!result.didSomething) {
          await _sleep(const Duration(seconds: 30));
          continue;
        }
      }

      if (!_running) return;
      if (_consecutiveFailures > 0) {
        await _sleep(_backoff(_consecutiveFailures));
      }
    }
  }

  /// Asks [run] to finish after its current pass.
  void stop() => _running = false;

  bool get isRunning => _running;

  Future<List<OutboxRow>> _unsent({required int? limit}) {
    final wanted = entities.map((e) => e.wireName).toList();
    final q = _db.select(_db.outbox)
      ..where((o) => o.sentAt.isNull() & o.entity.isIn(wanted))
      ..orderBy([(o) => OrderingTerm.asc(o.createdAt)]);
    if (limit != null) q.limit(limit);
    return q.get();
  }

  Future<void> _markSent(String opId) =>
      (_db.update(_db.outbox)..where((o) => o.opId.equals(opId)))
          .write(OutboxCompanion(sentAt: Value(DateTime.now())));
}
