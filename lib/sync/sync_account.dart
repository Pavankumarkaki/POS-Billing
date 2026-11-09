/// Who this device is signed in to Firebase as, and whether that account is
/// allowed to write this outlet's bills.
///
/// Split from the Firebase implementation for the same reason
/// `sync_target.dart` is split from `firestore_target.dart`: `firebase_auth`
/// is a platform plugin with no method channel under `flutter test`, so
/// everything that makes a decision lives here, pure and tested, and the
/// plugin calls live in `firebase_sync_account.dart` doing as little as
/// possible.
///
/// The one idea worth holding on to: **this device does not decide which
/// outlet it writes to.** The outlet id comes out of the signed-in account's
/// custom claim, which only a trusted environment can set, and the security
/// rules check the same claim on the way in. So a device cannot be
/// misconfigured into writing somewhere else; the worst it can do is fail to
/// write at all.
library;

import 'dart:async';

/// The custom claim the rules key on. Set by `firestore/set-claim.mjs`.
const String kOutletClaim = 'outletId';

/// Reads the outlet this account may write to out of its ID token claims.
///
/// Returns null when the claim is absent or unusable, which is not an error
/// here: it is a provisioning step that has not happened yet, and the caller
/// turns it into something the owner can read.
String? outletIdFromClaims(Map<String, Object?>? claims) {
  final value = claims?[kOutletClaim];
  if (value is! String) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

/// Where sync stands, as far as the account is concerned.
enum SyncAccountState {
  /// Firebase did not start, so there is nothing to sign in to. The app is
  /// fine; see `_startFirebase` in `main.dart`.
  unavailable,

  /// Nobody has signed this device in. Bills queue and stay queued.
  signedOut,

  /// Signed in, but the account carries no outlet claim, so every write
  /// would be refused by the rules. Recoverable without reinstalling: the
  /// claim is set server-side and picked up by refreshing the token.
  notLinked,

  /// Signed in and linked. Bills can go up.
  ready,
}

/// What the Cloud sync card shows.
class SyncAccount {
  const SyncAccount._({
    required this.state,
    this.email,
    this.outletId,
    this.problem,
  });

  const SyncAccount.unavailable([String? problem])
    : this._(state: SyncAccountState.unavailable, problem: problem);

  const SyncAccount.signedOut({String? problem})
    : this._(state: SyncAccountState.signedOut, problem: problem);

  /// Signed in. Which state this lands in is decided by the claim, not by
  /// the caller, so there is one place that judgement is made.
  /// [problem] is for something worth saying that does not change the state,
  /// such as a token refresh that could not reach the server and fell back
  /// to the cached one. A linked account with a problem can still sync.
  factory SyncAccount.forUser({
    required String? email,
    required Map<String, Object?>? claims,
    String? problem,
  }) {
    final outletId = outletIdFromClaims(claims);
    if (outletId == null) {
      return SyncAccount._(
        state: SyncAccountState.notLinked,
        email: email,
        problem:
            problem ??
            'This account is not linked to an outlet yet, so the server '
                'will refuse its bills. Ask for the outlet claim to be set, '
                'then tap Refresh.',
      );
    }
    return SyncAccount._(
      state: SyncAccountState.ready,
      email: email,
      outletId: outletId,
      problem: problem,
    );
  }

  final SyncAccountState state;

  /// The signed-in account, to show the owner which login is in use. Null
  /// when signed out.
  final String? email;

  /// The outlet this device may write to. Non-null only when [canSync].
  final String? outletId;

  /// Something the owner can act on. Null when there is nothing wrong.
  final String? problem;

  /// Whether a bill can be pushed right now.
  ///
  /// The only thing callers should branch on. Note that this says nothing
  /// about the network: a device that can sync still queues when offline.
  bool get canSync => state == SyncAccountState.ready && outletId != null;
}

/// A human sentence for a Firebase Auth error code.
///
/// Firebase's own messages are written for developers ("The supplied auth
/// credential is incorrect, malformed or has expired"), and this screen is
/// read by a restaurant owner. Unknown codes fall through to the code
/// itself rather than to a blank, because a problem nobody can name is
/// worse than a problem with an ugly name.
String signInProblem(String code) => switch (code) {
  'invalid-email' => 'That does not look like an email address.',
  'invalid-credential' ||
  'wrong-password' ||
  'user-not-found' => 'Wrong email or password.',
  'user-disabled' => 'That account has been turned off.',
  'network-request-failed' =>
    'No internet. Bills are still being saved on this device.',
  'too-many-requests' => 'Too many attempts. Wait a few minutes and try again.',
  'operation-not-allowed' =>
    'Email sign-in is not enabled on the Firebase project.',
  _ => 'Sign-in failed ($code).',
};

/// Signing in, signing out, and who is signed in.
///
/// An interface for the same reason `SyncTarget` is one: the Cloud sync
/// screen depends on this and never on `firebase_auth`, so it can be widget
/// tested with no plugin, no project and no account.
abstract class SyncAccountSource {
  /// The current account, and every change to it.
  Stream<SyncAccount> watch();

  /// Signs in, and reports what came of it.
  Future<SyncAccount> signIn({required String email, required String password});

  Future<void> signOut();

  /// Re-reads the claims from the server.
  ///
  /// Needed because the outlet claim is normally set after the account was
  /// created: until the token is refreshed the device holds one that does
  /// not carry it, and would be refused while looking signed in.
  Future<SyncAccount> refresh();
}

/// A source that behaves however a test needs it to.
class FakeSyncAccountSource implements SyncAccountSource {
  FakeSyncAccountSource({SyncAccount? initial})
    : _account = initial ?? const SyncAccount.signedOut();

  final _changes = StreamController<SyncAccount>.broadcast();
  SyncAccount _account;

  /// Claims the next successful sign-in will come back with. Set this to
  /// `{}` to model an account that exists but has not been given a claim.
  Map<String, Object?>? claims = const {kOutletClaim: 'outlet-1'};

  /// A Firebase error code the next sign-in should fail with.
  String? failWith;

  /// Every email this source was asked to sign in, in order.
  final List<String> attempted = <String>[];

  int signOuts = 0;
  int refreshes = 0;

  SyncAccount get current => _account;

  void emit(SyncAccount account) {
    _account = account;
    _changes.add(account);
  }

  @override
  Stream<SyncAccount> watch() async* {
    yield _account;
    yield* _changes.stream;
  }

  @override
  Future<SyncAccount> signIn({
    required String email,
    required String password,
  }) async {
    attempted.add(email);
    final code = failWith;
    if (code != null) {
      final failed = SyncAccount.signedOut(problem: signInProblem(code));
      emit(failed);
      return failed;
    }
    final account = SyncAccount.forUser(email: email, claims: claims);
    emit(account);
    return account;
  }

  @override
  Future<void> signOut() async {
    signOuts++;
    emit(const SyncAccount.signedOut());
  }

  @override
  Future<SyncAccount> refresh() async {
    refreshes++;
    if (_account.state == SyncAccountState.signedOut ||
        _account.state == SyncAccountState.unavailable) {
      return _account;
    }
    final account = SyncAccount.forUser(email: _account.email, claims: claims);
    emit(account);
    return account;
  }

  void dispose() => _changes.close();
}
