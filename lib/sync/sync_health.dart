/// Whether cloud backup is actually working, in one line.
///
/// Milestone 3b gave the owner a screen to open. This is the sentence that
/// tells them whether they need to open it, and it is the whole of milestone
/// 4's judgement, kept pure so every awkward combination is tested without a
/// widget, a database or a network.
///
/// The question it answers is narrower than it looks. "Is sync on" is easy
/// and useless: an account can be signed in, linked, and perfectly idle while
/// a fortnight of bills sits on the phone. What matters is whether anything
/// has actually reached Firestore lately, measured against whether anything
/// is waiting to.
///
/// Two rules keep it honest:
///
///   * A pass over an empty queue is not a success. It makes no network call,
///     so it proves nothing. Only a document the server accepted counts.
///   * An old last-push is only a problem when something is waiting. Once
///     everything on the device has gone up there is nothing to be late
///     with, and ageing that into a warning would train the owner to ignore
///     the warning that matters.
library;

import '../core/when.dart';
import 'sync_account.dart';

/// How long a queue may sit unsent before the owner should be told.
///
/// A day. Nothing is automatic yet (SYNC.md Decision 18), so the expected
/// rhythm is one push at the end of each service; a queue that has survived a
/// whole day has survived a missed push, which is exactly when a quiet
/// failure starts costing records.
const Duration kSyncStaleAfter = Duration(hours: 24);

/// How much attention the line deserves.
enum SyncTone {
  /// Nothing is known yet.
  neutral,

  /// Working.
  good,

  /// Working in principle, but something needs doing.
  warn,

  /// Not backing up at all.
  bad,
}

/// One headline, one detail, one colour.
class SyncHealth {
  const SyncHealth({
    required this.tone,
    required this.headline,
    required this.detail,
  });

  final SyncTone tone;

  /// Three or four words, read at a glance.
  final String headline;

  /// The sentence under it, naming what is waiting and what to do.
  final String detail;

  /// Whether the owner should look at the Cloud sync screen.
  bool get needsAttention => tone == SyncTone.warn || tone == SyncTone.bad;
}

/// The line the Settings card shows.
///
/// [queued] is bills only, matching what the drainer sends, so it can reach
/// zero. [lastSuccessAt] is when a document was last accepted, not when a
/// button was last pressed.
SyncHealth syncHealth({
  required SyncAccountState state,
  required int queued,
  required DateTime? lastSuccessAt,
  required String? lastError,
  required DateTime now,
}) {
  final waiting = _waiting(queued);

  switch (state) {
    case SyncAccountState.unavailable:
      return SyncHealth(
        tone: SyncTone.bad,
        headline: 'Not available',
        detail:
            'Cloud sync did not start on this device. Billing is unaffected, '
            'and $waiting.',
      );

    case SyncAccountState.signedOut:
      return SyncHealth(
        tone: SyncTone.bad,
        headline: 'Not backing up',
        detail:
            'No account is signed in, so nothing has left this phone, where '
            '$waiting.',
      );

    case SyncAccountState.notLinked:
      return SyncHealth(
        tone: SyncTone.warn,
        headline: 'Signed in, but not linked',
        detail:
            'The server will refuse these bills until the outlet is set on '
            'the account. Meanwhile $waiting.',
      );

    case SyncAccountState.ready:
      final when = describeWhen(lastSuccessAt, now: now);

      if (queued == 0) {
        // Nothing is waiting, so nothing can be late. Said plainly rather
        // than hedged: this is the state the owner is hoping to see.
        return SyncHealth(
          tone: SyncTone.good,
          headline: 'Backing up to the cloud',
          detail: lastSuccessAt == null
              ? 'Nothing is waiting to go up.'
              : 'Everything on this phone has gone up. Last push $when.',
        );
      }

      if (lastSuccessAt == null) {
        return SyncHealth(
          tone: SyncTone.warn,
          headline: 'Nothing has gone up yet',
          detail:
              'Nothing has reached the cloud, and $waiting. Open cloud sync '
              'and tap Sync now.',
        );
      }

      final stale = now.difference(lastSuccessAt) > kSyncStaleAfter;
      if (stale || lastError != null) {
        return SyncHealth(
          tone: SyncTone.warn,
          headline: 'Falling behind',
          detail: lastError != null
              ? 'Last push $when, and $waiting. $lastError'
              : 'The last push was $when, and $waiting.',
        );
      }

      return SyncHealth(
        tone: SyncTone.good,
        headline: 'Backing up to the cloud',
        detail: 'Last push $when, and $waiting.',
      );
  }
}

/// "nothing is waiting", "1 bill is waiting", "7 bills are waiting".
///
/// Written out rather than interpolated bare because "0 bills waiting" and
/// "1 bills waiting" on a card the owner reads every day are the kind of
/// small wrongness that makes the rest of the screen look careless.
String _waiting(int n) => switch (n) {
  <= 0 => 'nothing is waiting',
  1 => '1 bill is waiting',
  _ => '$n bills are waiting',
};
