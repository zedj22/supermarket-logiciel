// Multi-select product picker for the bulk purchase dialog.
//
// Same self-contained pattern as the single `PurchaseProductPicker`
// (locally owned dio calls, debounced server search, stale-response
// guarding) — but the dialog returns a LIST of products and keeps the
// selection in the order the operator picked them. The caller passes the
// ids already on the invoice so the same product cannot be staged twice.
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
  String? _error;

  /// Selected category id; `null` = All products.
  String? _categoryId;

  /// Selection in pick order (`LinkedHashMap` insertion order) so the
  /// staged invoice keeps the operator's sequence.
  final Map<String, ProductModel> _selected = {};

  @override
  void initState() {
    super.initState();
    _load('');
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
    _debounce = Timer(kPurchaseMultiPickerDebounce, () => _load(value));
  }

  /// Category change reloads the visible rows only. [_selected] is left
  /// untouched, so products picked under a previous category stay staged
  /// (and the caller's already-entered quantities are never rebuilt).
  void _onCategoryChanged(String? value) {
    if (value == _categoryId) return;
    setState(() => _categoryId = value);
    _debounce?.cancel();
    _load(_search.text);
  }

  Future<void> _load(String query) async {
    final requestId = ++_requestId;
    setState(() {
      _loading = true;
      _error = null;
    });
    final dio = ref.read(apiClientProvider).dio;
    final trimmed = query.trim();
    try {
      // All products keep the bounded picker search it has always used. A
      // selected category is filtered SERVER-side through the catalog
      // endpoint, which accepts `search` + `category_id` together — so the
      // search never leaves the category or the 40-row bounded-search cap.
      final response = _categoryId == null
          ? await dio.get(
              '/api/v1/products/search',
              queryParameters: {
                if (trimmed.isNotEmpty) 'q': trimmed,
                'limit': 40,
              },
            )
          : await dio.get(
              '/api/v1/products',
              queryParameters: {
                'page': 1,
                'page_size': 40,
                'status': 'active',
                'sort_by': 'name',
                'sort_order': 'asc',
                if (trimmed.isNotEmpty) 'search': trimmed,
                'category_id': _categoryId,
              },
            );
      if (requestId != _requestId || !mounted) return;
      final data = response.data as Map<String, dynamic>? ?? const {};
      setState(() {
        _items = (data['items'] as List<dynamic>? ?? const [])
            .map((e) => ProductModel.fromJson(e as Map<String, dynamic>))
            .where((p) => !p.isArchived && !widget.excludeIds.contains(p.id))
            .toList();
        _loading = false;
      });
    } on DioException catch (e) {
      if (requestId != _requestId || !mounted) return;
      setState(() {
        _loading = false;
        final licenseKey = licenseErrorKeyFrom(e);
        _error = licenseKey != null
            ? AppStrings.t(licenseKey, _loc)
            : isConnectionError(e)
            ? AppStrings.t('network_error_retry', _loc)
            : (backendErrorMessage(e) ?? AppStrings.t('api_error_retry', _loc));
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

  /// True only when EVERY currently loaded result is selected. Mixed and
  /// empty selections both read as unchecked.
  bool get _allLoadedSelected =>
      _items.isNotEmpty && _items.every((p) => _selected.containsKey(p.id));

  /// Select All is scoped to the CURRENTLY LOADED result page — the rows
  /// the operator can actually see for the active search (the endpoint is
  /// asked for `limit: 40`, so at most 40 rows exist here). It never reaches
  /// products that were not loaded: the dialog does not paginate, and the
  /// scope hint under the control states the loaded count. Archived rows and
  /// products already staged on the invoice are filtered out before they
  /// reach [_items], so Select All can neither duplicate a staged line nor
  /// select a product that is not on screen.
  ///
  /// Deselecting a single row afterwards unchecks the box (derived state),
  /// and previously selected products from other searches are untouched:
  /// only ids in [_items] are added or removed.
  void _toggleAllLoaded() {
    setState(() {
      if (_allLoadedSelected) {
        for (final product in _items) {
          _selected.remove(product.id);
        }
      } else {
        // Insertion order is the operator's pick order; Select All appends
        // the visible rows in display order.
        for (final product in _items) {
          _selected[product.id] = product;
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final loc = Localizations.localeOf(context).languageCode;
    final theme = Theme.of(context);
    // The Select All row and its scope hint sit above the list; the cap
    // leaves room for them (and for the title/actions) on a 720-high
    // laptop window instead of pushing the dialog off the screen.
    final listHeight = math.min(
      320.0,
      math.max(160.0, MediaQuery.sizeOf(context).height - 390),
    );

    return AlertDialog(
      key: const Key('purchase-product-multi-picker'),
      title: Text(AppStrings.t('bulk_purchase_add_products', loc)),
      content: SizedBox(
        width: 520,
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
                Text(
                  '${_selected.length}',
                  key: const Key('purchase-product-multi-picker-count'),
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
            Text(
              '${AppStrings.t('bulk_purchase_select_all_scope', loc)}'
              ' (${_items.length})',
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
                      key: const Key('purchase-product-multi-picker-empty'),
                    )
                  : ListView.builder(
                      key: const Key('purchase-product-multi-picker-list'),
                      itemCount: _items.length,
                      itemBuilder: (context, index) {
                        final p = _items[index];
                        final checked = _selected.containsKey(p.id);
                        return CheckboxListTile(
                          key: Key('purchase-product-multi-option-${p.id}'),
                          dense: true,
                          value: checked,
                          controlAffinity: ListTileControlAffinity.leading,
                          title: Text(p.name),
                          subtitle: Text(
                            [
                              if (p.sku != null && p.sku!.isNotEmpty) p.sku!,
                              '${AppStrings.t('stock_quantity', loc)}: '
                                  '${p.quantity}',
                            ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          secondary: Text(
                            p.cost,
                            style: theme.textTheme.titleSmall?.copyWith(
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
          child: Text(AppStrings.t('confirm', loc)),
        ),
      ],
    );
  }
}
