/// The sync account's decisions: what a claim means, and what a Firebase
/// Auth error code should say to a restaurant owner.
///
/// All pure. `firebase_auth` is a platform plugin with no method channel
/// under `flutter test`, so `FirebaseSyncAccountSource` itself is not
/// covered here and is marked "not run" in SYNC.md. Everything that makes a
/// judgement was pushed out of it and into this file for that reason.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:restaurant_pos/sync/sync_account.dart';

void main() {
  group('reading the outlet out of the claims', () {
    test('takes a plain string claim', () {
      expect(outletIdFromClaims({'outletId': 'outlet-1'}), 'outlet-1');
    });

    test('trims it, because a claim is typed by a human into a script', () {
      expect(outletIdFromClaims({'outletId': '  outlet-1 '}), 'outlet-1');
    });

    test('a missing claim is not an outlet', () {
      // The ordinary case for a freshly created account: it exists, the
      // password works, and it may write nothing.
      expect(outletIdFromClaims({'sub': 'abc', 'email': 'a@b.c'}), isNull);
      expect(outletIdFromClaims(const {}), isNull);
      expect(outletIdFromClaims(null), isNull);
    });

    test('a claim of the wrong type is not an outlet', () {
      // Custom claims are whatever the trusted environment put there, so
      // this is a real possibility rather than a defensive flourish.
      expect(outletIdFromClaims({'outletId': 1}), isNull);
      expect(outletIdFromClaims({'outletId': true}), isNull);
      expect(
        outletIdFromClaims({
          'outletId': ['outlet-1'],
        }),
        isNull,
      );
      expect(outletIdFromClaims({'outletId': null}), isNull);
    });

    test('an empty or blank claim is not an outlet', () {
      // Writing to `outlets//bills/...` would be a different path entirely,
      // so this must never become an empty string.
      expect(outletIdFromClaims({'outletId': ''}), isNull);
      expect(outletIdFromClaims({'outletId': '   '}), isNull);
    });
  });

  group('the account state', () {
    test('a linked account is ready and can sync', () {
      final account = SyncAccount.forUser(
        email: 'till@example.com',
        claims: const {'outletId': 'outlet-1'},
      );

      expect(account.state, SyncAccountState.ready);
      expect(account.canSync, isTrue);
      expect(account.outletId, 'outlet-1');
      expect(account.problem, isNull);
    });

    test('an account with no claim cannot sync, and says why', () {
      // The failure this models is the confusing one: the password is right,
      // the screen says signed in, and every write is refused. The message
      // has to name the real cause or the owner retypes the password.
      final account = SyncAccount.forUser(
        email: 'till@example.com',
        claims: const {},
      );

      expect(account.state, SyncAccountState.notLinked);
      expect(account.canSync, isFalse);
      expect(account.outletId, isNull);
      expect(account.problem, contains('not linked'));
      expect(
        account.email,
        'till@example.com',
        reason: 'the owner still needs to see which login this is',
      );
    });

    test('a signed out account cannot sync', () {
      const account = SyncAccount.signedOut();
      expect(account.canSync, isFalse);
      expect(account.outletId, isNull);
      expect(account.email, isNull);
    });

    test('Firebase being absent is a state, not an error', () {
      // main.dart swallows a Firebase that will not start, on purpose, so
      // this is a device that bills perfectly well and syncs nothing.
      const account = SyncAccount.unavailable('did not start');
      expect(account.state, SyncAccountState.unavailable);
      expect(account.canSync, isFalse);
      expect(account.problem, 'did not start');
    });

    test('a linked account can still carry something worth saying', () {
      // A refresh that could not reach the server falls back to the cached
      // token. That is worth mentioning and is not a reason to stop syncing.
      final account = SyncAccount.forUser(
        email: 'till@example.com',
        claims: const {'outletId': 'outlet-1'},
        problem: 'could not reach the server',
      );

      expect(account.canSync, isTrue);
      expect(account.problem, 'could not reach the server');
    });

    test('an explicit problem replaces the standing explanation', () {
      final account = SyncAccount.forUser(
        email: 'till@example.com',
        claims: const {},
        problem: 'could not reach the server',
      );

      expect(account.state, SyncAccountState.notLinked);
      expect(
        account.problem,
        'could not reach the server',
        reason: 'a network failure must not be reported as a missing claim',
      );
    });
  });

  group('what a sign-in failure says', () {
    test('a wrong password does not leak which half was wrong', () {
      // Firebase deliberately collapses these three, and so does this.
      for (final code in <String>[
        'invalid-credential',
        'wrong-password',
        'user-not-found',
      ]) {
        expect(signInProblem(code), 'Wrong email or password.', reason: code);
      }
    });

    test('no internet is not a wrong password', () {
      // The difference that matters at the counter: one is the owner's
      // mistake, the other is the wifi, and the bills are safe either way.
      final message = signInProblem('network-request-failed');
      expect(message, contains('No internet'));
      expect(message, contains('saved on this device'));
    });

    test('an unknown code still names itself', () {
      // A problem nobody can name is worse than one with an ugly name.
      expect(
        signInProblem('something-firebase-added-last-tuesday'),
        contains('something-firebase-added-last-tuesday'),
      );
    });

    test('every message is a sentence, not a code', () {
      for (final code in <String>[
        'invalid-email',
        'invalid-credential',
        'user-disabled',
        'network-request-failed',
        'too-many-requests',
        'operation-not-allowed',
      ]) {
        final message = signInProblem(code);
        expect(message, endsWith('.'), reason: code);
        expect(
          message,
          isNot(contains(code)),
          reason: '$code should be translated, not echoed',
        );
      }
    });
  });

  group('the fake source, which the widget tests lean on', () {
    test('signs in to a ready account by default', () async {
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);

      final account = await source.signIn(
        email: 'till@example.com',
        password: 'hunter2',
      );

      expect(account.canSync, isTrue);
      expect(source.attempted, ['till@example.com']);
    });

    test('models an account with no claim', () async {
      final source = FakeSyncAccountSource()..claims = const {};
      addTearDown(source.dispose);

      final account = await source.signIn(email: 'a@b.c', password: 'x');

      expect(account.state, SyncAccountState.notLinked);
    });

    test('a refresh picks up a claim that was set in the meantime', () async {
      // The real sequence this stands in for: sign in, discover the account
      // is not linked, have the claim set on the server, tap Refresh.
      final source = FakeSyncAccountSource()..claims = const {};
      addTearDown(source.dispose);

      await source.signIn(email: 'a@b.c', password: 'x');
      source.claims = const {'outletId': 'outlet-1'};
      final account = await source.refresh();

      expect(account.canSync, isTrue);
      expect(account.outletId, 'outlet-1');
    });

    test('a refresh while signed out changes nothing', () async {
      final source = FakeSyncAccountSource();
      addTearDown(source.dispose);

      final account = await source.refresh();

      expect(account.state, SyncAccountState.signedOut);
    });

    test(
      'a failure is reported as a sentence and leaves it signed out',
      () async {
        final source = FakeSyncAccountSource()..failWith = 'wrong-password';
        addTearDown(source.dispose);

        final account = await source.signIn(email: 'a@b.c', password: 'nope');

        expect(account.state, SyncAccountState.signedOut);
        expect(account.problem, 'Wrong email or password.');
      },
    );
  });
}
