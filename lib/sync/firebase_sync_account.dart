/// The real [SyncAccountSource]: Firebase Authentication.
///
/// Thin on purpose, like `firestore_target.dart`. `firebase_auth` has no
/// platform side under `flutter test`, so every judgement here is made by a
/// pure function in `sync_account.dart` and this file only fetches.
///
/// One Firebase detail shapes the whole file. The outlet claim is set on the
/// account from a trusted environment, usually *after* the account was
/// created, and a device holds its ID token for an hour. So a device can be
/// correctly signed in, with the claim correctly set on the server, and
/// still be refused, because the token in its hand predates the claim.
/// [refresh] exists for precisely that, and the Cloud sync screen offers it
/// as a button rather than hiding it.
library;

import 'package:firebase_auth/firebase_auth.dart';

import 'sync_account.dart';

class FirebaseSyncAccountSource implements SyncAccountSource {
  FirebaseSyncAccountSource(this._auth);

  final FirebaseAuth _auth;

  @override
  Stream<SyncAccount> watch() =>
      // The cached token, not a forced refresh: this stream fires at every
      // app start and must work with no internet. A device offline with a
      // valid cached token is ready to sync, and the queue drains when the
      // network returns.
      _auth.authStateChanges().asyncMap((user) => _accountFor(user));

  @override
  Future<SyncAccount> signIn({
    required String email,
    required String password,
  }) async {
    try {
      final credential = await _auth.signInWithEmailAndPassword(
        email: email.trim(),
        password: password,
      );
      // A fresh sign-in mints a new token, so its claims are current and
      // there is no need to force a refresh here.
      return await _accountFor(credential.user);
    } on FirebaseAuthException catch (e) {
      return SyncAccount.signedOut(problem: signInProblem(e.code));
    } on Object catch (e) {
      // Never let the sign-in button throw into the widget tree.
      return SyncAccount.signedOut(problem: 'Sign-in failed: $e');
    }
  }

  @override
  Future<void> signOut() => _auth.signOut();

  @override
  Future<SyncAccount> refresh() async {
    final user = _auth.currentUser;
    if (user == null) return const SyncAccount.signedOut();

    try {
      return await _accountFor(user, force: true);
    } on Object catch (e) {
      // Refusing to answer is worse than answering from the cache. Fall
      // back to the cached token and say that is what happened, so the
      // owner does not read a network failure as a missing claim.
      return _accountFor(
        user,
        problem:
            'Could not reach the server to check this account, so this '
            'is what the device already knew: $e',
      );
    }
  }

  /// Reads the claims off [user] and lets `sync_account.dart` judge them.
  ///
  /// Throws only when [force] is true and the network is needed, which is
  /// why [refresh] is the one caller that guards it.
  Future<SyncAccount> _accountFor(
    User? user, {
    bool force = false,
    String? problem,
  }) async {
    if (user == null) return SyncAccount.signedOut(problem: problem);

    final token = await user.getIdTokenResult(force);
    return SyncAccount.forUser(
      email: user.email,
      // `claims` is Map<String, dynamic>, and strict-casts refuses the
      // implicit narrowing of its values.
      claims: token.claims?.cast<String, Object?>(),
      problem: problem,
    );
  }
}
