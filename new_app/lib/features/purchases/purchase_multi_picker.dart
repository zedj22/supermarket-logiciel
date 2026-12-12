// Multi-select product picker for the bulk purchase dialog.
//
// The picker is server-paginated (50 rows per page) and can either add the
// CURRENTLY LOADED rows or EVERY product matching the active search/category
// filter. Selected products live in a map keyed by id, so they survive
// scrolling, loading more rows, searches and category changes. The count on
// screen is the real selection count, never the loaded-row count.
//
// Products already staged on the invoice are excluded SERVER-side through
// `exclude_ids`: the picker never receives them, so the page window, the `
// total` it reports and "select all matching" all describe the eligible
// products only. Filtering them out in Flutter after a page had been cut
// would leave empty pages and would skip rows whenever an excluded product
// sat between two pages — that was the reason a second picker session could
// not reach the remaining products.
//
// The staged ids travel in a POST BODY (`/products/available`), not in the
// query string: the purchase draft lives only in this app until the document
// is saved, so there is no server-side draft to read the lines from, and a
// URL cannot carry a draft of several thousand products. The backend has no
// list limit on the body and chunks the `NOT IN` in SQL.
//
// The two select-all actions are deliberately separate:
//   * the header checkbox adds/removes only the loaded rows;
//   * "Select all matching" asks the server for the whole filtered set and
//     adds it, including rows that were never loaded in Flutter.
// Both are labelled explicitly (with the matching count on the second), so
// "select all" can never be mistaken for "the 50 rows on screen".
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

/// Eligible-catalogue endpoint. A POST body carries the draft's rejected
/// ids with no length limit (see the header note).
const String kPurchasePickerAvailablePath = '/api/v1/products/available';
const String kPurchasePickerSelectAllPath = '/api/v1/products/select-all';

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

  /// Products already on the invoice. No cap: the backend has none either
  /// on this path, and a silent truncation would re-offer staged products.
  List<String> get _excludeIds => widget.excludeIds.toList(growable: false);

  Map<String, dynamic> _filterBody() => {
        if (_search.text.trim().isNotEmpty) 'search': _search.text.trim(),
        if (_categoryId != null) 'category_id': _categoryId,
        'exclude_ids': _excludeIds,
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
      // ONE endpoint for every page and every filter, so page 1 and page N
      // are cut from the same (name-ordered) eligible set — mixing a
      // bounded-search first page with a catalog second page is what made
      // paging repeat and skip rows.
      final response = await dio.post(
        kPurchasePickerAvailablePath,
        data: {
          ..._filterBody(),
          'page': targetPage,
          'page_size': kPurchasePickerPageSize,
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
      final response = await dio.post(
        kPurchasePickerSelectAllPath,
        data: _filterBody(),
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
                    AppStrings.t('bulk_purchase_select_loaded', loc),
                    style: theme.textTheme.bodyMedium,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                // Explicit: every eligible product matching the filter,
                // including the pages that were never loaded here. Flexible +
                // ellipsis keeps the long labels of every language inside
                // the dialog instead of overflowing the row.
                Flexible(
                  child: TextButton(
                    key: const Key(
                      'purchase-product-multi-picker-select-matching',
                    ),
                    onPressed: _loading || _selectingAllMatching
                        ? null
                        : _selectAllMatching,
                    child: _selectingAllMatching
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(
                            '${AppStrings.t('bulk_purchase_select_all_matching', loc)}'
                            ' ($_total)',
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                          ),
                  ),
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
