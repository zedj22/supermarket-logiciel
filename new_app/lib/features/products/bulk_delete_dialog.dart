// Confirmation for "Delete Selected Products".
//
// Deleting products in this application is an ARCHIVE (soft delete): the row,
// its stock and every sale/purchase/return/movement snapshot survive. The
// dialog states that plainly, because the operator must not believe the
// action destroys history it cannot destroy.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/colors.dart';
import '../../core/strings.dart';
import '../../l10n/locale_provider.dart';

/// Returns `true` only when the operator explicitly confirmed.
Future<bool?> showBulkDeleteDialog(
  BuildContext context, {
  required int productCount,
}) {
  return showDialog<bool>(
    context: context,
    builder: (_) => _BulkDeleteDialog(productCount: productCount),
  );
}

class _BulkDeleteDialog extends ConsumerWidget {
  const _BulkDeleteDialog({required this.productCount});

  final int productCount;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;

    return AlertDialog(
      key: const Key('bulk-delete-dialog'),
      title: Row(
        children: [
          Icon(Icons.delete_sweep_outlined, size: 20, color: AppColors.error),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              AppStrings.t('bulk_delete_title', loc),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              AppStrings.t('bulk_products_selected', loc)
                  .replaceAll('{count}', '$productCount'),
              key: const Key('bulk-delete-count'),
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: AppColors.warning.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: AppColors.warning.withValues(alpha: 0.4),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.info_outline,
                    size: 18,
                    color: AppColors.warning,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      AppStrings.t('bulk_delete_history_note', loc),
                      key: const Key('bulk-delete-warning'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const Key('bulk-delete-cancel'),
          onPressed: () => Navigator.pop(context, false),
          child: Text(AppStrings.t('cancel', loc)),
        ),
        FilledButton.icon(
          key: const Key('bulk-delete-confirm'),
          style: FilledButton.styleFrom(
            backgroundColor: AppColors.error,
            foregroundColor: cs.onError,
          ),
          onPressed: () => Navigator.pop(context, true),
          icon: const Icon(Icons.delete_outline, size: 18),
          label: Text(AppStrings.t('delete', loc)),
        ),
      ],
    );
  }
}
