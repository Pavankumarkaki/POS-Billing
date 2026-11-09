/// The cloud sync line on the Settings screen.
///
/// Milestone 4. Milestone 3b put everything behind a button, which means the
/// owner only learns that backup stopped working on the day they go looking,
/// and the day they go looking is usually the day the phone is already gone.
/// This is the line that tells them without being asked.
///
/// It owns no judgement: `syncHealthProvider` decides what to say, and this
/// decides what colour to say it in.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../sync/sync_health.dart';
import '../../sync/sync_providers.dart';
import '../../theme/app_theme.dart';

class CloudSyncSummary extends ConsumerWidget {
  const CloudSyncSummary({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final health = ref.watch(syncHealthProvider);

    final colour = switch (health.tone) {
      SyncTone.good => AppColors.primary,
      SyncTone.warn => AppColors.warnText,
      SyncTone.bad => AppColors.dangerText,
      SyncTone.neutral => AppColors.muted,
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            // A shape as well as a colour. Roughly one man in twelve here
            // cannot tell the green from the amber, and this line is the
            // whole point of the card.
            Icon(
              switch (health.tone) {
                SyncTone.good => Icons.cloud_done,
                SyncTone.warn => Icons.cloud_off,
                SyncTone.bad => Icons.error_outline,
                SyncTone.neutral => Icons.cloud_queue,
              },
              size: 20,
              color: colour,
            ),
            const SizedBox(width: AppSpace.sm),
            Expanded(
              child: Text(
                health.headline,
                key: const Key('sync-summary-headline'),
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: colour,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpace.xs),
        Text(
          health.detail,
          key: const Key('sync-summary-detail'),
          style: const TextStyle(fontSize: 15, color: AppColors.muted),
        ),
      ],
    );
  }
}
