/// Where a queued change goes, as an interface.
///
/// The same shape as `printing/printer.dart`, and for the same reason: every
/// caller depends on this type and never on Firestore, so the queue, the
/// retries and the backoff are all testable with no network, no Firebase
/// project and no account. `FakeSyncTarget` below is what the whole test
/// suite runs against.
///
/// The hard rule from SYNC.md lives in the caller, not here: the bill is
/// committed to SQLite BEFORE anything is queued, and nothing on this path
/// can lose one. By the time a target sees an entry, the bill is already safe
/// on the device and the only question is whether a copy reaches the cloud.
library;

import 'dart:async';

import '../core/domain.dart';

/// One row of the outbox, ready to send.
class OutboxEntry {
  const OutboxEntry({
    required this.opId,
    required this.entity,
    required this.payload,
    required this.createdAt,
  });

  /// UUIDv7, written in the same transaction as the bill.
  ///
  /// This is the idempotency key. A target must treat sending the same opId
  /// twice as the same operation, because a push that times out after the
  /// server committed it is indistinguishable from one that never arrived,
  /// and the retry is unavoidable.
  final String opId;

  final AuditEntity entity;

  /// JSON, exactly as the repository wrote it.
  final String payload;

  final DateTime createdAt;
}

/// What happened to one entry.
///
/// Three outcomes rather than a bool, because the difference between "try
/// again later" and "this will never work" decides whether the queue stops
/// or steps over it. Collapsing them is how one malformed row blocks every
/// bill behind it for ever.
enum SyncOutcome {
  /// It is on the server, or already was.
  sent,

  /// Nothing reached the server and it is worth trying again: no network,
  /// a timeout, a 5xx, a quota exhausted until midnight.
  retryLater,

  /// The server understood and refused, and repeating it would be refused
  /// again: a malformed payload, or a rule that forbids the write.
  rejected,
}

/// The result of sending one entry.
class SyncResult {
  const SyncResult._(this.outcome, {this.detail});

  const SyncResult.sent() : this._(SyncOutcome.sent);
  const SyncResult.retryLater(String detail)
      : this._(SyncOutcome.retryLater, detail: detail);
  const SyncResult.rejected(String detail)
      : this._(SyncOutcome.rejected, detail: detail);

  final SyncOutcome outcome;

  /// The underlying message, for the log and the Settings card. Never shown
  /// mid-sale: a sync problem must not interrupt billing.
  final String? detail;
}

/// Where queued changes go.
abstract class SyncTarget {
  /// Sends one entry. Must not throw: a transport failure is a
  /// [SyncOutcome.retryLater], not an exception, so the drainer has one way
  /// of handling trouble rather than two.
  Future<SyncResult> send(OutboxEntry entry);
}

/// A target that records what it was given, and can be told to misbehave.
///
/// The test double for everything in this layer. It deliberately models the
/// awkward cases rather than only the happy one, because the awkward cases
/// are the entire point of having a queue.
class FakeSyncTarget implements SyncTarget {
  FakeSyncTarget();

  /// Every opId this target accepted, in order.
  final List<String> sent = <String>[];

  /// Every entry it was asked to send, including the ones it refused, so a
  /// test can assert on retries.
  final List<String> attempted = <String>[];

  /// While true, every send comes back as [SyncOutcome.retryLater].
  bool offline = false;

  /// opIds this target refuses outright, as a server would refuse a
  /// malformed payload.
  final Set<String> reject = <String>{};

  /// Fails the next [failNextSends] attempts, then behaves. For testing
  /// backoff without leaving the target broken for ever.
  int failNextSends = 0;

  @override
  Future<SyncResult> send(OutboxEntry entry) async {
    attempted.add(entry.opId);

    if (reject.contains(entry.opId)) {
      return const SyncResult.rejected('refused by the fake target');
    }
    if (offline) {
      return const SyncResult.retryLater('fake target is offline');
    }
    if (failNextSends > 0) {
      failNextSends--;
      return const SyncResult.retryLater('fake target failing on purpose');
    }

    // Idempotent, like the real thing: the same opId twice is one send.
    if (!sent.contains(entry.opId)) sent.add(entry.opId);
    return const SyncResult.sent();
  }
}
