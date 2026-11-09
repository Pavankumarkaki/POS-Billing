/// The outbox drainer: the queue, the retries, and the promise that billing
/// never waits for any of it.
///
/// All of this runs with no network, no Firebase project and no account,
/// against `FakeSyncTarget`. That is the point of the interface: if these
/// tests ever need a network, the design has gone wrong.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:restaurant_pos/core/domain.dart';
import 'package:restaurant_pos/core/money.dart';
import 'package:restaurant_pos/core/tax.dart';
import 'package:restaurant_pos/data/bill_repository.dart';
import 'package:restaurant_pos/data/db.dart';
import 'package:restaurant_pos/sync/outbox_drainer.dart';
import 'package:restaurant_pos/sync/sync_target.dart';

import '../data/fixture.dart';

void main() {
  late Fixture f;
  late FakeSyncTarget target;

  setUp(() async {
    f = await Fixture.create();
    target = FakeSyncTarget();
  });

  tearDown(() => f.close());

  /// A drainer that never really sleeps, so a test runs in milliseconds
  /// rather than minutes. The durations it was asked to wait are recorded,
  /// which is how the backoff is asserted.
  ({OutboxDrainer drainer, List<Duration> waits}) build({
    int batchSize = 50,
    int stopAfterWaits = 0,
  }) {
    final waits = <Duration>[];
    late OutboxDrainer drainer;
    drainer = OutboxDrainer(
      f.db,
      target: target,
      batchSize: batchSize,
      // Records what it was asked to wait and returns at once, so a test
      // runs in milliseconds rather than minutes. It can also end the loop
      // after a set number of waits: an instant sleep turns run() into a
      // busy loop that starves the event queue, so a test that drives the
      // loop has to decide when it stops rather than pumping and hoping.
      sleep: (d) async {
        waits.add(d);
        if (stopAfterWaits > 0 && waits.length >= stopAfterWaits) {
          drainer.stop();
        }
      },
    );
    return (drainer: drainer, waits: waits);
  }

  /// Queues an entry directly, which is what the repositories do inside the
  /// transaction that writes the change.
  Future<String> queue(String opId, {DateTime? at}) async {
    await f.db.into(f.db.outbox).insert(OutboxCompanion.insert(
          opId: opId,
          entity: AuditEntity.bill,
          payload: '{"id":"$opId"}',
          createdAt: at ?? DateTime(2026, 6, 18, 12),
        ));
    return opId;
  }

  Future<List<OutboxRow>> unsent() =>
      (f.db.select(f.db.outbox)..where((o) => o.sentAt.isNull())).get();

  ComputedBill oneBiryani() => computeBill(
        cart: [
          CartLine(
            itemId: kItemBiryani,
            nameSnapshot: 'Chicken Dum Biryani',
            unitPrice: Paise.fromRupees(240),
            qty: 1,
            taxClass: TaxClass.gst5,
          ),
        ],
        config: const TaxConfig(
          mode: TaxMode.regular5,
          pricesIncludeTax: false,
        ),
        orderType: OrderType.dine,
      );

  group('a pass over the queue', () {
    test('sends everything waiting and marks it sent', () async {
      await queue('a');
      await queue('b');

      final r = await build().drainer.drainOnce();

      expect(r.sent, 2);
      expect(r.stopped, isFalse);
      expect(target.sent, ['a', 'b']);
      expect(await unsent(), isEmpty);
    });

    test('oldest first, so bills arrive in the order they were rung up',
        () async {
      await queue('third', at: DateTime(2026, 6, 18, 14));
      await queue('first', at: DateTime(2026, 6, 18, 12));
      await queue('second', at: DateTime(2026, 6, 18, 13));

      await build().drainer.drainOnce();

      expect(target.sent, ['first', 'second', 'third']);
    });

    test('an already sent entry is not sent again', () async {
      await queue('a');
      await build().drainer.drainOnce();
      await build().drainer.drainOnce();

      expect(target.attempted, ['a'], reason: 'attempted exactly once');
    });

    test('nothing queued is not an error', () async {
      final r = await build().drainer.drainOnce();
      expect(r.sent, 0);
      expect(r.stopped, isFalse);
      expect(r.didSomething, isFalse);
    });

    test('a batch is bounded, so a backfill cannot run away', () async {
      // SYNC.md section 4: an exhausted free quota stops responding until
      // midnight Pacific, so the first backfill must not be a loop over
      // thousands of rows.
      for (var i = 0; i < 10; i++) {
        await queue('op-$i', at: DateTime(2026, 6, 18, 12, i));
      }

      final r = await build(batchSize: 4).drainer.drainOnce();

      expect(r.sent, 4);
      expect(await unsent(), hasLength(6));
    });
  });

  group('when the target cannot be reached', () {
    test('the pass stops and nothing is marked sent', () async {
      await queue('a');
      target.offline = true;

      final r = await build().drainer.drainOnce();

      expect(r.stopped, isTrue);
      expect(r.sent, 0);
      expect(await unsent(), hasLength(1));
    });

    test('the queue survives and drains when it comes back', () async {
      await queue('a');
      await queue('b');
      target.offline = true;
      await build().drainer.drainOnce();

      target.offline = false;
      final r = await build().drainer.drainOnce();

      expect(r.sent, 2);
      expect(target.sent, ['a', 'b']);
    });

    test('entries behind the failure keep their place', () async {
      await queue('a', at: DateTime(2026, 6, 18, 12));
      await queue('b', at: DateTime(2026, 6, 18, 13));
      target.failNextSends = 1;

      final first = await build().drainer.drainOnce();
      expect(first.stopped, isTrue);
      expect(first.sent, 0);

      final second = await build().drainer.drainOnce();
      expect(second.sent, 2);
      expect(target.sent, ['a', 'b'], reason: 'still in order');
    });

    test('a target that throws is treated as transient, not fatal', () async {
      await queue('a');

      final drainer = OutboxDrainer(
        f.db,
        target: _ThrowingTarget(),
        sleep: (_) async {},
      );
      final r = await drainer.drainOnce();

      expect(r.stopped, isTrue);
      expect(r.detail, contains('threw'));
      expect(await unsent(), hasLength(1), reason: 'nothing lost');
    });
  });

  group('when the server refuses an entry', () {
    test('it is stepped over rather than retried for ever', () async {
      await queue('bad', at: DateTime(2026, 6, 18, 12));
      await queue('good', at: DateTime(2026, 6, 18, 13));
      target.reject.add('bad');

      final r = await build().drainer.drainOnce();

      expect(r.rejected, 1);
      expect(r.sent, 1);
      expect(target.sent, ['good'],
          reason: 'one bad row must not block the bill behind it');
    });

    test('it is not attempted again on a later pass', () async {
      await queue('bad');
      target.reject.add('bad');

      final built = build();
      await built.drainer.drainOnce();
      await built.drainer.drainOnce();

      expect(target.attempted, ['bad'],
          reason: 'attempted once, then skipped');
    });

    test('it is left unsent, not quietly marked done', () async {
      // There is nowhere yet to record WHY it failed, so it stays in the
      // table rather than being marked sent and forgotten.
      await queue('bad');
      target.reject.add('bad');

      await build().drainer.drainOnce();

      expect(await unsent(), hasLength(1));
    });
  });

  group('backoff', () {
    test('doubles, and stops doubling at five minutes', () {
      expect(defaultBackoff(0), Duration.zero);
      expect(defaultBackoff(1), const Duration(seconds: 2));
      expect(defaultBackoff(2), const Duration(seconds: 4));
      expect(defaultBackoff(3), const Duration(seconds: 8));
      expect(
        defaultBackoff(20),
        const Duration(minutes: 5),
        reason: 'a service with no internet must not retry forever at speed',
      );
    });

    test('the loop waits longer after each failed pass', () async {
      await queue('a');
      target.offline = true;

      final built = build(stopAfterWaits: 3);
      await built.drainer.run();

      expect(built.waits.length, 3);
      expect(built.waits[1], greaterThan(built.waits[0]));
      expect(built.waits[2], greaterThan(built.waits[1]));
    });

    test('a successful pass resets it', () async {
      await queue('a');
      target.failNextSends = 2;

      final built = build(stopAfterWaits: 4);
      await built.drainer.run();

      expect(target.sent, ['a']);
      // Once it succeeds the loop idles on the long quiet wait rather than
      // a backoff that kept growing.
      expect(built.waits.last, const Duration(seconds: 30));
    });

    test('stop ends the loop', () async {
      final built = build(stopAfterWaits: 1);
      expect(built.drainer.isRunning, isFalse);

      await built.drainer.run();

      expect(built.drainer.isRunning, isFalse, reason: 'the loop ended');
      expect(built.waits, hasLength(1));
    });
  });

  group('billing never waits for sync', () {
    test('a sale commits while the target is unreachable', () async {
      // The guarantee from SYNC.md decision 7, and the one most likely to
      // stop being true by accident. The drainer is running and failing
      // throughout.
      target.offline = true;
      final built = build(stopAfterWaits: 2);
      final draining = built.drainer.run();

      final computed = oneBiryani();
      final saved = await BillRepository(f.db).commitSale(
        computed: computed,
        payments: [PaymentIntent(PaymentMode.cash, computed.total)],
        deviceId: kDeviceId,
        userId: kOwnerId,
      );

      built.drainer.stop();
      await draining;

      expect(saved.invoiceNo.formatted, isNotEmpty);
      final bills = await f.db.select(f.db.bills).get();
      expect(bills, hasLength(1), reason: 'the sale is on the device');
      expect(target.sent, isEmpty, reason: 'and nothing reached the cloud');
    });

    test('the sale it queues is picked up once the target returns', () async {
      final computed = oneBiryani();
      await BillRepository(f.db).commitSale(
        computed: computed,
        payments: [PaymentIntent(PaymentMode.cash, computed.total)],
        deviceId: kDeviceId,
        userId: kOwnerId,
      );

      // The repository queued it in the same transaction as the bill.
      expect(await build().drainer.pendingCount(), 1);

      final r = await build().drainer.drainOnce();
      expect(r.sent, 1);
      expect(await build().drainer.pendingCount(), 0);
    });
  });
}

/// A target that fails the way a badly written one would, by throwing.
class _ThrowingTarget implements SyncTarget {
  @override
  Future<SyncResult> send(OutboxEntry entry) async =>
      throw StateError('no network interface');
}
