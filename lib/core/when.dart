/// "Today at 4:32 PM", "Yesterday at 9:05 AM", "3 days ago", "Never".
///
/// One phrasing of "when did this last happen", shared by the backup screen
/// and by cloud sync, because two screens answering the same question in two
/// different voices is how an owner ends up unsure which one to believe.
///
/// Pure and top-level: these strings are the whole point of both screens, so
/// they are tested without pumping a widget. Deliberately not `intl`. This is
/// one fixed phrasing, not a locale-sensitive one, and the app has no
/// localisation yet.
library;

import 'business_date.dart';

/// How long ago [at] was, in words a person can act on.
String describeWhen(DateTime? at, {required DateTime now}) {
  if (at == null) return 'Never';

  final onDay = BusinessDate(at.year, at.month, at.day);
  final today = BusinessDate(now.year, now.month, now.day);
  final time = _clock(at);

  if (onDay == today) return 'Today at $time';
  if (onDay == today.addDays(-1)) return 'Yesterday at $time';

  final days = now.difference(at).inDays;
  if (days < 7) return '$days days ago, at $time';
  return '${at.day} ${_monthNames[at.month - 1]} at $time';
}

const List<String> _monthNames = [
  'January', 'February', 'March', 'April', 'May', 'June',
  'July', 'August', 'September', 'October', 'November', 'December',
];

String _clock(DateTime at) {
  final hour12 = at.hour % 12 == 0 ? 12 : at.hour % 12;
  final minute = at.minute.toString().padLeft(2, '0');
  return '$hour12:$minute ${at.hour < 12 ? 'AM' : 'PM'}';
}
