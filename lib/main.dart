/// Entry point.
///
/// Flutter note: ProviderScope is Riverpod's container. Everything in
/// providers.dart is built lazily beneath it, and a test can replace any of
/// them by passing `overrides`.
///
/// Two things here are load-bearing:
///
///   1. **A staged restore is applied before anything opens the database.**
///      The first provider to touch `databaseProvider` opens the file, and
///      from then on it cannot be swapped safely. So [adoptStagedRestore] runs
///      before the container is built, not after.
///
///   2. **The container is built here and handed to the app**, rather than
///      letting `ProviderScope` make its own. The startup backup needs the
///      same database the app uses; a second container would open a second
///      connection to the same file, which is how two writers end up racing.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:workmanager/workmanager.dart';

import 'package:firebase_core/firebase_core.dart';

import 'app.dart';
import 'data/backup_service.dart';
import 'data/backup_worker.dart';
import 'data/db.dart';
import 'firebase_options.dart';
import 'data/settings_repository.dart';
import 'printing/receipt_gallery.dart';
import 'providers.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final docs = await getApplicationDocumentsDirectory();

  // Before the database is opened by anything at all. See the note above.
  final restore = adoptStagedRestore(docs);

  // The fake printer writes receipts here first, privately. The images are
  // then copied to Pictures/Lekka by the gallery below, because the app's
  // own folder is invisible to Gallery and most file managers.
  final receipts = Directory('${docs.path}/receipts');

  final container = ProviderContainer(
    overrides: [
      receiptDirectoryProvider.overrideWithValue(receipts),
      receiptGalleryProvider
          .overrideWithValue(const MethodChannelReceiptGallery()),
    ],
  );

  runApp(
    UncontrolledProviderScope(
      container: container,
      child: const PosApp(),
    ),
  );

  // After runApp, so none of it delays the till. Billing has to work whatever
  // else is broken.
  await _startFirebase();
  await _startBackgroundWork(container, docs, restore);
}

/// Brings Firebase up, and shrugs if it cannot.
///
/// Deliberately after `runApp` and deliberately swallowing its errors. This
/// app sells food with no internet, and sync is a copy of what is already
/// safe on the device. A Firebase that will not start is a reason for the
/// backup to be stale, never a reason for the till to be down.
///
/// Initialised with explicit options rather than from a
/// `google-services.json`, so the `com.google.gms.google-services` Gradle
/// plugin is not needed. That plugin fails the build outright when the file
/// is missing, which would mean committing it or breaking a fresh clone.
Future<void> _startFirebase() async {
  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
  } on Object catch (e) {
    // Nothing reads this yet. When the drainer is wired up it will simply
    // find no target and leave the queue where it is, which is the correct
    // behaviour for a device that cannot reach the cloud.
    debugPrint('Firebase did not start, so nothing will sync: $e');
  }
}

/// Records what the restore did, registers the nightly job, and catches up if
/// the last backup is old.
///
/// Every step is guarded on its own, because a phone whose manufacturer has
/// gutted WorkManager must still open the till.
Future<void> _startBackgroundWork(
  ProviderContainer container,
  Directory docs,
  StagedRestoreOutcome restore,
) async {
  try {
    final db = container.read(databaseProvider);
    final settings = SettingsRepository(db);

    if (!restore.isNothing) {
      // Written where the backup screen will show it. A restore that quietly
      // did not happen is the worst outcome of this whole feature, so it
      // leaves a trace either way.
      await settings.write(
        SettingKeys.restoreNotice,
        restore.applied
            ? 'A backup of ${restore.bills} bills was restored when the app '
                'last started.'
            : restore.error!,
      );
    }

    try {
      if (await settings.readFlag(SettingKeys.backupNightlyEnabled,
          orElse: true)) {
        await Workmanager().initialize(backupCallbackDispatcher);
        await scheduleNightlyBackup();
      }
    } on Object {
      // Nothing to do and nowhere useful to say it. The owner sees the real
      // consequence on the backup screen: the last-success time stops moving.
      // The catch-up below does not depend on any of this having worked.
    }

    await backupIfStale(
      db,
      databaseFile: File('${docs.path}/$kDatabaseFileName'),
    );
  } on Object {
    // Billing must not depend on any of the above.
  }
}
