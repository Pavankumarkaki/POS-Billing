/// The cloud sync line on the Settings screen, and the memory behind it.
///
/// Milestone 4. Two things are being protected here.
///
/// The first is that the owner finds out backup has stopped without going
/// looking for it, because the day they go looking is usually the day the
/// phone is already in a drain.
///
/// The second is that "last push" survives a restart. It lived in a notifier
/// through milestone 3b, which meant the only honest answer the morning after
/// was a blank. These tests run a real sale through `BillRepository`, push it
/// over a fake transport, and then read the answer back out of the database
/// the way a fresh app start would.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:restaurant_pos/core/domain.dart';
import 'package:restaurant_pos/data/bill_repository.dart';
import 'package:restaurant_pos/data/settings_repository.dart';
import 'package:restaurant_pos/features/settings/cloud_sync_summary.dart';
import 'package:restaurant_pos/sync/sync_account.dart';
import 'package:restaurant_pos/sync/sync_providers.dart';
import 'package:restaurant_pos/sync/sync_target.dart';
import 'package:restaurant_pos/theme/app_theme.dart';

import '../data/fixture.dart';
import 'harness.dart';

void main() {
  late Fixture f;

  setUp(() async => f = await Fixture.create());
  tearDown(() => f.close());

  Future<void> ringUpOneSale() async {
    final computed = await f.compute();
    await BillRepository(f.db).commitSale(
      computed: computed,
      payments: [PaymentIntent(PaymentMode.cash, computed.total)],
      deviceId: kDeviceId,
      userId: kOwnerId,
    );
  }

  Future<ProviderContainer> show(
    WidgetTester tester, {
    SyncAccountSource? source,
    SyncTarget? target,
    bool firebaseDown = false,
  }) async {
    final container = await pumpScreen(
      tester,
      db: f.db,
      // No session needed: this is a fragment of the Settings screen, which
      // has already done the owner check by the time it is built.
      child: const Scaffold(
        backgroundColor: AppColors.background,
        body: Padding(
          padding: EdgeInsets.all(AppSpace.lg),
          child: CloudSyncSummary(),
        ),
      ),
      syncAccountSource: source,
      syncTarget: target,
      firebaseDown: firebaseDown,
    );
    await tester.pumpAndSettle();
    return container;
  }

  String headline(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(const Key('sync-summary-headline'))).data!;

  String detail(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(const Key('sync-summary-detail'))).data!;

  group('what the owner sees without opening anything', () {
    testWidgets('a device nobody signed in says so, on the Settings page', (
      tester,
    ) async {
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);

      await ringUpOneSale();
      await show(tester, source: source);

      expect(headline(tester), 'Not backing up');
      expect(detail(tester), contains('1 bill is waiting'));
    });

    testWidgets('an unlinked account is distinguished from a signed-out one', (
      tester,
    ) async {
      // These two look identical from the counter and need completely
      // different responses, so the card must not collapse them.
      final source = FakeSyncAccountSource()..claims = const {};
      addTearDown(source.dispose);

      await show(tester, source: source);
      await source.signIn(email: 'till@example.com', password: 'x');
      await tester.pumpAndSettle();

      expect(headline(tester), 'Signed in, but not linked');
      expect(detail(tester), contains('outlet is set'));
    });

    testWidgets('a Firebase that never started is reported here too', (
      tester,
    ) async {
      await show(tester, firebaseDown: true);

      expect(headline(tester), 'Not available');
      expect(detail(tester), contains('Billing is unaffected'));
    });

    testWidgets('signed in with a bill nobody has pushed yet', (tester) async {
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);

      await ringUpOneSale();
      await show(tester, source: source, target: FakeSyncTarget());
      await source.signIn(email: 'till@example.com', password: 'x');
      await tester.pumpAndSettle();

      expect(headline(tester), 'Nothing has gone up yet');
      expect(detail(tester), contains('Sync now'));
    });
  });

  group('after a real push', () {
    testWidgets('the line turns good and the queue is reported empty', (
      tester,
    ) async {
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);
      final target = FakeSyncTarget();

      await ringUpOneSale();
      final container = await show(tester, source: source, target: target);
      await source.signIn(email: 'till@example.com', password: 'x');
      await tester.pumpAndSettle();

      await container.read(syncRunnerProvider.notifier).syncNow();
      await tester.pumpAndSettle();

      expect(target.sent, hasLength(1));
      expect(headline(tester), 'Backing up to the cloud');
      expect(detail(tester), contains('Everything on this phone has gone up'));
      expect(detail(tester), contains('Today at'));
    });

    testWidgets('the time is written where a restart will find it', (
      tester,
    ) async {
      // The whole of this milestone in one assertion: the answer to "when
      // did my bills last leave this phone" is in the database, not in a
      // notifier that dies with the process.
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);

      await ringUpOneSale();
      final container = await show(
        tester,
        source: source,
        target: FakeSyncTarget(),
      );
      await source.signIn(email: 'till@example.com', password: 'x');
      await tester.pumpAndSettle();

      await container.read(syncRunnerProvider.notifier).syncNow();
      await tester.pumpAndSettle();

      final settings = SettingsRepository(f.db);
      final at = await settings.readTime(SettingKeys.syncLastSuccessAt);
      expect(at, isNotNull);
      expect(
        await settings.read(SettingKeys.syncLastError),
        isNull,
        reason: 'a clean push leaves no standing complaint behind',
      );
    });

    testWidgets('a push that reaches nothing records no success', (
      tester,
    ) async {
      // The lie this prevents: a device with no internet reporting that it
      // backed up, because the button was pressed and did not crash.
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);
      final target = FakeSyncTarget()..offline = true;

      await ringUpOneSale();
      final container = await show(tester, source: source, target: target);
      await source.signIn(email: 'till@example.com', password: 'x');
      await tester.pumpAndSettle();

      await container.read(syncRunnerProvider.notifier).syncNow();
      await tester.pumpAndSettle();

      final settings = SettingsRepository(f.db);
      expect(await settings.read(SettingKeys.syncLastSuccessAt), isNull);
      expect(
        await settings.read(SettingKeys.syncLastError),
        contains('Could not reach the server'),
      );
      expect(headline(tester), 'Nothing has gone up yet');
    });

    testWidgets('an empty queue is never recorded as a successful push', (
      tester,
    ) async {
      // A pass with nothing to send makes no network call, so it proves
      // nothing about whether the cloud is reachable. Recording it would
      // make a broken device look healthy for a day.
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);

      final container = await show(
        tester,
        source: source,
        target: FakeSyncTarget(),
      );
      await source.signIn(email: 'till@example.com', password: 'x');
      await tester.pumpAndSettle();

      await container.read(syncRunnerProvider.notifier).syncNow();
      await tester.pumpAndSettle();

      final settings = SettingsRepository(f.db);
      expect(await settings.read(SettingKeys.syncLastSuccessAt), isNull);
      expect(
        await settings.readTime(SettingKeys.syncLastAttemptAt),
        isNotNull,
        reason: 'the attempt still happened and is worth knowing about',
      );
    });

    testWidgets('a refusal is remembered in words the owner can act on', (
      tester,
    ) async {
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);

      await ringUpOneSale();
      final queued = await f.db.select(f.db.outbox).get();
      final target = FakeSyncTarget()
        ..reject.addAll(queued.map((row) => row.opId));

      final container = await show(tester, source: source, target: target);
      await source.signIn(email: 'till@example.com', password: 'x');
      await tester.pumpAndSettle();

      await container.read(syncRunnerProvider.notifier).syncNow();
      await tester.pumpAndSettle();

      final settings = SettingsRepository(f.db);
      expect(
        await settings.read(SettingKeys.syncLastError),
        contains('refused 1 bill'),
      );
      expect(
        await settings.read(SettingKeys.syncLastSuccessAt),
        isNull,
        reason: 'a refused bill did not go up',
      );
    });
  });
}
