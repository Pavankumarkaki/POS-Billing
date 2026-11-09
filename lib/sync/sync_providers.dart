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
import '../providers.dart';
import 'firebase_sync_account.dart';
import 'firestore_target.dart';
import 'outbox_drainer.dart';
import 'sync_account.dart';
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

    final result = await drainer.drainOnce();
    final run = SyncRun(
      at: DateTime.now(),
      sent: result.sent,
      rejected: result.rejected,
      stopped: result.stopped,
      detail: result.detail,
    );
    // The owner can leave the screen mid-push; drainOnce has already done
    // the work and marked the rows, so only the display is lost.
    if (!ref.mounted) return run;
    state = run;
    return run;
  }
}
