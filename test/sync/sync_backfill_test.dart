/// The backfill: finding bills nothing would ever send, and emptying a large
/// queue without spending the whole day's free quota on it.
///
/// Real in-memory database, real sales through `BillRepository`, fake
/// transport. The payload equality test at the end is the important one: it
/// pins `billJsonFromRows` to what a live sale actually queues, and if those
/// two drift the backfilled documents stop matching the live ones.
library;

import 'dart:convert';

import 'package:drift/drift.dart' hide isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:restaurant_pos/core/domain.dart';
import 'package:restaurant_pos/data/bill_repository.dart';
import 'package:restaurant_pos/data/db.dart';
import 'package:restaurant_pos/data/settings_repository.dart';
import 'package:restaurant_pos/sync/outbox_drainer.dart';
import 'package:restaurant_pos/sync/sync_backfill.dart';
import 'package:restaurant_pos/sync/sync_target.dart';

import '../data/fixture.dart';

void main() {
  group('which day a write counts against', () {
    test('Pacific, not local and not UTC', () {
      // 06:00 UTC on 11 November is still 10 November in California, and a
      // budget that rolled over at UTC midnight would hand out a second
      // day's allowance against a quota that has not reset.
      expect(quotaDay(DateTime.utc(2026, 11, 11, 6)), '2026-11-10');
      expect(quotaDay(DateTime.utc(2026, 11, 11, 9)), '2026-11-11');
    });

    test('a local Indian evening is still the same Pacific day', () {
      // 20:00 IST is 14:30 UTC is 06:30 Pacific, the same calendar day.
      expect(quotaDay(DateTime.utc(2026, 11, 10, 14, 30)), '2026-11-10');
    });

    test('it pads to yyyy-mm-dd so it sorts and compares as text', () {
      expect(quotaDay(DateTime.utc(2026, 3, 5, 20)), '2026-03-05');
    });
  });

  group('what the owner is told when a run ends', () {
    BackfillProgress at({
      int queued = 100,
      int sent = 0,
      int rejected = 0,
      BackfillStop? stop,
    }) => BackfillProgress(
      queued: queued,
      sent: sent,
      rejected: rejected,
      running: stop == null,
      stop: stop,
    );

    test('running shows progress against the real total', () {
      expect(at(sent: 40).summary, 'Sent 40 of 100...');
      expect(at(sent: 40).fraction, closeTo(0.4, 0.001));
    });

    test('running out of quota is not a failure, and says so', () {
      // The owner must not conclude that the rest of the bills are lost.
      final summary = at(sent: 15000, stop: BackfillStop.outOfBudget).summary;
      expect(summary, contains('nothing is lost'));
      expect(summary, contains('tomorrow'));
    });

    test('losing the connection says the rest are still here', () {
      expect(
        at(sent: 12, stop: BackfillStop.unreachable).summary,
        contains('still here'),
      );
    });

    test('an empty queue is not dressed up as an achievement', () {
      expect(
        at(queued: 0, stop: BackfillStop.finished).summary,
        'Nothing was waiting.',
      );
      expect(at(queued: 0).fraction, isNull);
    });

    test('refusals are counted separately from successes', () {
      expect(
        at(sent: 90, rejected: 10, stop: BackfillStop.finished).summary,
        'Done. 90 sent, 10 refused.',
      );
    });

    test('progress never reports more remaining than exists', () {
      expect(at(queued: 2, sent: 5, stop: BackfillStop.finished).remaining, 0);
      expect(at(queued: 2, sent: 5).fraction, 1.0);
    });
  });

  group('against a real database', () {
    late Fixture f;
    late SettingsRepository settings;

    setUp(() async {
      f = await Fixture.create();
      settings = SettingsRepository(f.db);
    });
    tearDown(() => f.close());

    Future<void> sell({int n = 1}) async {
      final repo = BillRepository(f.db);
      for (var i = 0; i < n; i++) {
        final computed = await f.compute();
        await repo.commitSale(
          computed: computed,
          payments: [PaymentIntent(PaymentMode.cash, computed.total)],
          deviceId: kDeviceId,
          userId: kOwnerId,
        );
      }
    }

    /// Wipes the queue without touching the bills, which is what a restore
    /// from a stale backup leaves behind.
    Future<void> loseTheQueue() => f.db.delete(f.db.outbox).go();

    SyncBackfill backfillFor(
      SyncTarget target, {
      int batchSize = 50,
      int dailyBudget = kDailyWriteBudget,
      DateTime Function()? clock,
    }) => SyncBackfill(
      f.db,
      drainer: OutboxDrainer(f.db, target: target, batchSize: batchSize),
      settings: settings,
      sleep: (_) async {},
      clock: clock,
      dailyBudget: dailyBudget,
    );

    test('a bill with no outbox row is found and queued', () async {
      await sell(n: 3);
      await loseTheQueue();

      final backfill = backfillFor(FakeSyncTarget());
      expect(await backfill.missingCount(), 3);

      expect(await backfill.enqueueMissing(), 3);
      expect(await backfill.missingCount(), 0);
      expect(await f.outboxCount(), 3);
    });

    test('running it twice does not queue the bill twice', () async {
      // The opId becomes the Firestore document id, so a duplicate here is a
      // duplicate bill in the cloud copy of the tax records.
      await sell(n: 2);
      await loseTheQueue();

      final backfill = backfillFor(FakeSyncTarget());
      await backfill.enqueueMissing();
      expect(await backfill.enqueueMissing(), 0);
      expect(await f.outboxCount(), 2);
    });

    test('a bill that is already queued is left alone', () async {
      await sell(n: 2);

      final backfill = backfillFor(FakeSyncTarget());
      expect(await backfill.missingCount(), 0);
      expect(await backfill.enqueueMissing(), 0);
      expect(await f.outboxCount(), 2);
    });

    test('a bill already sent is not queued again', () async {
      // The queue drains to zero and the rows stay, marked sent. Nothing
      // about that means the bill is missing.
      await sell(n: 1);
      await (f.db.update(f.db.outbox)).write(
        OutboxCompanion(sentAt: Value(DateTime.now())),
      );

      expect(await backfillFor(FakeSyncTarget()).missingCount(), 0);
    });

    test('the queued row keeps the bill\'s own time, not now', () async {
      // The drainer sends oldest first, so a backfilled bill has to sort
      // with the day it was rung up or a year of history lands out of order.
      await sell(n: 1);
      final bill = await f.db.select(f.db.bills).getSingle();
      await loseTheQueue();

      await backfillFor(FakeSyncTarget()).enqueueMissing();
      final row = await f.db.select(f.db.outbox).getSingle();

      expect(row.createdAt, bill.createdAt);
      expect(row.opId, bill.id);
    });

    test('a backfilled payload is what a live sale would have queued', () async {
      // The pin. Two builders produce this shape, and if they drift the
      // backfilled documents stop matching the live ones in Firestore.
      await sell(n: 1);
      final live = await f.db.select(f.db.outbox).getSingle();
      await loseTheQueue();

      await backfillFor(FakeSyncTarget()).enqueueMissing();
      final rebuilt = await f.db.select(f.db.outbox).getSingle();

      final a = jsonDecode(live.payload) as Map<String, Object?>;
      final b = jsonDecode(rebuilt.payload) as Map<String, Object?>;

      // The one field that cannot come back whole: the column keeps whole
      // seconds, the live path had microseconds. Asserted explicitly rather
      // than glossed over, so this stays a known truncation instead of
      // quietly becoming a licence for any difference at all.
      final liveBill = a['bill']! as Map<String, Object?>;
      final rebuiltBill = b['bill']! as Map<String, Object?>;
      expect(
        DateTime.parse(rebuiltBill['created_at']! as String),
        DateTime.parse(
          liveBill['created_at']! as String,
        ).copyWith(microsecond: 0, millisecond: 0),
      );
      liveBill['created_at'] = rebuiltBill['created_at'];

      expect(
        b,
        a,
        reason: 'billJsonFromRows has drifted from BillRepository._billJson',
      );
    });

    test('a full run queues the missing ones and sends everything', () async {
      await sell(n: 5);
      await loseTheQueue();
      await sell(n: 2);

      final target = FakeSyncTarget();
      final progress = await backfillFor(target, batchSize: 3).run();

      expect(progress.stop, BackfillStop.finished);
      expect(progress.queued, 7);
      expect(progress.sent, 7);
      expect(target.sent, hasLength(7));
      expect(await backfillFor(target).missingCount(), 0);
    });

    test('progress is reported as it goes, not only at the end', () async {
      await sell(n: 4);

      final seen = <int>[];
      await backfillFor(
        FakeSyncTarget(),
        batchSize: 1,
      ).run(onProgress: (p) => seen.add(p.sent));

      expect(seen.first, 0, reason: 'the owner sees the total before it moves');
      expect(seen.last, 4);
      expect(seen.length, greaterThan(2));
    });

    test('it stops when today\'s share of the free quota is gone', () async {
      await sell(n: 6);

      final progress = await backfillFor(
        FakeSyncTarget(),
        batchSize: 2,
        dailyBudget: 4,
      ).run();

      expect(progress.stop, BackfillStop.outOfBudget);
      expect(progress.sent, 4);
      expect(
        await settings.read(SettingKeys.syncWritesCount),
        '4',
        reason: 'the spend has to survive a restart or the cap means nothing',
      );
    });

    test('the budget resets on a new quota day', () async {
      await sell(n: 4);
      var now = DateTime.utc(2026, 11, 10, 20);

      final first = await backfillFor(
        FakeSyncTarget(),
        batchSize: 1,
        dailyBudget: 2,
        clock: () => now,
      ).run();
      expect(first.stop, BackfillStop.outOfBudget);
      expect(first.sent, 2);

      now = DateTime.utc(2026, 11, 11, 20);
      final second = await backfillFor(
        FakeSyncTarget(),
        batchSize: 1,
        dailyBudget: 2,
        clock: () => now,
      ).run();

      expect(second.stop, BackfillStop.finished);
      expect(second.sent, 2);
    });

    test('a spend made today is not forgotten by the next run', () async {
      await sell(n: 6);
      final now = DateTime.utc(2026, 11, 10, 20);

      await backfillFor(
        FakeSyncTarget(),
        batchSize: 1,
        dailyBudget: 3,
        clock: () => now,
      ).run();

      final again = await backfillFor(
        FakeSyncTarget(),
        batchSize: 1,
        dailyBudget: 3,
        clock: () => now,
      ).run();

      expect(again.stop, BackfillStop.outOfBudget);
      expect(again.sent, 0, reason: 'the whole allowance went on the first run');
    });

    test('losing the connection leaves the rest queued', () async {
      await sell(n: 4);
      final target = FakeSyncTarget()..failNextSends = 1;

      final progress = await backfillFor(target, batchSize: 1).run();

      expect(progress.stop, BackfillStop.unreachable);
      expect(progress.sent, 0);
      expect(await f.db.select(f.db.outbox).get(), hasLength(4));
    });

    test('a queue of nothing but refusals does not keep burning quota', () async {
      // Without this the run would keep paying for batches that can only be
      // refused again, which is the expensive way to achieve nothing.
      await sell(n: 3);
      final queued = await f.db.select(f.db.outbox).get();
      final target = FakeSyncTarget()
        ..reject.addAll(queued.map((r) => r.opId));

      final progress = await backfillFor(target, batchSize: 3).run();

      expect(progress.stop, BackfillStop.refused);
      expect(progress.sent, 0);
      expect(progress.rejected, 3);
      expect(await settings.read(SettingKeys.syncWritesCount), isNull);
    });

    test('nothing to do finishes immediately and says so', () async {
      final progress = await backfillFor(FakeSyncTarget()).run();

      expect(progress.stop, BackfillStop.finished);
      expect(progress.queued, 0);
      expect(progress.summary, 'Nothing was waiting.');
    });

    test('stopping mid-run keeps the queue intact', () async {
      await sell(n: 6);

      late final SyncBackfill backfill;
      backfill = backfillFor(FakeSyncTarget(), batchSize: 1);
      final progress = await backfill.run(
        onProgress: (p) {
          if (p.sent >= 2) backfill.stop();
        },
      );

      expect(progress.stop, BackfillStop.cancelled);
      expect(progress.sent, 2);
      final left = await f.db.select(f.db.outbox).get();
      expect(left.where((r) => r.sentAt == null), hasLength(4));
    });
  });
}
