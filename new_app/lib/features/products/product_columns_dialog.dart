// Column-visibility configuration for the Products table.
//
// The dialog is a view over [productTableColumnsProvider]; the rules it
// enforces live in `product_table_config.dart` (Actions can never be hidden,
// never more than 12 visible columns), so a saved — or hand-edited — value
// can never produce an invalid table.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/strings.dart';
import '../../l10n/locale_provider.dart';
import 'product_table_config.dart';

Future<void> showProductColumnsDialog(
  BuildContext context, {
  required bool canUpdate,
  required bool canArchive,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => ProductColumnsDialog(
      canUpdate: canUpdate,
      canArchive: canArchive,
    ),
  );
}

class ProductColumnsDialog extends ConsumerWidget {
  const ProductColumnsDialog({
    super.key,
    required this.canUpdate,
    required this.canArchive,
  });

  final bool canUpdate;
  final bool canArchive;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final config = ref.watch(productTableColumnsProvider);
    final pool = productColumnPool(
      canUpdate: canUpdate,
      canArchive: canArchive,
    );
    final notifier = ref.read(productTableColumnsProvider.notifier);
    final atLimit = config.isAtLimitWithin(pool);
    final selectedCount = config.countVisibleWithin(pool) +
        (pool.contains(ProductColumn.actions) ? 1 : 0);

    return AlertDialog(
      key: const Key('products-columns-dialog'),
      title: Row(
        children: [
          Icon(Icons.view_column_outlined, size: 20, color: cs.primary),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              AppStrings.t('products_columns_title', loc),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
      contentPadding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
      content: SizedBox(
        width: 430,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              AppStrings.t('products_columns_hint', loc),
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurface.withValues(alpha: 0.75),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Container(
                  key: const Key('products-columns-count'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: atLimit
                        ? cs.error.withValues(alpha: 0.12)
                        : cs.primary.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '$selectedCount / $kMaxProductTableColumns',
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: atLimit ? cs.error : cs.primary,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    AppStrings.t('products_columns_limit', loc),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurface.withValues(alpha: 0.7),
                    ),
                  ),
                ),
              ],
            ),
            if (atLimit) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Icon(
                    Icons.info_outline,
                    size: 16,
                    color: cs.error,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      AppStrings.t(
                        'products_columns_limit_reached',
                        loc,
                      ),
                      key: const Key('products-columns-limit'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.error,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 8),
            const Divider(height: 1),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 320),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final spec in kProductColumnSpecs)
                      if (pool.contains(spec.column))
                        _columnTile(
                          theme,
                          loc,
                          ref,
                          spec,
                          config,
                          pool,
                          notifier,
                          atLimit: atLimit,
                        ),
                  ],
                ),
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  TextButton.icon(
                    key: const Key('products-columns-select-all'),
                    onPressed: () => notifier.selectAll(pool),
                    icon: const Icon(Icons.done_all, size: 16),
                    label: Text(
                      AppStrings.t('products_columns_select_all', loc),
                    ),
                  ),
                  TextButton.icon(
                    key: const Key('products-columns-reset'),
                    onPressed: notifier.resetToDefaults,
                    icon: const Icon(Icons.restore, size: 16),
                    label: Text(AppStrings.t('products_columns_reset', loc)),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const Key('products-columns-close'),
          onPressed: () => Navigator.pop(context),
          child: Text(AppStrings.t('close', loc)),
        ),
      ],
    );
  }

  Widget _columnTile(
    ThemeData theme,
    String loc,
    WidgetRef ref,
    ProductColumnSpec spec,
    ProductTableColumns config,
    List<ProductColumn> pool,
    ProductTableColumnsNotifier notifier, {
    required bool atLimit,
  }) {
    final locked = config.isLocked(spec.column);
    final selected = config.isVisible(spec.column);
    // At the ceiling every unselected column is unavailable until one is
    // released — the 13th column is never reachable.
    final blocked = !selected && (locked || atLimit);
    return CheckboxListTile(
      key: Key('products-column-toggle-${spec.column.name}'),
      dense: true,
      visualDensity: VisualDensity.compact,
      controlAffinity: ListTileControlAffinity.leading,
      value: selected || locked,
      onChanged: locked || blocked
          ? null
          : (_) => notifier.toggle(spec.column, pool: pool),
      secondary: locked
          ? Icon(
              Icons.lock_outline,
              size: 16,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
            )
          : null,
      title: Text(
        AppStrings.t(spec.labelKey, loc),
        style: theme.textTheme.bodyMedium?.copyWith(
          fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
        ),
      ),
      subtitle: locked
          ? Text(
              AppStrings.t('products_columns_always_visible', loc),
              style: theme.textTheme.bodySmall?.copyWith(
                fontSize: 11,
                color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
              ),
            )
          : (spec.wideOnly
              ? Text(
                  AppStrings.t('products_columns_wide_only', loc),
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontSize: 11,
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
                  ),
                )
              : null),
    );
  }
}
