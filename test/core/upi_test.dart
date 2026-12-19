/// The UPI ID check: shape only, because the app is offline and cannot ask a
/// UPI app whether an ID exists. What it must do is catch the typos a phone
/// keyboard makes, since a QR code with one in it pays nobody.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:restaurant_pos/core/upi.dart';

void main() {
  group('accepted', () {
    for (final vpa in [
      'annapurna@okaxis',
      'ravi.kumar@ybl',
      '9000000000@paytm',
      'shop_01@oksbi',
      'a-b@upi',
    ]) {
      test(vpa, () => expect(isValidUpiVpa(vpa), isTrue));
    }

    test('with a capital letter the keyboard added unasked', () {
      expect(isValidUpiVpa('Annapurna@OkAxis'), isTrue);
    });

    test('with spaces around it', () {
      expect(isValidUpiVpa('  annapurna@okaxis  '), isTrue);
    });
  });

  group('refused', () {
    for (final (vpa, why) in [
      ('', 'empty'),
      ('annapurna', 'no @ at all'),
      ('annapurna@', 'no provider'),
      ('@okaxis', 'no handle'),
      ('a@okaxis', 'a one-letter handle, almost always a slip'),
      ('anna purna@okaxis', 'a space inside'),
      ('anna@ok@axis', 'two @ signs'),
      ('annapurna@okaxis.com', 'an email address, not a UPI ID'),
      ('annapurna@ok1', 'digits in the provider'),
      ('anna#purna@okaxis', 'a character UPI does not allow'),
    ]) {
      test(why, () => expect(isValidUpiVpa(vpa), isFalse, reason: vpa));
    }
  });

  group('stored form', () {
    test('trimmed and lower-cased', () {
      expect(storedUpiVpa('  Annapurna@OkAxis '), 'annapurna@okaxis');
    });

    test('null rather than empty, so no QR code prints for a blank field', () {
      expect(storedUpiVpa(null), isNull);
      expect(storedUpiVpa(''), isNull);
      expect(storedUpiVpa('   '), isNull);
    });
  });
}
