/// The Cloud sync screen.
///
/// Worth testing at this level rather than only in units, because the whole
/// point of milestone 3b is that a bill rung up on the device leaves it, and
/// that path runs through the screen, the runner, the drainer and the outbox
/// at once. Everything here uses a real in-memory database with a real sale
/// committed through `BillRepository`, so the row being pushed is a genuine
/// queued bill rather than a hand-written one.
///
/// No Firebase anywhere: the account source and the target are both fakes,
/// which is what the interfaces in `sync_account.dart` and `sync_target.dart`
/// exist for.
///
/// The distinction these tests protect hardest is the one a tired owner has
/// to make at eleven at night: signed in but unlinked (fix the server) is not
/// the same as signed in with no internet (do nothing, the bills are safe).
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:restaurant_pos/core/domain.dart';
import 'package:restaurant_pos/core/money.dart';
import 'package:restaurant_pos/core/tax.dart';
import 'package:restaurant_pos/data/auth_repository.dart';
import 'package:restaurant_pos/data/bill_repository.dart';
import 'package:restaurant_pos/features/settings/cloud_sync_screen.dart';
import 'package:restaurant_pos/providers.dart';
import 'package:restaurant_pos/sync/sync_account.dart';
import 'package:restaurant_pos/sync/sync_target.dart';

import '../data/fixture.dart';
import 'harness.dart';

