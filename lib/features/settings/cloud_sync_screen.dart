/// Cloud sync: sign the device in, and push the queued bills.
///
/// Owner only, like the rest of Settings.
///
/// This screen is the whole of milestone 3b's user-visible surface, and it is
/// deliberately small. It does not promise continuous backup, because nothing
/// here runs on a timer yet: the owner taps Sync now and sees what happened.
/// Promising more than the code does is how a restaurant discovers at the
/// wrong moment that its bills were only ever on one phone.
///
/// Three things it tries hard to keep distinct, because they look the same
/// from the counter and need completely different responses:
///
///   * **Not signed in.** Nothing has ever gone up. Sign in.
///   * **Signed in but not linked.** The account exists and the password is
///     right, but it carries no outlet claim, so the server refuses every
///     bill. Fixed on the server, then Refresh.
///   * **Signed in, linked, no internet.** Everything is correct and the
///     queue is simply waiting. Nothing to do.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/domain.dart';
import '../../core/when.dart';
import '../../providers.dart';
import '../../sync/sync_account.dart';
import '../../sync/sync_providers.dart';
import '../../theme/app_theme.dart';

class CloudSyncScreen extends ConsumerStatefulWidget {
  const CloudSyncScreen({super.key});

  @override
  ConsumerState<CloudSyncScreen> createState() => _CloudSyncScreenState();
}

class _CloudSyncScreenState extends ConsumerState<CloudSyncScreen> {
  final _email = TextEditingController();
  final _password = TextEditingController();

  bool _signingIn = false;
  bool _syncing = false;

  /// What the last sign-in or refresh said, if it had anything to say. Kept
  /// separately from the account's own `problem` so a failed attempt does
  /// not look like a standing condition of the account.
  String? _notice;

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    final source = ref.read(syncAccountSourceProvider);
    if (source == null) return;

    setState(() {
      _signingIn = true;
      _notice = null;
    });

    final account = await source.signIn(
      email: _email.text,
      password: _password.text,
    );

