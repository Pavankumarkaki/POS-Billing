/// The sync object graph.
///
/// Kept out of `providers.dart` so the Firebase plugin imports are not pulled
/// into every file that reads a provider, the widget tests included. Nothing
/// here is built unless something watches it, and a test overrides
/// [syncAccountSourceProvider] to get the whole chain with no plugin.
library;

import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:drift/drift.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/domain.dart';
import '../data/settings_repository.dart';
import '../providers.dart';
import 'firebase_sync_account.dart';
import 'firestore_target.dart';
import 'outbox_drainer.dart';
import 'sync_account.dart';
import 'sync_backfill.dart';
import 'sync_health.dart';
import 'sync_target.dart';

/// Whether Firebase came up at launch.
///
/// `main.dart` initialises it after `runApp` and swallows any failure, so
/// this can legitimately be false on a working till. Everything below
/// degrades to "signed out, nothing syncs", which is the correct behaviour
/// for a device that cannot reach the cloud.
bool get firebaseIsUp => Firebase.apps.isNotEmpty;

/// Signing in and out. Null when Firebase did not start.
///
/// The seam the tests use: override this with a `FakeSyncAccountSource` and
/// the account state, the target and the drainer all follow without a
/// method channel anywhere.
final syncAccountSourceProvider = Provider<SyncAccountSource?>((ref) {
  if (!firebaseIsUp) return null;
  return FirebaseSyncAccountSource(FirebaseAuth.instance);
});

/// Who this device is signed in as, live.
final syncAccountProvider = StreamProvider<SyncAccount>((ref) {
  final source = ref.watch(syncAccountSourceProvider);
  if (source == null) {
    return Stream.value(
      const SyncAccount.unavailable(
        'Firebase did not start on this device, so nothing can sync. '
        'Billing is unaffected.',
      ),
    );
  }
  return source.watch();
});

/// Where bills go. Null until an account that may write them is signed in.
///
/// The outlet id comes from the account's claim, never from device
/// configuration, so this device cannot be pointed at the wrong outlet.
/// Nothing here asks whether Firebase is up: an account that cannot sync
/// already answers that, and keeping the plugin statics out of this chain is
/// what lets a widget test reach the screen without a method channel.
final syncTargetProvider = Provider<SyncTarget?>((ref) {
  final account = ref.watch(syncAccountProvider).value;
  if (account == null || !account.canSync) return null;
  return FirestoreTarget(
    firestore: FirebaseFirestore.instance,
    outletId: account.outletId!,
  );
});

/// The queue reader. Null when there is nowhere to send.
///
/// Built but not started. Nothing on the billing path waits for sync, and
/// nothing starts a background loop yet either: milestone 3b pushes on the
/// owner's explicit "Sync now" so the first real writes to a paid service
/// are ones somebody is watching. The continuous loop is milestone 6, where
/// there is a status card to show what it did.
final outboxDrainerProvider = Provider<OutboxDrainer?>((ref) {
  final target = ref.watch(syncTargetProvider);
  if (target == null) return null;

  final drainer = OutboxDrainer(ref.watch(databaseProvider), target: target);
  // If a later milestone starts the loop, this is what ends it when the
  // account signs out and this provider is rebuilt.
  ref.onDispose(drainer.stop);
  return drainer;
});

/// How many bills are waiting to go up.
///
/// Bills only, matching the drainer's entity filter. Counting everything in
/// the outbox would include the menu and settings rows that layer A does not
/// send yet, so the number would never reach zero and the card would look
/// broken while working correctly.
final syncQueueDepthProvider = StreamProvider<int>((ref) {
  final db = ref.watch(databaseProvider);
  final count = db.outbox.opId.count();
  final query = db.selectOnly(db.outbox)
    ..addColumns([count])
    ..where(
      db.outbox.sentAt.isNull() &
          db.outbox.entity.isIn([AuditEntity.bill.wireName]),
    );
  return query.map((row) => row.read(count) ?? 0).watchSingle();
});

/// The backfill. Null when there is nowhere to send.
///
/// Built fresh each time the target changes, which is right: a run belongs to
/// the account it started under, and signing out should not leave one going.
final syncBackfillProvider = Provider<SyncBackfill?>((ref) {
  final drainer = ref.watch(outboxDrainerProvider);
  if (drainer == null) return null;

  final backfill = SyncBackfill(
    ref.watch(databaseProvider),
    drainer: drainer,
    settings: ref.watch(settingsRepositoryProvider),
  );
  ref.onDispose(backfill.stop);
  return backfill;
});

