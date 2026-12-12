// Release-mode replacement for Flutter's default ErrorWidget.
//
// A temporary database outage must never paint the raw black/grey error
// box, and a translation miss must never show a stack trace to a cashier.
// The default builder is only replaced in release builds; debug keeps the
// red screen so developers still notice.
import 'package:flutter/material.dart';

import '../strings.dart';

/// Last locale seen by the running app, so this widget can be localized
/// without a BuildContext (ErrorWidget has none that we can trust).
String appLocaleCode = 'ar';

class AppUnexpectedErrorView extends StatelessWidget {
  const AppUnexpectedErrorView({super.key});

  @override
  Widget build(BuildContext context) {
    final loc = appLocaleCode;
    return Directionality(
      textDirection: loc == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      child: Container(
        color: const Color(0xFF1E1E1E),
        alignment: Alignment.center,
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.warning_amber_rounded, size: 40, color: Colors.amber),
            const SizedBox(height: 12),
            Text(
              AppStrings.t('unexpected_error', loc),
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white, fontSize: 16),
            ),
            const SizedBox(height: 6),
            Text(
              AppStrings.t('api_error_retry', loc),
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70, fontSize: 13),
            ),
          ],
        ),
      ),
    );
  }
}