    if (!mounted) return;
    setState(() {
      _signingIn = false;
      _notice = account.problem;
      // Never leave a password sitting in a text field on a till that lives
      // on a counter.
      if (account.canSync) _password.clear();
    });
  }

  Future<void> _refresh() async {
    final source = ref.read(syncAccountSourceProvider);
    if (source == null) return;

    setState(() => _notice = null);
    final account = await source.refresh();
    if (!mounted) return;
    setState(() => _notice = account.problem);
  }

  Future<void> _signOut() async {
    final source = ref.read(syncAccountSourceProvider);
    if (source == null) return;
    await source.signOut();
    if (!mounted) return;
    setState(() => _notice = null);
  }

  Future<void> _syncNow() async {
    setState(() => _syncing = true);
    await ref.read(syncRunnerProvider.notifier).syncNow();
    if (!mounted) return;
    setState(() => _syncing = false);
  }

  @override
  Widget build(BuildContext context) {
    final session = ref.watch(sessionProvider);
    if (session == null || !session.can(Permission.changeSettings)) {
      return const _OwnerOnly();
    }

    final account = ref.watch(syncAccountProvider);

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.primary,
        foregroundColor: Colors.white,
        title: const Text('Cloud sync'),
      ),
      body: account.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        // An account that cannot be read is not a reason to show nothing:
        // the owner still needs to know the bills are safe on the device.
        error: (e, _) => _ErrorBody(message: '$e'),
        data: (account) => Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: ListView(
              padding: const EdgeInsets.all(AppSpace.lg),
              children: [
                _StatusCard(account: account, notice: _notice),
                if (account.state == SyncAccountState.signedOut)
                  _SignInCard(
                    email: _email,
                    password: _password,
                    busy: _signingIn,
                    onSubmit: _signIn,
                  ),
                if (account.state == SyncAccountState.notLinked)
                  _NotLinkedCard(onRefresh: _refresh, onSignOut: _signOut),
                if (account.canSync) ...[
                  _QueueCard(
                    busy: _syncing,
                    onSyncNow: _syncNow,
                    onSignOut: _signOut,
                  ),
                  const _CatchUpCard(),
                ],
                const _Explainer(),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Where sync stands, in one sentence the owner can act on.
class _StatusCard extends ConsumerWidget {
  const _StatusCard({required this.account, required this.notice});

  final SyncAccount account;
  final String? notice;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (label, colour) = switch (account.state) {
      SyncAccountState.ready => ('Backing up to the cloud', AppColors.primary),
      SyncAccountState.notLinked => (
        'Signed in, but not linked',
        AppColors.warnText,
      ),
      SyncAccountState.signedOut => ('Not backing up', AppColors.dangerText),
      SyncAccountState.unavailable => ('Not available', AppColors.dangerText),
    };

    return _Card(
      children: [
        const _CardTitle('Status'),
        const SizedBox(height: AppSpace.sm),
        Text(
          label,
          key: const Key('sync-status'),
          style: TextStyle(
            fontSize: 17,
            fontWeight: FontWeight.w700,
            color: colour,
          ),
        ),
        if (account.email != null) ...[
          const SizedBox(height: AppSpace.xs),
          Text(
            account.email!,
            style: const TextStyle(fontSize: 15, color: AppColors.muted),
          ),
        ],
        if (account.outletId != null) ...[
          const SizedBox(height: AppSpace.xs),
          Text(
            'Outlet ${account.outletId}',
            style: const TextStyle(fontSize: 15, color: AppColors.muted),
          ),
        ],
        if (notice != null) ...[
          const SizedBox(height: AppSpace.md),
          _Notice(notice!),
        ] else if (account.problem != null) ...[
          const SizedBox(height: AppSpace.md),
          _Notice(account.problem!),
        ],
      ],
    );
  }
}

class _SignInCard extends StatelessWidget {
  const _SignInCard({
    required this.email,
    required this.password,
    required this.busy,
    required this.onSubmit,
  });

  final TextEditingController email;
  final TextEditingController password;
  final bool busy;
  final Future<void> Function() onSubmit;

  @override
  Widget build(BuildContext context) => _Card(
    children: [
      const _CardTitle('Sign in'),
      const SizedBox(height: AppSpace.sm),
      const Text(
        'The account for this restaurant, not a personal Google login.',
        style: TextStyle(fontSize: 15, color: AppColors.muted),
      ),
      const SizedBox(height: AppSpace.md),
      TextField(
        key: const Key('sync-email'),
        controller: email,
        enabled: !busy,
        keyboardType: TextInputType.emailAddress,
        autocorrect: false,
        decoration: const InputDecoration(
          labelText: 'Email',
          border: OutlineInputBorder(),
        ),
      ),
      const SizedBox(height: AppSpace.md),
      TextField(
        key: const Key('sync-password'),
        controller: password,
        enabled: !busy,
        obscureText: true,
        decoration: const InputDecoration(
          labelText: 'Password',
          border: OutlineInputBorder(),
        ),
        onSubmitted: busy ? null : (_) => onSubmit(),
      ),
      const SizedBox(height: AppSpace.lg),
      FilledButton(
        key: const Key('sync-sign-in'),
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, AppTouch.comfortable),
        ),
        onPressed: busy ? null : onSubmit,
        child: Text(busy ? 'Signing in...' : 'Sign in'),
      ),
    ],
  );
}

class _NotLinkedCard extends StatelessWidget {
  const _NotLinkedCard({required this.onRefresh, required this.onSignOut});

  final Future<void> Function() onRefresh;
  final Future<void> Function() onSignOut;

  @override
  Widget build(BuildContext context) => _Card(
    children: [
      const _CardTitle('Finish linking'),
      const SizedBox(height: AppSpace.sm),
      const Text(
        'Once the outlet has been set on this account, tap Refresh. '
        'Nothing is lost in the meantime: the bills stay queued on this '
        'device.',
        style: TextStyle(fontSize: 15, color: AppColors.muted),
      ),
      const SizedBox(height: AppSpace.md),
      OutlinedButton(
        key: const Key('sync-refresh'),
        style: _buttonStyle,
        onPressed: onRefresh,
        child: const Text('Refresh'),
      ),
      const SizedBox(height: AppSpace.sm),
      OutlinedButton(
        key: const Key('sync-sign-out-unlinked'),
        style: _buttonStyle,
        onPressed: onSignOut,
        child: const Text('Sign out'),
      ),
    ],
  );
}