/// How many bills have no outbox entry at all.
///
/// Ordinarily zero: every bill since phase 1 was queued in the same
/// transaction that wrote it. A number here means a restore or an older
/// database left bills that nothing would ever send, which is exactly the
/// kind of gap that stays invisible because an empty queue looks finished.
final missingBillCountProvider = FutureProvider<int>((ref) async {
  final backfill = ref.watch(syncBackfillProvider);
  if (backfill == null) return 0;
  // Recount after every push, so the card settles to zero once the run has
  // queued and sent them.
  ref.watch(syncStatusProvider);
  return backfill.missingCount();
});

/// Where the current, or last, backfill got to.
final backfillProgressProvider =
    NotifierProvider<BackfillRunner, BackfillProgress>(BackfillRunner.new);

class BackfillRunner extends Notifier<BackfillProgress> {
  @override
  BackfillProgress build() => const BackfillProgress.idle();

  /// Runs until the queue is empty, the daily allowance is spent, the server
  /// stops answering, or [stop] is called.
  Future<BackfillProgress> start() async {
    final backfill = ref.read(syncBackfillProvider);
    if (backfill == null || backfill.isRunning) return state;

    final result = await backfill.run(
      onProgress: (p) {
        // The owner can leave the screen mid-run. The work continues, since
        // the drainer and the queue are not the screen's; only the display
        // of it is lost.
        if (ref.mounted) state = p;
      },
    );
    if (ref.mounted) state = result;
    return result;
  }

  void stop() => ref.read(syncBackfillProvider)?.stop();
}

/// What previous pushes left behind, read from the `setting` table.
///
/// Persisted rather than held in memory because the question the owner
/// actually asks is "are my bills safe", and an answer that resets to blank
/// every time the app restarts cannot answer it. The same table and the same
/// shape as `BackupStatus`, for the same reason.
class SyncStatus {
  const SyncStatus({
    required this.lastSuccessAt,
    required this.lastAttemptAt,
    required this.lastError,
  });

  /// When a document was last accepted by Firestore. Never set by a pass
  /// that found nothing to send: see [SettingKeys.syncLastSuccessAt].
  final DateTime? lastSuccessAt;

  /// When "Sync now" was last tapped, whatever came of it.
  final DateTime? lastAttemptAt;

  /// Why the last attempt did not clear the queue. Null when it did.
  final String? lastError;
}

/// A stream, so a push updates every screen showing the status at once.
final syncStatusProvider = StreamProvider<SyncStatus>((ref) {
  final settings = ref.watch(settingsRepositoryProvider);
  const keys = [
    SettingKeys.syncLastSuccessAt,
    SettingKeys.syncLastAttemptAt,
    SettingKeys.syncLastError,
  ];

  return settings.watchAll(keys).map(
    (values) => SyncStatus(
      lastSuccessAt: DateTime.tryParse(
        values[SettingKeys.syncLastSuccessAt] ?? '',
      )?.toLocal(),
      lastAttemptAt: DateTime.tryParse(
        values[SettingKeys.syncLastAttemptAt] ?? '',
      )?.toLocal(),
      lastError: values[SettingKeys.syncLastError],
    ),
  );
});

/// Whether backup is working, in one line, for the Settings card.
///
/// Deliberately refuses to guess while anything it depends on is still
/// loading. A card that says "Backing up" for half a second before admitting
/// the device is signed out is worse than one that says "Checking".
final syncHealthProvider = Provider<SyncHealth>((ref) {
  const checking = SyncHealth(
    tone: SyncTone.neutral,
    headline: 'Checking...',
    detail: 'Reading the sync account and the queue.',
  );

  final account = ref.watch(syncAccountProvider);
  if (account.hasError) {
    return const SyncHealth(
      tone: SyncTone.bad,
      headline: 'Not backing up',
      detail:
          'Could not read the sync account. Every bill is still safe on this '
          'phone.',
    );
  }

  final state = account.value?.state;
  final queued = ref.watch(syncQueueDepthProvider).value;
  if (state == null || queued == null) return checking;

  final status = ref.watch(syncStatusProvider).value;
  return syncHealth(
    state: state,
    queued: queued,
    lastSuccessAt: status?.lastSuccessAt,
    lastError: status?.lastError,
    now: DateTime.now(),
  );
});

