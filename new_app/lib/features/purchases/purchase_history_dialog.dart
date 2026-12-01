// Read-only purchase history of ONE product (§ purchase line intelligence).
//
// Opens from the Add Purchase Line dialog without leaving the invoice
// workflow: the operator compares past purchases (date, supplier, invoice,
// quantity, unit cost, line total, recorded selling price) and closes back
// into the line editor.
//
// Rules:
// - only RECEIVED documents exist here (the server excludes drafts and
//   cancelled invoices), newest first;
// - supplier name / invoice number are the document snapshots, so an
//   archived or renamed supplier still reads as it did at purchase time;
// - totally READ-ONLY: no control in this dialog writes anything;
// - server-side pagination, so a long history never loads at once.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/numeric_text.dart';
import '../../core/responsive/responsive.dart';
import '../../core/dialog_keyboard.dart';
import '../../core/strings.dart';
import '../../l10n/locale_provider.dart';
import '../auth/auth_provider.dart';
import 'purchase_models.dart';

/// Opens the read-only history for [productId].
Future<void> showPurchaseHistoryDialog(
  BuildContext context, {
  required String productId,
  required String productName,
  String? variantId,
  String? variantName,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => PurchaseHistoryDialog(
      productId: productId,
      productName: productName,
      variantId: variantId,
      variantName: variantName,
    ),
  );
}

class PurchaseHistoryDialog extends ConsumerStatefulWidget {
  final String productId;
  final String productName;

  /// Optional variant scope: the history of the SELECTED variant when the
  /// line editor has one, the whole product otherwise.
  final String? variantId;
  final String? variantName;

  const PurchaseHistoryDialog({
    super.key,
    required this.productId,
    required this.productName,
    this.variantId,
    this.variantName,
  });

  @override
  ConsumerState<PurchaseHistoryDialog> createState() =>
      _PurchaseHistoryDialogState();
}