/// The queue, and the button that empties it.
class _QueueCard extends ConsumerWidget {
  const _QueueCard({
    required this.busy,
    required this.onSyncNow,
    required this.onSignOut,
  });

  final bool busy;
  final Future<void> Function() onSyncNow;
  final Future<void> Function() onSignOut;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final depth = ref.watch(syncQueueDepthProvider);
    final lastRun = ref.watch(syncRunnerProvider);
    final status = ref.watch(syncStatusProvider).value;

    return _Card(
      children: [
        const _CardTitle('Bills waiting'),
        const SizedBox(height: AppSpace.sm),
        Text(
          switch (depth) {
            AsyncData(:final value) when value == 0 =>
              'Everything on this device has gone up.',
            AsyncData(:final value) =>
              '$value ${value == 1 ? 'bill' : 'bills'} still on this device '
                  'only.',
            AsyncError() => 'Could not read the queue.',
            _ => 'Counting...',
          },
          key: const Key('sync-queue-depth'),
          style: const TextStyle(fontSize: 17, color: AppColors.ink),
        ),
        const SizedBox(height: AppSpace.xs),
        // Read from the `setting` table rather than from the run above, so
        // it is still here tomorrow. The run above is what just happened;
        // this is whether backup is working.
        Text(
          'Last push: '
          '${describeWhen(status?.lastSuccessAt, now: DateTime.now())}',
          key: const Key('sync-last-push'),
          style: const TextStyle(fontSize: 15, color: AppColors.muted),
        ),
        const SizedBox(height: AppSpace.lg),
        FilledButton(
          key: const Key('sync-now'),
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, AppTouch.comfortable),
          ),
          onPressed: busy ? null : onSyncNow,
          child: Text(busy ? 'Sending...' : 'Sync now'),
        ),
        if (lastRun != null) ...[
          const SizedBox(height: AppSpace.md),
          Text(
            lastRun.summary,
            key: const Key('sync-last-run'),
            style: const TextStyle(fontSize: 15, color: AppColors.muted),
          ),
          if (lastRun.detail != null) ...[
            const SizedBox(height: AppSpace.xs),
            Text(
              lastRun.detail!,
              style: const TextStyle(fontSize: 13, color: AppColors.muted),
            ),
          ],
        ],
        const SizedBox(height: AppSpace.lg),
        OutlinedButton(
          key: const Key('sync-sign-out'),
          style: _buttonStyle,
          onPressed: onSignOut,
          child: const Text('Sign out'),
        ),
      ],
    );
  }
}

/// Emptying a queue that is too big for one tap.
///
/// Separate from Sync now on purpose. Sync now sends one batch and comes
/// straight back, which is what an owner wants at the end of a service.
/// Catching up a phone that has been billing since March is a different
/// activity: it takes minutes, it has to be interruptible, and it has to stop
/// before it spends the whole day's free quota on history and leaves this
/// evening's bills unable to go up.
class _CatchUpCard extends ConsumerWidget {
  const _CatchUpCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final progress = ref.watch(backfillProgressProvider);
    final missing = ref.watch(missingBillCountProvider).value ?? 0;
    final runner = ref.read(backfillProgressProvider.notifier);

