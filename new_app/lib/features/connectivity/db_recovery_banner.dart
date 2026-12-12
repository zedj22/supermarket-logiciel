// Subtle, localized, non-blocking database recovery indicator.
//
// A temporary PostgreSQL outage is not an error the cashier must act on:
// the backend starts the supervised service and the page reloads itself.
// This strip says so in the operator's language (ar / fr / en), on one
// line, without a modal and without taking navigation away.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/strings.dart';
import '../../l10n/locale_provider.dart';
import 'db_status_provider.dart';

class DbRecoveryBanner extends ConsumerWidget {
  const DbRecoveryBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(dbStatusProvider);
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;

    if (status.status == DbAvailability.unknown) return const SizedBox.shrink();
    if (status.status == DbAvailability.online && !status.showRecovered) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final recovered = status.showRecovered;
    final offline = status.status == DbAvailability.offline;
    final color = recovered
        ? Colors.green
        : offline
            ? theme.colorScheme.error
            : Colors.amber;
    final titleKey = recovered
        ? 'db_recovery_recovered'
        : offline
            ? 'db_recovery_offline'
            : 'db_recovery_running';
    final hintKey = recovered
        ? 'db_recovery_recovered_hint'
        : offline
            ? 'db_recovery_offline_hint'
            : 'db_recovery_running_hint';
    final needsAdmin = offline && dbNeedsAdministrator(status.failure);

    return Semantics(
      liveRegion: true,
      child: Container(
        key: const Key('db-recovery-banner'),
        width: double.infinity,
        color: color.withValues(alpha: 0.14),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          children: [
            if (recovered)
              Icon(Icons.check_circle_outline, size: 18, color: color)
            else
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation<Color>(color),
                ),
              ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    AppStrings.t(titleKey, loc),
                    key: const Key('db-recovery-banner-title'),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                  Text(
                    AppStrings.t(
                      needsAdmin ? 'db_recovery_admin_hint' : hintKey,
                      loc,
                    ),
                    key: const Key('db-recovery-banner-hint'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
