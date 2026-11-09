/// The real [SyncTarget]: pushes a queued entry into Firestore.
///
/// Deliberately thin. Everything that involves a decision lives in the pure
/// functions below, because `cloud_firestore` is a platform plugin and cannot
/// run under `flutter test`: there is no method channel in the Dart VM. So
/// the mapping and the error handling are covered by tests and the `set()`
/// call is not, and as little as possible is left inside it.
///
/// The shapes here were read off `bill_repository.dart` rather than designed,
/// after the first attempt guessed wrong. Three things the payload does NOT
/// contain, which SYNC.md assumed it would: the bill's id, the financial
/// year, and the device id. What it does carry is `invoice_no`, which is
/// unique within a financial year and encodes both the device letter and the
/// year, so that is the cross-reference a cancellation uses.
library;

import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';

import '../core/domain.dart';
import 'sync_target.dart';

/// Where one entry goes and what it looks like when it gets there.
typedef SyncDocument = ({
  String collection,
  String id,
  Map<String, Object?> data,
});

/// Turns a queued entry into the document the security rules will accept.
///
/// The field lists are not arbitrary: `firestore.rules` refuses anything
/// without them. A change here without a change there is refused at the
/// boundary, which is the point of validating in the rules rather than only
/// in Dart.
///
/// Throws [FormatException] when the payload cannot produce a valid
/// document. The caller turns that into [SyncOutcome.rejected], because a
/// payload this malformed will be exactly as malformed next time.
SyncDocument documentFor(OutboxEntry entry) {
  Object? parsed;
  try {
    parsed = jsonDecode(entry.payload);
  } on FormatException catch (e) {
    throw FormatException('payload is not JSON: ${e.message}');
  }
  if (parsed is! Map<String, Object?>) {
    throw const FormatException('payload is not a JSON object');
  }
  final envelope = parsed;

  return switch (envelope['op']) {
    'bill_created' => _bill(entry, envelope),
    'bill_cancelled' => _cancellation(entry, envelope),
    final Object? op =>
      throw FormatException('nothing here handles the op "$op"'),
  };
}

SyncDocument _bill(OutboxEntry entry, Map<String, Object?> envelope) {
  final bill = envelope['bill'];
  if (bill is! Map<String, Object?>) {
    throw const FormatException('bill_created has no bill object');
  }

  final total = bill['total'];
  if (total is! int) {
    throw const FormatException('total is missing or not an integer');
  }
  if (total < 0) {
    throw const FormatException('total is negative');
  }

  return (
    collection: 'bills',
    // The outbox opId is the only stable id in the payload, and it is
    // already the idempotency key, so a retry lands on the same document.
    id: entry.opId,
    data: <String, Object?>{
      'opId': entry.opId,
      'invoiceNo': _string(bill, 'invoice_no'),
      'businessDate': _string(bill, 'business_date'),
      'status': _string(bill, 'status'),
      'docType': _string(bill, 'doc_type'),
      'orderType': _string(bill, 'order_type'),
      'totalPaise': total,
      'createdAt': entry.createdAt.toUtc().toIso8601String(),
      // Carried whole, so the cloud copy is the bill rather than a summary
      // of it. A tax record that cannot be reprinted is not a record.
      'bill': bill,
    },
  );
}

SyncDocument _cancellation(OutboxEntry entry, Map<String, Object?> envelope) =>
    (
      collection: 'cancellations',
      id: entry.opId,
      data: <String, Object?>{
        'opId': entry.opId,
        // By invoice number, not by document id. The cancel payload has no
        // way of knowing which outbox op created the bill, and the invoice
        // number is what a human and the CA would use anyway.
        'invoiceNo': _string(envelope, 'invoice_no'),
        'reason': _string(envelope, 'reason'),
        'createdAt': entry.createdAt.toUtc().toIso8601String(),
      },
    );

String _string(Map<String, Object?> m, String key) {
  final v = m[key];
  if (v is! String || v.isEmpty) {
    throw FormatException('$key is missing or not a non-empty string');
  }
  return v;
}

/// Which outcome a Firebase error code deserves.
///
/// The distinction that matters is the one in `sync_target.dart`: "try again"
/// versus "this will never work". Wrong in the permissive direction retries a
/// doomed write for ever; wrong in the strict direction drops a bill because
/// the wifi blinked. Unknown codes therefore retry, because a retry costs a
/// write and a wrong `rejected` costs a bill.
SyncOutcome outcomeForFirebaseCode(String code) => switch (code) {
      'permission-denied' ||
      'unauthenticated' ||
      'invalid-argument' ||
      'not-found' ||
      'already-exists' ||
      'failed-precondition' =>
        SyncOutcome.rejected,
      _ => SyncOutcome.retryLater,
    };

class FirestoreTarget implements SyncTarget {
  FirestoreTarget({
    required FirebaseFirestore firestore,
    required this.outletId,
  }) : _db = firestore;

  final FirebaseFirestore _db;

  /// Which outlet's collection this device writes into. The rules check the
  /// same thing against the signed-in account's claim, so a wrong value here
  /// is refused rather than quietly writing somewhere else.
  final String outletId;

  @override
  Future<SyncResult> send(OutboxEntry entry) async {
    if (entry.entity != AuditEntity.bill) {
      // Only bills go up in this phase, per SYNC.md decision 1. The drainer
      // filters these out before they reach here; this is the backstop.
      return const SyncResult.rejected('only bills are synced in this phase');
    }

    final SyncDocument doc;
    try {
      doc = documentFor(entry);
    } on FormatException catch (e) {
      return SyncResult.rejected('cannot build a document: ${e.message}');
    }

    final ref = _db
        .collection('outlets')
        .doc(outletId)
        .collection(doc.collection)
        .doc(doc.id);

    try {
      await ref.set(doc.data);
      return const SyncResult.sent();
    } on FirebaseException catch (e) {
      // The rules refuse a second create. That means the document is already
      // there, which is success from the queue's point of view: this is the
      // retry-after-a-timeout-that-actually-committed case.
      if (e.code == 'permission-denied' && await _exists(ref)) {
        return const SyncResult.sent();
      }
      final detail = '${e.code}: ${e.message ?? ''}';
      return outcomeForFirebaseCode(e.code) == SyncOutcome.rejected
          ? SyncResult.rejected(detail)
          : SyncResult.retryLater(detail);
    } on Object catch (e) {
      return SyncResult.retryLater('$e');
    }
  }

  Future<bool> _exists(DocumentReference<Map<String, Object?>> ref) async {
    try {
      return (await ref.get()).exists;
    } on Object {
      return false;
    }
  }
}