class _PurchaseHistoryDialogState
    extends ConsumerState<PurchaseHistoryDialog> {
  static const int _pageSize = 25;

  List<PurchaseHistoryEntry> _items = const [];
  int _page = 1;
  int _pages = 1;
  int _total = 0;
  bool _loading = true;
  String? _error;

  /// Guards against an older page response overwriting a newer one.
  int _requestId = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final requestId = ++_requestId;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final dio = ref.read(apiClientProvider).dio;
      final response = await dio.get(
        '/api/v1/purchases/history',
        queryParameters: {
          'product_id': widget.productId,
          if (widget.variantId != null) 'variant_id': widget.variantId,
          'page': _page,
          'page_size': _pageSize,
        },
      );
      if (!mounted || requestId != _requestId) return;
      final intel = PurchaseProductIntel.fromJson(
        response.data as Map<String, dynamic>? ?? const {},
      );
      setState(() {
        _items = intel.items;
        _total = intel.total;
        _pages = intel.pages < 1 ? 1 : intel.pages;
        _loading = false;
      });
    } on DioException catch (_) {
      if (!mounted || requestId != _requestId) return;
      setState(() {
        _loading = false;
        _error = AppStrings.t('api_error_retry', _loc);
      });
    }
  }

  String get _loc => ref.read(localeProvider).flutterLocale.languageCode;

  void _goTo(int page) {
    if (page < 1 || page > _pages || page == _page) return;
    setState(() => _page = page);
    _load();
  }

  String _date(DateTime? value) {
    if (value == null) return '—';
    final local = value.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(local.day)}/${two(local.month)}/${local.year}';
  }

  @override
  Widget build(BuildContext context) {
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final theme = Theme.of(context);

    return AlertDialog(
      key: const Key('purchase-history-dialog'),
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            AppStrings.t('purchase_history', loc),
            key: const Key('purchase-history-title'),
          ),
          const SizedBox(height: 2),
          Text(
            widget.variantName == null || widget.variantName!.isEmpty
                ? widget.productName
                : '${widget.productName} · ${widget.variantName}',
            key: const Key('purchase-history-product'),
            style: theme.textTheme.bodyMedium,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
      content: DialogKeyboardScope(
        // Read-only dialog: Enter and Escape both close it.
        onPrimaryAction: () => Navigator.pop(context),
        child: ResponsiveDialogBody(
        maxWidth: 820,
        preferredHeight: 440,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              AppStrings.t('purchase_history_readonly', loc),
              key: const Key('purchase-history-readonly'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.hintColor,
              ),
            ),
            const SizedBox(height: 8),
            Expanded(child: _buildBody(loc, theme)),
            const SizedBox(height: 8),
            _buildPager(loc, theme),
          ],
        ),
      ),
      ),
      actions: [
        TextButton(
          key: const Key('purchase-history-close'),
          onPressed: () => Navigator.pop(context),
          child: Text(AppStrings.t('close', loc)),
        ),
      ],
    );
  }

  Widget _buildBody(String loc, ThemeData theme) {
    if (_loading) {
      return const Center(
        key: Key('purchase-history-loading'),
        child: LinearProgressIndicator(),
      );
    }
    if (_error != null) {
      return Center(
        key: const Key('purchase-history-error'),
        child: Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
      );
    }
    if (_items.isEmpty) {
      return Center(
        key: const Key('purchase-history-empty'),
        child: Text(AppStrings.t('purchase_history_empty', loc)),
      );
    }
    // Horizontal scroll + vertical list: wide enough for every column on a
    // laptop, still readable on a narrow window.
    return Scrollbar(
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SingleChildScrollView(
          key: const Key('purchase-history-scroll'),
          child: DataTable(
            key: const Key('purchase-history-table'),
            columnSpacing: 18,
            horizontalMargin: 8,
            headingRowHeight: 40,
            dataRowMinHeight: 36,
            dataRowMaxHeight: 44,
            columns: [
              DataColumn(label: Text(AppStrings.t('purchase_date', loc))),
              DataColumn(label: Text(AppStrings.t('last_purchase_supplier', loc))),
              DataColumn(label: Text(AppStrings.t('invoice_number', loc))),
              DataColumn(
                label: Text(AppStrings.t('quantity', loc)),
                numeric: true,
              ),
              DataColumn(label: Text(AppStrings.t('purchase_unit', loc))),
              DataColumn(
                label: Text(AppStrings.t('unit_cost', loc)),
                numeric: true,
              ),
              DataColumn(
                label: Text(AppStrings.t('base_unit_cost', loc)),
                numeric: true,
              ),
              DataColumn(
                label: Text(AppStrings.t('total', loc)),
                numeric: true,
              ),
              DataColumn(
                label: Text(AppStrings.t('recorded_selling_price', loc)),
                numeric: true,
              ),
              // Same flag the invoice carries: a line can be recorded on the
              // document without having posted any stock movement.
              DataColumn(
                label: Text(
                  AppStrings.t('purchase_history_affects_inventory', loc),
                ),
              ),
              DataColumn(label: Text(AppStrings.t('status', loc))),
            ],
            rows: [
              for (final entry in _items)
                DataRow(
                  key: ValueKey('purchase-history-row-${entry.lineId}'),
                  cells: [
                    DataCell(Text(_date(entry.purchaseDate))),
                    DataCell(
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 170),
                        child: Text(
                          entry.supplierName ??
                              AppStrings.t('no_supplier', loc),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    DataCell(
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 210),
                        child: Text(
                          entry.invoiceNumber,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    DataCell(Text(entry.quantityLabel)),
                    DataCell(
                      Text(
                        entry.purchaseUnitName == null ||
                                entry.purchaseUnitName!.isEmpty
                            ? AppStrings.unitLabel(entry.productUnit, loc)
                            : AppStrings.unitLabel(entry.purchaseUnitName, loc),
                      ),
                    ),
                    DataCell(numericText(formatMoney(entry.unitCost))),
                    // Only a genuine conversion is shown: a line already in
                    // base units repeats its own cost, so it gets a dash.
                    DataCell(
                      numericText(
                        entry.isPackageLine
                            ? formatMoney(entry.baseUnitEquivalent!)
                            : '—',
                      ),
                    ),
                    DataCell(numericText(formatMoney(entry.lineTotal))),
                    // NEVER invented: pre-column rows have no recorded
                    // selling price and show a dash.
                    DataCell(
                      Text(
                        entry.sellingPrice == null
                            ? '—'
                            : formatMoney(entry.sellingPrice!),
                      ),
                    ),
                    DataCell(
                      Text(
                        AppStrings.t(
                          entry.affectsInventory ? 'yes' : 'no',
                          loc,
                        ),
                      ),
                    ),
                    DataCell(
                      Text(
                        AppStrings.t(
                          _statusKey(entry.status),
                          loc,
                        ),
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }

  static String _statusKey(String status) {
    switch (status) {
      case 'received':
        return 'purchase_status_received';
      case 'cancelled':
        return 'purchase_status_cancelled';
      default:
        return 'purchase_status_draft';
    }
  }

  Widget _buildPager(String loc, ThemeData theme) {
    if (_items.isEmpty) return const SizedBox.shrink();
    final compact = AppBreakpoints.isCompactHeight(context);
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        Text(
          '${AppStrings.t('total', loc)}: $_total',
          style: theme.textTheme.bodySmall,
        ),
        const Spacer(),
        IconButton(
          key: const Key('purchase-history-prev'),
          tooltip: AppStrings.t('previous', loc),
          iconSize: compact ? 18 : 20,
          visualDensity: VisualDensity.compact,
          onPressed: _page > 1 ? () => _goTo(_page - 1) : null,
          icon: const Icon(Icons.chevron_left),
        ),
        Text(
          '$_page / $_pages',
          key: const Key('purchase-history-page'),
          style: theme.textTheme.bodySmall,
        ),
        IconButton(
          key: const Key('purchase-history-next'),
          tooltip: AppStrings.t('next', loc),
          iconSize: compact ? 18 : 20,
          visualDensity: VisualDensity.compact,
          onPressed: _page < _pages ? () => _goTo(_page + 1) : null,
          icon: const Icon(Icons.chevron_right),
        ),
      ],
    );
  }
}
