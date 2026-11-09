/// What the Settings card says, and when it raises its voice.
///
/// All pure. The point of pushing this out of the widget is that the awkward
/// combinations are the ones that matter, and there are more of them than
/// anybody wants to pump a screen for.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:restaurant_pos/sync/sync_account.dart';
import 'package:restaurant_pos/sync/sync_health.dart';

void main() {
  final now = DateTime(2026, 11, 10, 20, 30);

  SyncHealth check({
    SyncAccountState state = SyncAccountState.ready,
    int queued = 0,
    DateTime? lastSuccessAt,
    String? lastError,
  }) => syncHealth(
    state: state,
    queued: queued,
    lastSuccessAt: lastSuccessAt,
    lastError: lastError,
    now: now,
  );

  group('the states where nothing can go up at all', () {
    test('Firebase missing is bad news, and says billing is fine', () {
      final health = check(state: SyncAccountState.unavailable, queued: 3);

      expect(health.tone, SyncTone.bad);
      expect(health.headline, 'Not available');
      expect(health.detail, contains('Billing is unaffected'));
      expect(health.detail, contains('3 bills are waiting'));
      expect(health.needsAttention, isTrue);
    });

    test('signed out is bad news even with an empty queue', () {
      // An empty queue here means the bills were never queued, not that they
      // arrived somewhere. Nothing about this is good.
      final health = check(state: SyncAccountState.signedOut);

      expect(health.tone, SyncTone.bad);
      expect(health.headline, 'Not backing up');
      expect(health.detail, contains('nothing is waiting'));
    });

    test('signed in but not linked is a warning, not a failure', () {
      // Recoverable in one tap once somebody sets the claim, so it must not
      // read the same as a device that is not signed in at all.
      final health = check(state: SyncAccountState.notLinked, queued: 1);

      expect(health.tone, SyncTone.warn);
      expect(health.headline, 'Signed in, but not linked');
      expect(health.detail, contains('outlet is set'));
      expect(health.detail, contains('1 bill is waiting'));
    });
  });

  group('signed in and linked', () {
    test('an empty queue is the good state, and says so plainly', () {
      final health = check(
        queued: 0,
        lastSuccessAt: now.subtract(const Duration(minutes: 20)),
      );

      expect(health.tone, SyncTone.good);
      expect(health.headline, 'Backing up to the cloud');
      expect(health.detail, contains('Everything on this phone has gone up'));
      expect(health.detail, contains('Today at'));
      expect(health.needsAttention, isFalse);
    });

    test('a brand new device with nothing to send is not a warning', () {
      // No bills yet and no pushes yet. Nothing is wrong, and telling the
      // owner something is would teach them to ignore the card.
      final health = check(queued: 0);

      expect(health.tone, SyncTone.good);
      expect(health.detail, 'Nothing is waiting to go up.');
    });

    test('bills waiting and nothing ever sent is a warning with a next step', () {
      final health = check(queued: 12);

      expect(health.tone, SyncTone.warn);
      expect(health.headline, 'Nothing has gone up yet');
      expect(health.detail, contains('12 bills are waiting'));
      expect(health.detail, contains('Sync now'));
    });

    test('a queue that has been pushed recently is fine', () {
      // Nothing is automatic yet, so bills accumulating between pushes is
      // the designed behaviour, not a fault.
      final health = check(
        queued: 4,
        lastSuccessAt: now.subtract(const Duration(hours: 2)),
      );

      expect(health.tone, SyncTone.good);
      expect(health.headline, 'Backing up to the cloud');
      expect(health.detail, contains('4 bills are waiting'));
    });

    test('a queue nobody has pushed for a day is falling behind', () {
      final health = check(
        queued: 40,
        lastSuccessAt: now.subtract(const Duration(hours: 30)),
      );

      expect(health.tone, SyncTone.warn);
      expect(health.headline, 'Falling behind');
      expect(health.detail, contains('40 bills are waiting'));
      expect(health.detail, contains('Yesterday at'));
    });

    test('exactly at the threshold is not yet stale', () {
      final health = check(
        queued: 2,
        lastSuccessAt: now.subtract(kSyncStaleAfter),
      );

      expect(health.tone, SyncTone.good);
    });

    test('one second past it is', () {
      final health = check(
        queued: 2,
        lastSuccessAt: now.subtract(
          kSyncStaleAfter + const Duration(seconds: 1),
        ),
      );

      expect(health.tone, SyncTone.warn);
    });

    test('a recorded failure is a warning even if the push was recent', () {
      // The case this exists for: the owner tapped Sync now an hour ago, it
      // sent some and then the server refused one. "Backing up" would be
      // true and useless.
      final health = check(
        queued: 1,
        lastSuccessAt: now.subtract(const Duration(hours: 1)),
        lastError: 'The server refused 1 bill, which is still on this phone.',
      );

      expect(health.tone, SyncTone.warn);
      expect(health.headline, 'Falling behind');
      expect(health.detail, contains('The server refused 1 bill'));
    });

    test('an old push with an empty queue is still good', () {
      // The judgement that stops this card crying wolf. A restaurant shut
      // for a week has nothing waiting, so there is nothing to be late with.
      final health = check(
        queued: 0,
        lastSuccessAt: now.subtract(const Duration(days: 9)),
      );

      expect(health.tone, SyncTone.good);
      expect(health.needsAttention, isFalse);
    });

    test('a failure recorded against an empty queue is not shouted about', () {
      // Everything got through in the end. The old error is history.
      final health = check(
        queued: 0,
        lastSuccessAt: now.subtract(const Duration(minutes: 5)),
        lastError: 'Could not reach the server. Nothing was lost.',
      );

      expect(health.tone, SyncTone.good);
    });
  });

  group('counting bills in words', () {
    test('one is singular', () {
      expect(check(queued: 1).detail, contains('1 bill is waiting'));
    });

    test('more than one is plural', () {
      expect(check(queued: 2).detail, contains('2 bills are waiting'));
    });

    test('none is never "0 bills"', () {
      final detail = check(state: SyncAccountState.signedOut).detail;
      expect(detail, contains('nothing is waiting'));
      expect(detail, isNot(contains('0 bill')));
    });
  });
}