void main() {
  late Fixture f;

  setUp(() async => f = await Fixture.create());
  tearDown(() => f.close());

  /// One real sale, which leaves one real row in the outbox.
  Future<void> ringUpOneSale() async {
    final computed = computeBill(
      cart: [
        CartLine(
          itemId: kItemBiryani,
          nameSnapshot: 'Chicken Dum Biryani',
          unitPrice: Paise.fromRupees(240),
          qty: 2,
          taxClass: TaxClass.gst5,
        ),
      ],
      config: const TaxConfig(mode: TaxMode.regular5, pricesIncludeTax: false),
      orderType: OrderType.dine,
    );
    await BillRepository(f.db).commitSale(
      computed: computed,
      payments: [PaymentIntent(PaymentMode.cash, computed.total)],
      deviceId: kDeviceId,
      userId: kOwnerId,
    );
  }

  SyncAccount readyAccount() => SyncAccount.forUser(
    email: 'till@example.com',
    claims: const {'outletId': 'outlet-1'},
  );

  Future<ProviderContainer> show(
    WidgetTester tester, {
    SyncAccountSource? source,
    SyncTarget? target,
    bool firebaseDown = false,
    UserRole role = UserRole.owner,
  }) async {
    final container = await pumpScreen(
      tester,
      db: f.db,
      child: const CloudSyncScreen(),
      syncAccountSource: source,
      syncTarget: target,
      firebaseDown: firebaseDown,
      before: (c) => c
          .read(sessionProvider.notifier)
          .signIn(
            Session(
              userId: role == UserRole.owner ? kOwnerId : kStaffId,
              name: role == UserRole.owner ? 'Ravi' : 'Kiran',
              role: role,
              startedAt: DateTime(2026, 11, 9),
            ),
          ),
    );
    await tester.pumpAndSettle();
    return container;
  }

  testWidgets('a cashier cannot set up sync', (tester) async {
    // Sync holds the credentials for the only off-device copy of the tax
    // records. It belongs with the owner, like the rest of Settings.
    final source = FakeSyncAccountSource();
    addTearDown(source.dispose);

    await show(tester, source: source, role: UserRole.staff);

    expect(find.text('Only the owner can set up cloud sync.'), findsOneWidget);
    expect(find.byKey(const Key('sync-sign-in')), findsNothing);
  });

  testWidgets('signed out, it says so plainly and offers sign-in', (
    tester,
  ) async {
    final source = FakeSyncAccountSource();
    addTearDown(source.dispose);

    await show(tester, source: source);

    expect(
      tester.widget<Text>(find.byKey(const Key('sync-status'))).data,
      'Not backing up',
    );
    expect(find.byKey(const Key('sync-email')), findsOneWidget);
    expect(find.byKey(const Key('sync-password')), findsOneWidget);
    expect(
      find.byKey(const Key('sync-now')),
      findsNothing,
      reason: 'nothing to sync to yet',
    );
  });

  testWidgets('Firebase never starting is reported, not hidden', (
    tester,
  ) async {
    // main.dart swallows this failure deliberately. The till works; the
    // owner still has to be able to find out that nothing is backed up.
    await show(tester, firebaseDown: true);

    expect(
      tester.widget<Text>(find.byKey(const Key('sync-status'))).data,
      'Not available',
    );
    expect(find.byKey(const Key('sync-notice')), findsOneWidget);
  });

  testWidgets('a wrong password is said in words, and nothing is signed in', (
    tester,
  ) async {
    final source = FakeSyncAccountSource()..failWith = 'wrong-password';
    addTearDown(source.dispose);

    await show(tester, source: source);

    await tester.enterText(
      find.byKey(const Key('sync-email')),
      'till@example.com',
    );
    await tester.enterText(find.byKey(const Key('sync-password')), 'nope');
    await tester.tap(find.byKey(const Key('sync-sign-in')));
    await tester.pumpAndSettle();

    expect(
      tester.widget<Text>(find.byKey(const Key('sync-notice'))).data,
      'Wrong email or password.',
    );
    expect(
      tester.widget<Text>(find.byKey(const Key('sync-status'))).data,
      'Not backing up',
    );
  });

  testWidgets('an account with no claim is not reported as a bad password', (
    tester,
  ) async {
    // The whole reason this state exists on the screen. Everything the owner
    // typed was right, and every write would still be refused.
    final source = FakeSyncAccountSource()..claims = const {};
    addTearDown(source.dispose);

    await show(tester, source: source);

    await tester.enterText(
      find.byKey(const Key('sync-email')),
      'till@example.com',
    );
    await tester.enterText(find.byKey(const Key('sync-password')), 'hunter2');
    await tester.tap(find.byKey(const Key('sync-sign-in')));
    await tester.pumpAndSettle();

    expect(
      tester.widget<Text>(find.byKey(const Key('sync-status'))).data,
      'Signed in, but not linked',
    );
    expect(
      tester.widget<Text>(find.byKey(const Key('sync-notice'))).data,
      contains('not linked'),
    );
    expect(find.byKey(const Key('sync-refresh')), findsOneWidget);
    expect(
      find.byKey(const Key('sync-now')),
      findsNothing,
      reason: 'pushing now would only collect refusals',
    );
  });

  testWidgets('Refresh picks up a claim set on the server in the meantime', (
    tester,
  ) async {
    final source = FakeSyncAccountSource()..claims = const {};
    addTearDown(source.dispose);

    await show(tester, source: source, target: FakeSyncTarget());

    await tester.enterText(
      find.byKey(const Key('sync-email')),
      'till@example.com',
    );
    await tester.enterText(find.byKey(const Key('sync-password')), 'hunter2');
    await tester.tap(find.byKey(const Key('sync-sign-in')));
    await tester.pumpAndSettle();

    // The claim is granted server-side while the screen is open.
    source.claims = const {'outletId': 'outlet-1'};
    await tester.tap(find.byKey(const Key('sync-refresh')));
    await tester.pumpAndSettle();

    expect(source.refreshes, 1);
    expect(
      tester.widget<Text>(find.byKey(const Key('sync-status'))).data,
      'Backing up to the cloud',
    );
    expect(find.text('Outlet outlet-1'), findsOneWidget);
  });

  group('once signed in and linked', () {
    testWidgets('the waiting bill is counted', (tester) async {
      await ringUpOneSale();

      final source = FakeSyncAccountSource(initial: readyAccount());
      addTearDown(source.dispose);

      await show(tester, source: source, target: FakeSyncTarget());

      expect(
        tester.widget<Text>(find.byKey(const Key('sync-queue-depth'))).data,
        '1 bill still on this device only.',
      );
    });

    testWidgets('Sync now pushes it, and the count falls to zero', (
      tester,
    ) async {
      // Milestone 3b in one test, with the real queue and a fake transport.
      await ringUpOneSale();

      final source = FakeSyncAccountSource(initial: readyAccount());
      addTearDown(source.dispose);
      final target = FakeSyncTarget();

      await show(tester, source: source, target: target);

      await tester.tap(find.byKey(const Key('sync-now')));
      await tester.pumpAndSettle();

      expect(target.sent, hasLength(1), reason: 'the bill left the device');
      expect(
        tester.widget<Text>(find.byKey(const Key('sync-last-run'))).data,
        'sent 1.',
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('sync-queue-depth'))).data,
        'Everything on this device has gone up.',
      );
    });

    testWidgets('no internet keeps the bill and says nothing was lost', (
      tester,
    ) async {
      // The message matters as much as the behaviour: this is the state an
      // owner will see most often, and it must not read as a failure.
      await ringUpOneSale();

      final source = FakeSyncAccountSource(initial: readyAccount());
      addTearDown(source.dispose);
      final target = FakeSyncTarget()..offline = true;

      await show(tester, source: source, target: target);

      await tester.tap(find.byKey(const Key('sync-now')));
      await tester.pumpAndSettle();

      expect(target.sent, isEmpty);
      expect(
        tester.widget<Text>(find.byKey(const Key('sync-last-run'))).data,
        contains('Nothing was lost'),
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('sync-queue-depth'))).data,
        '1 bill still on this device only.',
        reason: 'the bill is still queued, not quietly dropped',
      );
    });

    testWidgets('an empty queue is not reported as a problem', (tester) async {
      final source = FakeSyncAccountSource(initial: readyAccount());
      addTearDown(source.dispose);

      await show(tester, source: source, target: FakeSyncTarget());

      await tester.tap(find.byKey(const Key('sync-now')));
      await tester.pumpAndSettle();

      expect(
        tester.widget<Text>(find.byKey(const Key('sync-last-run'))).data,
        'nothing waiting.',
      );
    });

    testWidgets('a second sale queues again after a successful push', (
      tester,
    ) async {
      // Proves the sent marker is per row rather than a global "done".
      await ringUpOneSale();

      final source = FakeSyncAccountSource(initial: readyAccount());
      addTearDown(source.dispose);
      final target = FakeSyncTarget();

      await show(tester, source: source, target: target);

      await tester.tap(find.byKey(const Key('sync-now')));
      await tester.pumpAndSettle();

      await ringUpOneSale();
      await tester.pumpAndSettle();

      expect(
        tester.widget<Text>(find.byKey(const Key('sync-queue-depth'))).data,
        '1 bill still on this device only.',
      );

      await tester.tap(find.byKey(const Key('sync-now')));
      await tester.pumpAndSettle();

      expect(target.sent, hasLength(2));
      expect(
        target.attempted,
        hasLength(2),
        reason: 'the first bill was not sent a second time',
      );
    });

    testWidgets('signing out stops offering to push', (tester) async {
      await ringUpOneSale();

      final source = FakeSyncAccountSource(initial: readyAccount());
      addTearDown(source.dispose);

      await show(tester, source: source, target: FakeSyncTarget());

      await tester.tap(find.byKey(const Key('sync-sign-out')));
      await tester.pumpAndSettle();

      expect(source.signOuts, 1);
      expect(find.byKey(const Key('sync-now')), findsNothing);
      expect(
        tester.widget<Text>(find.byKey(const Key('sync-status'))).data,
        'Not backing up',
      );
    });
  });

  group('when the bills last left this phone', () {
    testWidgets('a device that has never pushed says Never, not blank', (
      tester,
    ) async {
      // Blank reads as "fine". This is the opposite of fine.
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);

      await ringUpOneSale();
      await show(tester, source: source, target: FakeSyncTarget());
      await source.signIn(email: 'till@example.com', password: 'x');
      await tester.pumpAndSettle();

      expect(
        tester.widget<Text>(find.byKey(const Key('sync-last-push'))).data,
        'Last push: Never',
      );
    });

    testWidgets('after a push it reads from the database, not the run', (
      tester,
    ) async {
      // Milestone 4. The in-memory run above it answers "what just
      // happened"; this answers "is backup working", and has to still be
      // here tomorrow morning.
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);

      await ringUpOneSale();
      await show(tester, source: source, target: FakeSyncTarget());
      await source.signIn(email: 'till@example.com', password: 'x');
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('sync-now')));
      await tester.pumpAndSettle();

      expect(
        tester.widget<Text>(find.byKey(const Key('sync-last-push'))).data,
        startsWith('Last push: Today at'),
      );
    });
  });

  group('catching a phone up', () {
    /// Advances past the pause the backfill leaves between batches.
    ///
    /// `pumpAndSettle` will not: a bare `Future.delayed` schedules no frame,
    /// so there is nothing for it to settle and the timer sits there until
    /// the binding complains the tree was disposed with one pending.
    Future<void> runBackfill(WidgetTester tester) async {
      await tester.tap(find.byKey(const Key('sync-backfill')));
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 500));
      }
      await tester.pumpAndSettle();
    }

    testWidgets('it is offered only once there is somewhere to send', (
      tester,
    ) async {
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);

      await show(tester, source: source, target: FakeSyncTarget());
      expect(find.byKey(const Key('sync-backfill')), findsNothing);

      await source.signIn(email: 'till@example.com', password: 'x');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sync-backfill')), findsOneWidget);
    });

    testWidgets('it empties the queue and says it is done', (tester) async {
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);
      final target = FakeSyncTarget();

      await ringUpOneSale();
      await ringUpOneSale();
      await ringUpOneSale();

      await show(tester, source: source, target: target);
      await source.signIn(email: 'till@example.com', password: 'x');
      await tester.pumpAndSettle();

      await runBackfill(tester);

      expect(target.sent, hasLength(3));
      expect(
        tester
            .widget<Text>(find.byKey(const Key('sync-backfill-summary')))
            .data,
        'Done. 3 sent.',
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('sync-queue-depth'))).data,
        'Everything on this device has gone up.',
      );
    });

    testWidgets('bills left unqueued by a restore are found and sent', (
      tester,
    ) async {
      // The gap this milestone exists for. The queue is empty, so every
      // screen says everything has gone up, and two bills have never been
      // anywhere near the cloud.
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);
      final target = FakeSyncTarget();

      await ringUpOneSale();
      await ringUpOneSale();
      await f.db.delete(f.db.outbox).go();

      await show(tester, source: source, target: target);
      await source.signIn(email: 'till@example.com', password: 'x');
      await tester.pumpAndSettle();

      expect(
        find.textContaining('never queued to go up'),
        findsOneWidget,
        reason: 'an invisible gap is the whole problem',
      );

      await runBackfill(tester);

      expect(target.sent, hasLength(2));
      expect(find.textContaining('never queued to go up'), findsNothing);
    });

    testWidgets('a connection that drops says the rest are still here', (
      tester,
    ) async {
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);
      final target = FakeSyncTarget()..offline = true;

      await ringUpOneSale();
      await show(tester, source: source, target: target);
      await source.signIn(email: 'till@example.com', password: 'x');
      await tester.pumpAndSettle();

      await runBackfill(tester);

      expect(
        tester
            .widget<Text>(find.byKey(const Key('sync-backfill-summary')))
            .data,
        contains('still here'),
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('sync-queue-depth'))).data,
        contains('1 bill still on this device'),
      );
    });
  });
}