/// What the last "Sync now" did, for the card to show.
class SyncRun {
  const SyncRun({
    required this.at,
    required this.sent,
    required this.rejected,
    required this.stopped,
    this.detail,
  });

  final DateTime at;
  final int sent;
  final int rejected;

  /// True when the pass gave up early. The queue is intact.
  final bool stopped;

  final String? detail;

  /// What to show the owner. Deliberately plain: this screen is read by
  /// somebody deciding whether their bills are safe, not by a developer.
  String get summary {
    if (stopped && sent == 0 && rejected == 0) {
      return 'Could not reach the server. Nothing was lost; the bills are '
          'still queued on this device.';
    }
    final parts = <String>[
      if (sent > 0) 'sent $sent',
      if (rejected > 0) 'refused $rejected',
      if (sent == 0 && rejected == 0) 'nothing waiting',
    ];
    final tail = stopped ? ', then lost the connection' : '';
    return '${parts.join(', ')}$tail.';
  }

  /// Why the queue is not empty, in a sentence worth keeping, or null when
  /// there is nothing wrong.
  ///
  /// Separate from [summary] because this one is persisted and read back
  /// days later on the Settings card, where "sent 0" means nothing. It names
  /// the condition rather than the pass.
  String? get problem {
    if (rejected > 0 && stopped) {
      return 'The server refused ${_bills(rejected)} and then became '
          'unreachable. Nothing was lost.';
    }
    if (rejected > 0) {
      return 'The server refused ${_bills(rejected)}, which are still on '
          'this phone.';
    }
    if (stopped) {
      return 'Could not reach the server. Nothing was lost.';
    }
    return null;
  }

  static String _bills(int n) => n == 1 ? '1 bill' : '$n bills';
}

/// Runs one pass on demand and remembers what happened.
final syncRunnerProvider = NotifierProvider<SyncRunner, SyncRun?>(
  SyncRunner.new,
);

class SyncRunner extends Notifier<SyncRun?> {
  @override
  SyncRun? build() => null;

  /// One pass over the queue.
  ///
  /// Returns null when there is nothing to send to, which the screen reads
  /// as "not signed in" rather than as a failure. The screen disables its
  /// own button while this is in flight, the way the test-print button does;
  /// a double tap would be harmless anyway, because every entry lands on the
  /// document id it already has, but the counts shown would be nonsense.
  Future<SyncRun?> syncNow() async {
    final drainer = ref.read(outboxDrainerProvider);
    if (drainer == null) return null;

    // Read before the await. The owner can leave the screen mid-push, and
    // `ref.read` on a disposed notifier throws; the repository itself
    // outlives this object, so holding it is safe.
    final settings = ref.read(settingsRepositoryProvider);

    final result = await drainer.drainOnce();
    final run = SyncRun(
      at: DateTime.now(),
      sent: result.sent,
      rejected: result.rejected,
      stopped: result.stopped,
      detail: result.detail,
    );

    await _record(settings, run);

    // drainOnce has already done the work and marked the rows, so leaving
    // the screen loses only the display.
    if (!ref.mounted) return run;
    state = run;
    return run;
  }

  /// Writes what happened where it survives a restart.
  ///
  /// Never throws into the caller: a settings row that will not write is not
  /// a reason to tell the owner a push failed when it did not.
  Future<void> _record(SettingsRepository settings, SyncRun run) async {
    try {
      await settings.writeTime(SettingKeys.syncLastAttemptAt, run.at);

      // Only a document the server took counts. A pass over an empty queue
      // makes no network call and proves nothing.
      if (run.sent > 0) {
        await settings.writeTime(SettingKeys.syncLastSuccessAt, run.at);
      }

      final problem = run.problem;
      if (problem == null) {
        await settings.remove(SettingKeys.syncLastError);
      } else {
        await settings.write(SettingKeys.syncLastError, problem);
      }
    } on Object {
      // Nothing to do and nowhere useful to say it. The bills are unaffected.
    }
  }
}
