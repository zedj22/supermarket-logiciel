// Category filter shared by the purchase product pickers.
//
// The options are the catalog's existing ACTIVE categories, loaded through
// the same `categoriesProvider` the products screen and product form use —
// no second category source and no duplicated category data. `null` means
// "All": every product, exactly as before the filter existed.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/strings.dart';
import '../products/models.dart';
import '../products/products_providers.dart';

class PurchaseCategoryFilter extends ConsumerStatefulWidget {
  const PurchaseCategoryFilter({
    super.key,
    required this.value,
    required this.onChanged,
    required this.testKey,
  });

  /// Selected category id; `null` = All.
  final String? value;
  final ValueChanged<String?> onChanged;

  /// Key of the dropdown itself (tests target the option labels too).
  final String testKey;

  @override
  ConsumerState<PurchaseCategoryFilter> createState() =>
      _PurchaseCategoryFilterState();
}

class _PurchaseCategoryFilterState
    extends ConsumerState<PurchaseCategoryFilter> {
  @override
  void initState() {
    super.initState();
    // Reuse the catalog's category state. Loading only when it is empty
    // keeps a picker opened from the products screen to zero extra calls.
    Future.microtask(() {
      if (!mounted) return;
      final state = ref.read(categoriesProvider);
      if (state.items.isEmpty && !state.loading) {
        ref.read(categoriesProvider.notifier).load(status: 'active');
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final loc = Localizations.localeOf(context).languageCode;
    final categories = ref.watch(categoriesProvider).activeItems;
    // A category that vanished (archived elsewhere) falls back to All
    // instead of leaving the dropdown in an invalid state.
    final known = categories.any((category) => category.id == widget.value);
    return DropdownButtonFormField<String?>(
      key: Key(widget.testKey),
      initialValue: known ? widget.value : null,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: AppStrings.t('category', loc),
        isDense: true,
      ),
      items: [
        DropdownMenuItem<String?>(
          value: null,
          child: Text(
            AppStrings.t('all', loc),
            key: Key('${widget.testKey}-all'),
          ),
        ),
        for (final CategoryModel category in categories)
          DropdownMenuItem<String?>(
            value: category.id,
            child: Text(category.name, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: widget.onChanged,
    );
  }
}
