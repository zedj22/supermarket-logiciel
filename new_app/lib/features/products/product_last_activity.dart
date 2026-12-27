// Read-only formatting for the optional Products "Last Activity" column.
//
// Selection comes from the ProductModel (`lastActivityAt`): `updated_at`
// when it is later than `created_at`, otherwise `created_at`. This file only
// formats that authoritative timestamp for display; it never writes data.
//
// The app's display convention is local time (`toLocal()`). The compact
// pattern keeps the table narrow while each locale keeps its own order and
// month name. Arabic date text is rendered LTR by the cell (see
// `numericText` in core/numeric_text.dart) so digits never reorder in RTL.
import 'models.dart';

const Map<String, List<String>> _shortMonths = <String, List<String>>{
  'ar': <String>[
    'يناير',
    'فبراير',
    'مارس',
    'أبريل',
    'مايو',
    'يونيو',
    'يوليو',
    'أغسطس',
    'سبتمبر',
    'أكتوبر',
    'نوفمبر',
    'ديسمبر',
  ],
  'fr': <String>[
    'janv.',
    'févr.',
    'mars',
    'avr.',
    'mai',
    'juin',
    'juil.',
    'août',
    'sept.',
    'oct.',
    'nov.',
    'déc.',
  ],
  'en': <String>[
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ],
};

/// Format a product activity timestamp for the given locale (`ar` / `fr` /
/// `en`). Null or invalid input renders the shared em dash placeholder.
String formatProductLastActivity(
  DateTime? timestamp,
  String locale, {
  bool includeSeconds = false,
}) {
  if (timestamp == null) return '—';
  final local = timestamp.toLocal();
  final months = _shortMonths[locale] ?? _shortMonths['en']!;
  final month = months[local.month - 1];
  final hour = local.hour.toString().padLeft(2, '0');
  final minute = local.minute.toString().padLeft(2, '0');
  final time = includeSeconds
      ? '$hour:$minute:${local.second.toString().padLeft(2, '0')}'
      : '$hour:$minute';
  if (locale == 'ar' || locale == 'fr') {
    return '${local.day} $month ${local.year} $time';
  }
  return '$month ${local.day}, ${local.year} $time';
}

/// Full timestamp shown in the cell tooltip (includes seconds).
String formatProductLastActivityTooltip(DateTime timestamp, String locale) =>
    formatProductLastActivity(timestamp, locale, includeSeconds: true);

/// Product activity time selected from the authoritative model timestamps.
DateTime? productLastActivityAt(ProductModel product) => product.lastActivityAt;
