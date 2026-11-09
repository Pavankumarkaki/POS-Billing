/// The Firestore target's decisions: what a queued entry becomes, and what a
/// Firebase error code means.
///
/// Only the pure functions are tested. `cloud_firestore` is a platform
/// plugin and there is no method channel under `flutter test`, so
/// `FirestoreTarget.send` itself is not covered here and is marked "not run"
/// in SYNC.md. Everything that involves a decision was pushed out of it and
/// into `documentFor` and `outcomeForFirebaseCode` for exactly that reason.
///
/// The payloads below are the real thing, built by committing a sale through
/// `BillRepository` rather than hand-written, because the first version of
/// this mapping was written from the design doc and guessed three field
/// names wrong.
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:restaurant_pos/core/domain.dart';
import 'package:restaurant_pos/core/money.dart';
import 'package:restaurant_pos/core/tax.dart';
import 'package:restaurant_pos/data/bill_repository.dart';
import 'package:restaurant_pos/sync/firestore_target.dart';
import 'package:restaurant_pos/sync/sync_target.dart';

import '../data/fixture.dart';

void main() {
  OutboxEntry entry(String payload, {String opId = 'op-1'}) => OutboxEntry(
        opId: opId,
        entity: AuditEntity.bill,
        payload: payload,
        createdAt: DateTime.utc(2026, 6, 18, 12),
      );

  group('a real bill from the repository', () {
    late Fixture f;
    late String payload;

    setUp(() async {
      f = await Fixture.create();
      final computed = computeBill(
        cart: [
          CartLine(
            itemId: kItemBiryani,
            nameSnapshot: 'Chicken Dum Biryani',
            unitPrice: Paise.fromRupees(240),
            qty: 2,
            taxClass: TaxClass.gst5,
          ),
        ],
        config: const TaxConfig(
          mode: TaxMode.regular5,
          pricesIncludeTax: false,
        ),
        orderType: OrderType.dine,
      );
      await BillRepository(f.db).commitSale(
        computed: computed,
        payments: [PaymentIntent(PaymentMode.cash, computed.total)],
        deviceId: kDeviceId,
        userId: kOwnerId,
      );

      final row = await (f.db.select(f.db.outbox)).getSingle();
      payload = row.payload;
    });

    tearDown(() => f.close());

    test('maps without complaint', () {
      final doc = documentFor(entry(payload));
      expect(doc.collection, 'bills');
      expect(doc.id, 'op-1');
    });

    test('carries every field the security rules demand', () {
      // firestore.rules refuses a bill without exactly these. If this test
      // and that file ever disagree, the push is refused at the boundary,
      // which is the whole point of validating there as well as here.
      final doc = documentFor(entry(payload)).data;
      expect(
        doc.keys,
        containsAll(<String>[
          'opId',
          'invoiceNo',
          'businessDate',
          'status',
          'totalPaise',
          'createdAt',
          'bill',
        ]),
      );
      expect(doc['totalPaise'], isA<int>());
      expect(doc['bill'], isA<Map<String, Object?>>());
    });

    test('the id is the idempotency key, and is also a field', () {
      // A retry after a timeout that actually committed must land on the
      // same document rather than creating a second copy of the bill.
      final doc = documentFor(entry(payload));
      expect(doc.data['opId'], doc.id);
    });

    test('the whole bill is carried, not a summary of it', () {
      // A tax record that cannot be reprinted is not a record.
      final bill = documentFor(entry(payload)).data['bill']!
          as Map<String, Object?>;
      expect(bill['lines'], isA<List<Object?>>());
      expect((bill['lines']! as List<Object?>), hasLength(1));
      expect(bill['payments'], isA<List<Object?>>());
      expect(bill['cgst'], isA<int>());
      expect(bill['sgst'], isA<int>());
    });

    test('the totals agree with the bill it came from', () {
      final doc = documentFor(entry(payload)).data;
      final bill = doc['bill']! as Map<String, Object?>;
      expect(doc['totalPaise'], bill['total']);
    });

    test('createdAt is UTC, so two devices can be ordered against each other',
        () {
      final doc = documentFor(entry(payload)).data;
      expect(doc['createdAt'], endsWith('Z'));
    });
  });

  group('a cancellation', () {
    const payload = '{"op":"bill_cancelled","bill_id":"b-1",'
        '"invoice_no":"A/2627/000001","reason":"wrong table","by":"u-1"}';

    test('goes to its own collection, never near the bill', () {
      final doc = documentFor(entry(payload, opId: 'cancel-1'));
      expect(doc.collection, 'cancellations');
      expect(doc.id, 'cancel-1');
    });

    test('names the bill by invoice number', () {
      // The cancel payload has no way of knowing which outbox op created the
      // bill, so the document id cannot be the reference. The invoice number
      // is in both payloads and is what a human would use.
      final doc = documentFor(entry(payload, opId: 'cancel-1')).data;
      expect(doc['invoiceNo'], 'A/2627/000001');
      expect(doc['reason'], 'wrong table');
    });

    test('is refused without a reason', () {
      expect(
        () => documentFor(entry(
          '{"op":"bill_cancelled","invoice_no":"A/2627/000001"}',
        )),
        throwsFormatException,
      );
    });
  });

  group('a payload that cannot become a document', () {
    test('is refused rather than retried for ever', () {
      // Each of these throws, and FirestoreTarget turns that into
      // SyncOutcome.rejected, so the queue steps over it instead of
      // blocking every bill behind it.
      for (final bad in <String>[
        'not json at all',
        '[]',
        '"a string"',
        '{"op":"something_else"}',
        '{}',
        '{"op":"bill_created"}',
        '{"op":"bill_created","bill":{}}',
        '{"op":"bill_created","bill":{"total":"48000"}}',
        '{"op":"bill_created","bill":{"total":-1}}',
      ]) {
        expect(
          () => documentFor(entry(bad)),
          throwsFormatException,
          reason: 'should refuse: $bad',
        );
      }
    });

    test('a bill missing its invoice number is refused', () {
      final bill = jsonEncode({
        'op': 'bill_created',
        'bill': {
          'total': 48000,
          'business_date': '2026-06-18',
          'status': 'paid',
          'doc_type': 'tax_invoice',
          'order_type': 'dine',
        },
      });
      expect(() => documentFor(entry(bill)), throwsFormatException);
    });
  });

  group('what a Firebase error code means', () {
    test('the rules saying no is permanent', () {
      for (final code in <String>[
        'permission-denied',
        'unauthenticated',
        'invalid-argument',
        'not-found',
        'already-exists',
        'failed-precondition',
      ]) {
        expect(outcomeForFirebaseCode(code), SyncOutcome.rejected,
            reason: code);
      }
    });

    test('a network or server problem is worth another go', () {
      for (final code in <String>[
        'unavailable',
        'deadline-exceeded',
        'resource-exhausted',
        'aborted',
        'internal',
        'cancelled',
        'unknown',
      ]) {
        expect(outcomeForFirebaseCode(code), SyncOutcome.retryLater,
            reason: code);
      }
    });

    test('an unrecognised code retries rather than drops the bill', () {
      // The asymmetry is deliberate: a needless retry costs one write, a
      // wrong rejection costs a tax record.
      expect(
        outcomeForFirebaseCode('something-firebase-added-last-tuesday'),
        SyncOutcome.retryLater,
      );
    });

    test('resource-exhausted retries, because the quota resets', () {
      // SYNC.md section 4: an exhausted Spark quota stops responding until
      // midnight Pacific. That is the definition of try again later.
      expect(
        outcomeForFirebaseCode('resource-exhausted'),
        SyncOutcome.retryLater,
      );
    });
  });
}
