// Multi-select product picker for the bulk purchase dialog.
//
// The picker is server-paginated (50 rows per page) and can either add the
// CURRENTLY LOADED rows or EVERY product matching the active search/category
// filter. Selected products live in a map keyed by id, so they survive
// scrolling, loading more rows, searches and category changes. The count on
// screen is the real selection count, never the loaded-row count.
//
// The two select-all actions are deliberately separate:
//   * the header checkbox adds/removes only the loaded rows;
//   * "Select all matching" asks the server for the whole filtered set and
//     adds it, including rows that were never loaded in Flutter.
// Changing filters never clears an explicit selection; the "selected across
// filters" line and the Clear button make that state visible so a product
// from a previous filter is never added by surprise.
import 'dart:async';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/strings.dart';
import '../../network/api_client.dart';
import '../auth/auth_provider.dart';
import '../products/models.dart';
import 'purchase_category_filter.dart';

const Duration kPurchaseMultiPickerDebounce = Duration(milliseconds: 300);

/// Rows loaded per page. Small enough to keep the dialog responsive, large
/// enough that a normal catalogue needs only a few "Load more" taps.
const int kPurchasePickerPageSize = 50;

Future<List<ProductModel>?> showPurchaseProductMultiPicker(
  BuildContext context, {
  Set<String> excludeIds = const {},
}) {
  return showDialog<List<ProductModel>>(
    context: context,
    builder: (_) => PurchaseProductMultiPicker(excludeIds: excludeIds),
  );
}

class PurchaseProductMultiPicker extends ConsumerStatefulWidget {
  /// Products already staged on the invoice — hidden from the list.
  final Set<String> excludeIds;

  const PurchaseProductMultiPicker({super.key, this.excludeIds = const {}});

  @override
  ConsumerState<PurchaseProductMultiPicker> createState() =>
      _PurchaseProductMultiPickerState();
}

