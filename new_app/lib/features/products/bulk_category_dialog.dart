// "Assign Category" for a multi-product selection.
//
// Reuses the catalog's existing category model and active-category list — the
// destination picker offers exactly the categories the product form offers,
// so no second notion of "assignable category" exists. The dialog only
// COLLECTS the choice; the caller performs the atomic request and reports its
// actual outcome.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/strings.dart';
import '../../l10n/locale_provider.dart';
import 'models.dart';
import 'products_providers.dart';

/// Returns the chosen category id, or `null` when cancelled.
///
/// A `null` category id cannot be represented by the return value (it is the
/// cancellation value), so "clear the category" travels as
/// [BulkCategoryChoice.clear] instead.
Future<BulkCategoryChoice?> showBulkCategoryDialog(
  BuildContext context, {
  required int productCount,
}) {
  return showDialog<BulkCategoryChoice>(
    context: context,
    builder: (_) => _BulkCategoryDialog(productCount: productCount),
  );
}

/// The outcome of the bulk-category dialog.
class BulkCategoryChoice {
  const BulkCategoryChoice(this.categoryId);

  /// Destination category, or null to clear the category.
  final String? categoryId;

  static const BulkCategoryChoice clear = BulkCategoryChoice(null);
}

class _BulkCategoryDialog extends ConsumerStatefulWidget {
  const _BulkCategoryDialog({required this.productCount});

  final int productCount;

  @override
  ConsumerState<_BulkCategoryDialog> createState() =>
      _BulkCategoryDialogState();
}

class _BulkCategoryDialogState extends ConsumerState<_BulkCategoryDialog> {
  /// `null` = nothing chosen yet; a [String] = that category; the sentinel
  /// [_clearSentinel] = "remove the category".
  String? _selection;
  bool _touched = false;

  static const String _clearSentinel = '__clear__';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final categories = ref.watch(categoriesProvider).activeItems;
    final canConfirm = _selection != null;

    return AlertDialog(
      key: const Key('bulk-category-dialog'),
      title: Text(AppStrings.t('bulk_assign_category', loc)),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              AppStrings.t('bulk_assign_category_hint', loc),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.75),
              ),
            ),
            const SizedBox(height: 12),
            Container(
              key: const Key('bulk-category-count'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: theme.colorScheme.primary.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.checklist_rtl,
                    size: 18,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      AppStrings.t('bulk_products_will_update', loc)
                          .replaceAll(
                        '{count}',
                        '${widget.productCount}',
                      ),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            DropdownButtonFormField<String>(
              key: const Key('bulk-category-field'),
              initialValue: _selection,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: AppStrings.t('category', loc),
                errorText: _touched && _selection == null
                    ? AppStrings.t('bulk_category_required', loc)
                    : null,
                border: const OutlineInputBorder(),
                isDense: true,
              ),
              items: [
                DropdownMenuItem<String>(
                  value: _clearSentinel,
                  child: Text(
                    AppStrings.t('bulk_category_clear', loc),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                for (final CategoryModel category in categories)
                  DropdownMenuItem<String>(
                    value: category.id,
                    child: Text(
                      category.name,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (value) => setState(() {
                _touched = true;
                _selection = value;
              }),
            ),
            if (categories.isEmpty) ...[
              const SizedBox(height: 8),
              Text(
                AppStrings.t('bulk_no_active_categories', loc),
                key: const Key('bulk-category-empty'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const Key('bulk-category-cancel'),
          onPressed: () => Navigator.pop(context),
          child: Text(AppStrings.t('cancel', loc)),
        ),
        FilledButton(
          key: const Key('bulk-category-confirm'),
          onPressed: !canConfirm
              ? null
              : () {
                  final chosen = _selection!;
                  Navigator.pop(
                    context,
                    chosen == _clearSentinel
                        ? BulkCategoryChoice.clear
                        : BulkCategoryChoice(chosen),
                  );
                },
          child: Text(AppStrings.t('confirm', loc)),
        ),
      ],
    );
  }
}
