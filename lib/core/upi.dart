/// The UPI ID (VPA) that the receipt's "Scan to pay" QR code pays into.
///
/// Pure Dart, like the rest of `core/`. The check is deliberately about shape
/// only: whether an ID actually exists can only be known by a UPI app, and
/// this app is offline. What it does catch is the mistakes that are easy to
/// make on a phone keyboard and expensive to find later, because a QR code
/// with a typo in it pays nobody, and the first person to notice is a
/// customer at the counter whose payment failed.
library;

/// The handle part: letters, digits, dot, hyphen and underscore, as NPCI
/// allows. At least two characters, so a stray single letter is caught.
final RegExp _handle = RegExp(r'^[a-z0-9._-]{2,256}$');

/// The provider part after the `@`: `okaxis`, `ybl`, `paytm`, `oksbi` and so
/// on. Letters only, which is what every live PSP handle is.
final RegExp _provider = RegExp(r'^[a-z]{2,64}$');

/// The form a UPI ID is stored and printed in: trimmed and lower-cased.
///
/// UPI IDs are case-insensitive, and a phone keyboard capitalises the first
/// letter unasked, so `Annapurna@OkAxis` and `annapurna@okaxis` are the same
/// account and should be stored as one value.
String normaliseUpiVpa(String value) => value.trim().toLowerCase();

/// A UPI ID as stored: normalised, and null rather than empty when none was
/// given, because the receipt prints a QR code for any non-empty value.
String? storedUpiVpa(String? value) {
  if (value == null || value.trim().isEmpty) return null;
  return normaliseUpiVpa(value);
}

/// Whether [value] has the shape of a UPI ID: `handle@provider`.
///
/// Normalised first, so a capital letter or a trailing space is not a reason
/// to refuse it.
bool isValidUpiVpa(String value) {
  final v = normaliseUpiVpa(value);
  final at = v.indexOf('@');
  if (at <= 0 || at != v.lastIndexOf('@')) return false;
  return _handle.hasMatch(v.substring(0, at)) &&
      _provider.hasMatch(v.substring(at + 1));
}

/// The sentence shown when [isValidUpiVpa] refuses a value. One place, so
/// setup and Settings say the same thing.
const String kUpiVpaProblem =
    'That UPI ID does not look right. It should look like name@okaxis, '
    'with no spaces.';