class _PurchaseProductMultiPickerState
    extends ConsumerState<PurchaseProductMultiPicker> {
  final TextEditingController _search = TextEditingController();
  Timer? _debounce;
  int _requestId = 0;

  List<ProductModel> _items = const [];
  bool _loading = false;
  bool _loadingMore = false;
  bool _selectingAllMatching = false;
  String? _error;

  int _page = 1;
  int _pages = 1;
  int _total = 0;

  /// Selected category id; `null` = All products.
  String? _categoryId;

  /// Selection in pick order (LinkedHashMap insertion order) so the staged
  /// invoice keeps the operator's sequence.
  final Map<String, ProductModel> _selected = {};

  @override
  void initState() {
    super.initState();
    _load(reset: true);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  String get _loc => Localizations.localeOf(context).languageCode;

  void _onChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(
      kPurchaseMultiPickerDebounce,
      () => _load(reset: true),
    );
  }

  /// Category change reloads page 1 for the new filter. [_selected] is left
  /// untouched, so products picked under a previous filter stay staged.
  void _onCategoryChanged(String? value) {
    if (value == _categoryId) return;
    setState(() => _categoryId = value);
    _debounce?.cancel();
    _load(reset: true);
  }

  Map<String, dynamic> _filterParams() => {
        if (_search.text.trim().isNotEmpty) 'search': _search.text.trim(),
        if (_categoryId != null) 'category_id': _categoryId,
      };

  Future<void> _load({required bool reset}) async {
    if (_loadingMore || _loading) return;
    final requestId = ++_requestId;
    final targetPage = reset ? 1 : _page + 1;
    setState(() {
      if (reset) {
        _loading = true;
      } else {
        _loadingMore = true;
      }
      _error = null;
    });
    final dio = ref.read(apiClientProvider).dio;
    try {
      // First page without a category keeps the picker's existing bounded
      // search endpoint (barcode/name relevance, exact scan support). Later
      // pages and category filters use the paginated catalog list, which
      // shares the same search + category predicates.
      final useBoundedSearch = _categoryId == null && targetPage == 1;
      final response = useBoundedSearch
          ? await dio.get(
              '/api/v1/products/search',
              queryParameters: {
                if (_search.text.trim().isNotEmpty)
                  'q': _search.text.trim(),
                'limit': kPurchasePickerPageSize,
              },
            )
          : await dio.get(
              '/api/v1/products',
              queryParameters: {
                'page': targetPage,
                'page_size': kPurchasePickerPageSize,
                'status': 'active',
                'sort_by': 'name',
                'sort_order': 'asc',
                ..._filterParams(),
              },
            );
      if (requestId != _requestId || !mounted) return;
      final data = response.data as Map<String, dynamic>? ?? const {};
      final rows = (data['items'] as List<dynamic>? ?? const [])
          .map((e) => ProductModel.fromJson(e as Map<String, dynamic>))
          .where((p) => !p.isArchived && !widget.excludeIds.contains(p.id))
          .toList();
      final total = data['total'] as int? ?? rows.length;
      setState(() {
        _items = reset ? rows : [..._items, ...rows];
        _page = targetPage;
        _pages = data['pages'] as int? ??
            math.max(1, (total / kPurchasePickerPageSize).ceil());
        _total = total;
        _loading = false;
        _loadingMore = false;
      });
    } on DioException catch (e) {
      if (requestId != _requestId || !mounted) return;
      setState(() {
        _loading = false;
        _loadingMore = false;
        final licenseKey = licenseErrorKeyFrom(e);
        _error = licenseKey != null
            ? AppStrings.t(licenseKey, _loc)
            : isConnectionError(e)
                ? AppStrings.t('network_error_retry', _loc)
                : (backendErrorMessage(e) ??
                    AppStrings.t('api_error_retry', _loc));
      });
    }
  }

  void _toggle(ProductModel product, bool? value) {
    setState(() {
      if (value ?? false) {
        _selected[product.id] = product;
      } else {
        _selected.remove(product.id);
      }
    });
  }

  /// True only when EVERY currently loaded result is selected.
  bool get _allLoadedSelected =>
      _items.isNotEmpty && _items.every((p) => _selected.containsKey(p.id));

  /// Select/clear only the rows currently in the list.
  void _toggleAllLoaded() {
    setState(() {
      if (_allLoadedSelected) {
        for (final product in _items) {
          _selected.remove(product.id);
        }
      } else {
        for (final product in _items) {
          _selected[product.id] = product;
        }
      }
    });
  }

  /// Ask the server for every product matching the active filter and add
  /// all of them to the selection, including rows never loaded here.
  Future<void> _selectAllMatching() async {
    if (_selectingAllMatching) return;
    setState(() {
      _selectingAllMatching = true;
      _error = null;
    });
    final dio = ref.read(apiClientProvider).dio;
    try {
      final response = await dio.get(
        '/api/v1/products/select-all',
        queryParameters: _filterParams(),
      );
      if (!mounted) return;
      final data = response.data as Map<String, dynamic>? ?? const {};
      final rows = (data['items'] as List<dynamic>? ?? const [])
          .map((e) => ProductModel.fromJson(e as Map<String, dynamic>))
          .where((p) => !p.isArchived && !widget.excludeIds.contains(p.id));
      setState(() {
        for (final product in rows) {
          _selected[product.id] = product;
        }
        _selectingAllMatching = false;
      });
    } on DioException catch (e) {
      if (!mounted) return;
      setState(() {
        _selectingAllMatching = false;
        final licenseKey = licenseErrorKeyFrom(e);
        _error = licenseKey != null
            ? AppStrings.t(licenseKey, _loc)
            : isConnectionError(e)
                ? AppStrings.t('network_error_retry', _loc)
                : (backendErrorMessage(e) ??
                    AppStrings.t('api_error_retry', _loc));
      });
    }
  }

  void _clearSelection() {
    setState(_selected.clear);
  }

  @override
  Widget build(BuildContext context) {
    final loc = Localizations.localeOf(context).languageCode;
    final theme = Theme.of(context);
    final listHeight = math.min(
      300.0,
      math.max(190.0, MediaQuery.sizeOf(context).height - 440),
    );
    final hasMore = _page < _pages;

    return AlertDialog(
      key: const Key('purchase-product-multi-picker'),
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
      title: Text(AppStrings.t('bulk_purchase_add_products', loc)),
      content: SizedBox(
        width: 560,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const Key('purchase-product-multi-picker-search'),
              controller: _search,
              autofocus: true,
              decoration: InputDecoration(
                hintText: AppStrings.t('search_products', loc),
                prefixIcon: const Icon(Icons.search, size: 20),
                isDense: true,
              ),
              onChanged: _onChanged,
            ),
            const SizedBox(height: 8),
            PurchaseCategoryFilter(
              value: _categoryId,
              onChanged: _onCategoryChanged,
              testKey: 'purchase-product-multi-picker-category',
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                Checkbox(
                  key: const Key('purchase-product-multi-picker-select-all'),
                  value: _allLoadedSelected,
                  visualDensity: VisualDensity.compact,
                  onChanged: (_loading || _items.isEmpty)
                      ? null
                      : (_) => _toggleAllLoaded(),
                ),
                Expanded(
                  child: Text(
                    AppStrings.t('bulk_purchase_select_all', loc),
                    style: theme.textTheme.bodyMedium,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton(
                  key: const Key('purchase-product-multi-picker-select-matching'),
                  onPressed: _loading || _selectingAllMatching
                      ? null
                      : _selectAllMatching,
                  child: _selectingAllMatching
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text('($_total)'),
                ),
                Text(
                  '${_selected.length}',
                  key: const Key('purchase-product-multi-picker-count'),
                  style: theme.textTheme.bodySmall,
                ),
                if (_selected.isNotEmpty)
                  IconButton(
                    key: const Key('purchase-product-multi-picker-clear'),
                    tooltip: AppStrings.t('bulk_purchase_clear_selection', loc),
                    visualDensity: VisualDensity.compact,
                    iconSize: 18,
                    onPressed: _clearSelection,
                    icon: const Icon(Icons.clear_all),
                  ),
              ],
            ),
            Text(
              '${_items.length} / $_total '
              '${AppStrings.t('bulk_purchase_products_loaded', loc)}'
              ' · ${_selected.length} '
              '${AppStrings.t('bulk_purchase_selected_across', loc)}',
              key: const Key('purchase-product-multi-picker-scope'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.hintColor,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 4),
            SizedBox(
              height: listHeight,
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null
                      ? Text(
                          _error!,
                          key: const Key('purchase-product-multi-picker-error'),
                          style: TextStyle(color: theme.colorScheme.error),
                        )
                      : _items.isEmpty
                          ? Text(
                              AppStrings.t('no_products_found', loc),
                              key: const Key(
                                'purchase-product-multi-picker-empty',
                              ),
                            )
                          : ListView.builder(
                              key: const Key(
                                'purchase-product-multi-picker-list',
                              ),
                              itemCount: _items.length + (hasMore ? 1 : 0),
                              itemBuilder: (context, index) {
                                if (index == _items.length) {
                                  return TextButton.icon(
                                    key: const Key(
                                      'purchase-product-multi-picker-load-more',
                                    ),
                                    onPressed: _loadingMore
                                        ? null
                                        : () => _load(reset: false),
                                    icon: _loadingMore
                                        ? const SizedBox(
                                            width: 16,
                                            height: 16,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                            ),
                                          )
                                        : const Icon(
                                            Icons.expand_more,
                                            size: 18,
                                          ),
                                    label: Text(
                                      AppStrings.t('load_more', loc),
                                    ),
                                  );
                                }
                                final p = _items[index];
                                final checked = _selected.containsKey(p.id);
                                return CheckboxListTile(
                                  key: Key(
                                    'purchase-product-multi-option-${p.id}',
                                  ),
                                  dense: true,
                                  value: checked,
                                  controlAffinity:
                                      ListTileControlAffinity.leading,
                                  title: Text(p.name),
                                  subtitle: Text(
                                    [
                                      if (p.sku != null && p.sku!.isNotEmpty)
                                        p.sku!,
                                      '${AppStrings.t('stock_quantity', loc)}: '
                                          '${p.quantity}',
                                    ].join(' · '),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  secondary: Text(
                                    p.cost,
                                    style: theme.textTheme.titleSmall
                                        ?.copyWith(
                                      color: theme.colorScheme.primary,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  onChanged: (value) => _toggle(p, value),
                                );
                              },
                            ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const Key('purchase-product-multi-picker-cancel'),
          onPressed: () => Navigator.pop(context),
          child: Text(AppStrings.t('cancel', loc)),
        ),
        ElevatedButton(
          key: const Key('purchase-product-multi-picker-confirm'),
          onPressed: _selected.isEmpty
              ? null
              : () => Navigator.pop(context, _selected.values.toList()),
          child: Text(
            '${AppStrings.t('confirm', loc)} (${_selected.length})',
          ),
        ),
      ],
    );
  }
}