    return _Card(
      children: [
        const _CardTitle('Catch up'),
        const SizedBox(height: AppSpace.sm),
        const Text(
          'Keeps sending until everything has gone up, the connection drops, '
          'or the day\'s free allowance runs out. Safe to stop at any point.',
          style: TextStyle(fontSize: 15, color: AppColors.muted),
        ),

        if (missing > 0) ...[
          const SizedBox(height: AppSpace.md),
          _Notice(
            missing == 1
                ? '1 bill on this phone was never queued to go up at all, '
                      'which usually means a restore from an older backup. '
                      'Catch up will queue it first.'
                : '$missing bills on this phone were never queued to go up '
                      'at all, which usually means a restore from an older '
                      'backup. Catch up will queue them first.',
          ),
        ],

        if (progress.running) ...[
          const SizedBox(height: AppSpace.md),
          LinearProgressIndicator(
            key: const Key('sync-backfill-progress'),
            value: progress.fraction,
          ),
          const SizedBox(height: AppSpace.sm),
          Text(
            progress.summary,
            key: const Key('sync-backfill-summary'),
            style: const TextStyle(fontSize: 15, color: AppColors.muted),
          ),
          const SizedBox(height: AppSpace.md),
          OutlinedButton(
            key: const Key('sync-backfill-stop'),
            style: _buttonStyle,
            onPressed: runner.stop,
            child: const Text('Stop'),
          ),
        ] else ...[
          const SizedBox(height: AppSpace.md),
          OutlinedButton(
            key: const Key('sync-backfill'),
            style: _buttonStyle,
            onPressed: () => runner.start(),
            child: const Text('Catch up'),
          ),
          if (progress.stop != null) ...[
            const SizedBox(height: AppSpace.sm),
            Text(
              progress.summary,
              key: const Key('sync-backfill-summary'),
              style: const TextStyle(fontSize: 15, color: AppColors.muted),
            ),
          ],
        ],
      ],
    );
  }
}

class _Explainer extends StatelessWidget {
  const _Explainer();

  @override
  Widget build(BuildContext context) => const _Card(
    children: [
      _CardTitle('What this does'),
      SizedBox(height: AppSpace.sm),
      Text(
        'Every bill is saved on this device first and is safe there '
        'whether or not sync works. This sends a copy to the cloud so '
        'the records survive a lost or broken phone.\n\n'
        'Nothing is sent automatically yet. Tap Sync now at the end of '
        'the day, or whenever there is internet.',
        style: TextStyle(fontSize: 15, color: AppColors.muted),
      ),
    ],
  );
}

class _Notice extends StatelessWidget {
  const _Notice(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(AppSpace.md),
    decoration: BoxDecoration(
      color: AppColors.warnBg,
      borderRadius: BorderRadius.circular(AppRadius.medium),
    ),
    child: Text(
      text,
      key: const Key('sync-notice'),
      style: const TextStyle(fontSize: 15, color: AppColors.warnText),
    ),
  );
}

class _ErrorBody extends StatelessWidget {
  const _ErrorBody({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(AppSpace.xxl),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Text(
            'Could not read the sync account. The bills on this device '
            'are unaffected.',
            style: TextStyle(fontSize: 17, color: AppColors.ink),
          ),
          const SizedBox(height: AppSpace.md),
          Text(
            message,
            style: const TextStyle(fontSize: 13, color: AppColors.muted),
          ),
        ],
      ),
    ),
  );
}

class _OwnerOnly extends StatelessWidget {
  const _OwnerOnly();

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      backgroundColor: AppColors.primary,
      foregroundColor: Colors.white,
      title: const Text('Cloud sync'),
    ),
    body: const Center(
      child: Padding(
        padding: EdgeInsets.all(AppSpace.xxl),
        child: Text(
          'Only the owner can set up cloud sync.',
          style: TextStyle(fontSize: 17, color: AppColors.muted),
        ),
      ),
    ),
  );
}

class _Card extends StatelessWidget {
  const _Card({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.only(bottom: AppSpace.lg),
    child: Material(
      color: AppColors.surface,
      borderRadius: BorderRadius.circular(AppRadius.large),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      ),
    ),
  );
}

class _CardTitle extends StatelessWidget {
  const _CardTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: const TextStyle(
      fontSize: 20,
      fontWeight: FontWeight.w700,
      color: AppColors.ink,
    ),
  );
}

final ButtonStyle _buttonStyle = OutlinedButton.styleFrom(
  minimumSize: const Size(double.infinity, AppTouch.min),
);
