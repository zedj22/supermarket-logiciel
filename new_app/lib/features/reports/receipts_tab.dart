// Reports → Sales Receipts tab.
//
// Uses the shared report date filter (Today / Yesterday / This month /
// Last month / Custom) and a debounced server-side search. Every matching
// receipt is reachable through server pagination ("Load more" + scroll
// near the end); the total matching count is shown. Rows show the
// customer-safe transaction facts plus admin-only profit/margin.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/numeric_text.dart';
import '../../core/strings.dart';
import '../../core/widgets/h_scroll_view.dart';
import '../../l10n/locale_provider.dart';
import '../auth/permission_helpers.dart';
import '../clients/customer_models.dart';
import 'receipt_detail_dialog.dart';
import 'report_models.dart';
import 'report_tones.dart';
import 'report_widgets.dart';
import 'reports_providers.dart';

class ReceiptsTab extends ConsumerStatefulWidget {
  const ReceiptsTab({super.key});

  @override
  ConsumerState<ReceiptsTab> createState() => _ReceiptsTabState();
}

class _ReceiptsTabState extends ConsumerState<ReceiptsTab>
    with AutomaticKeepAliveClientMixin {
  final TextEditingController _search = TextEditingController();
  final ScrollController _scroll = ScrollController();

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    Future.microtask(() {
      if (!mounted) return;
      ref.read(receiptsProvider.notifier).load();
    });
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    if (position.pixels >= position.maxScrollExtent - 240) {
      ref.read(receiptsProvider.notifier).loadMore();
    }
  }

  String _methodLabel(String method, String loc) {
    final key = 'label_$method';
    final value = AppStrings.t(key, loc);
    return value == key ? method : value;
  }

  String _statusLabel(String status, String loc) {
    final key = 'status_$status';
    final value = AppStrings.t(key, loc);
    return value == key ? status : value;
  }

  String _paymentStatusLabel(String status, String loc) {
    switch (status) {
      case 'paid':
        return AppStrings.t('receipt_payment_paid', loc);
      case 'partial':
        return AppStrings.t('receipt_payment_partial', loc);
      case 'credit':
        return AppStrings.t('receipt_payment_credit', loc);
      default:
        return status;
    }
  }

  String _qty(String raw) =>
      (double.tryParse(raw) ?? 0) == 0 ? '0' : formatMoney(raw);

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final theme = Theme.of(context);
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final state = ref.watch(receiptsProvider);
    final controller = ref.read(receiptsProvider.notifier);
    final canSeeProfit = ref.watch(hasPermissionProvider('report_financial'));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        HScrollView(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 340,
                child: TextField(
                  key: const Key('receipts-search'),
                  controller: _search,
                  decoration: InputDecoration(
                    labelText: AppStrings.t('search', loc),
                    hintText: AppStrings.t('receipt_search_hint', loc),
                    isDense: true,
                    border: const OutlineInputBorder(),
                    prefixIcon: const Icon(Icons.search, size: 20),
                    suffixIcon: _search.text.isEmpty
                        ? null
                        : IconButton(
                            key: const Key('receipts-search-clear'),
                            tooltip: AppStrings.t('clear', loc),
                            icon: const Icon(Icons.clear, size: 18),
                            onPressed: () {
                              _search.clear();
                              setState(() {});
                              controller.clearQuery();
                            },
                          ),
                  ),
                  onChanged: (value) {
                    setState(() {});
                    controller.setQuery(value);
                  },
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 190,
                child: DropdownButtonFormField<String>(
                  key: ValueKey<String>('receipts-sort-${state.sort}'),
                  initialValue: state.sort,
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: AppStrings.t('sort', loc),
                    isDense: true,
                    border: const OutlineInputBorder(),
                  ),
                  items: [
                    for (final sort in kReceiptsSorts)
                      DropdownMenuItem<String>(
                        value: sort,
                        child: Text(
                          AppStrings.t(receiptSortKey(sort), loc),
                          key: Key('receipts-sort-item-$sort'),
                        ),
                      ),
                  ],
                  onChanged: (value) {
                    if (value != null) controller.setSort(value);
                  },
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                key: const Key('receipts-refresh'),
                tooltip: AppStrings.t('refresh', loc),
                onPressed: state.loading ? null : controller.refresh,
                icon: const Icon(Icons.refresh, size: 20),
              ),
            ],
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: Text(
                AppStrings.t('receipt_results_count', loc)
                    .replaceAll('{count}', bidiIsolateLtr('${state.total}')),
                key: const Key('receipts-total'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.outline,
                ),
              ),
            ),
            if (state.loading && state.items.isNotEmpty)
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Expanded(child: _buildBody(theme, loc, state, controller, canSeeProfit)),
      ],
    );
  }

  Widget _buildBody(
    ThemeData theme,
    String loc,
    ReceiptsState state,
    ReceiptsController controller,
    bool canSeeProfit,
  ) {
    if (state.loading && state.items.isEmpty) {
      return Center(
        key: const Key('report-loading'),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const CircularProgressIndicator(key: Key('report-spinner')),
            const SizedBox(height: 12),
            Text(AppStrings.t('state_loading', loc)),
          ],
        ),
      );
    }
    if (state.error != null && state.items.isEmpty) {
      return Center(
        key: const Key('report-error'),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              state.error!,
              key: const Key('receipts-error'),
              style: TextStyle(color: theme.colorScheme.error),
            ),
            const SizedBox(height: 8),
            TextButton(
              key: const Key('receipts-retry'),
              onPressed: controller.load,
              child: Text(AppStrings.t('retry', loc)),
            ),
          ],
        ),
      );
    }
    if (state.items.isEmpty) {
      final key = state.query.isNotEmpty ? 'receipt_empty_search' : 'receipt_empty';
      return Center(
        key: const Key('receipts-empty'),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.receipt_long_outlined,
              size: 36,
              color: theme.colorScheme.outline,
            ),
            const SizedBox(height: 10),
            Text(
              AppStrings.t(key, loc),
              key: const Key('receipts-empty-text'),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.hintColor,
              ),
            ),
          ],
        ),
      );
    }

    final items = state.items;
    return ListView.builder(
      key: const Key('receipts-list'),
      controller: _scroll,
      padding: const EdgeInsets.only(top: 4, bottom: 24),
      itemCount: items.length + 1,
      itemBuilder: (context, index) {
        if (index == items.length) {
          return _footer(theme, loc, state, controller);
        }
        return _receiptCard(theme, loc, items[index], canSeeProfit);
      },
    );
  }

  Widget _footer(
    ThemeData theme,
    String loc,
    ReceiptsState state,
    ReceiptsController controller,
  ) {
    if (state.loadingMore) {
      return Padding(
        key: const Key('receipts-loading-more'),
        padding: const EdgeInsets.all(16),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 10),
            Text(AppStrings.t('receipt_loading_more', loc)),
          ],
        ),
      );
    }
    if (state.error != null) {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          key: const Key('receipts-load-more-error'),
          children: [
            Text(
              state.error!,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.error),
            ),
            TextButton(
              key: const Key('receipts-load-more-retry'),
              onPressed: state.hasMore ? controller.loadMore : controller.load,
              child: Text(AppStrings.t('retry', loc)),
            ),
          ],
        ),
      );
    }
    if (state.hasMore) {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Center(
          child: OutlinedButton(
            key: const Key('receipts-load-more'),
            onPressed: controller.loadMore,
            child: Text(AppStrings.t('receipt_load_more', loc)),
          ),
        ),
      );
    }
    return Padding(
      key: const Key('receipts-end'),
      padding: const EdgeInsets.all(14),
      child: Center(
        child: Text(
          AppStrings.t('receipt_end_of_results', loc),
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.outline,
          ),
        ),
      ),
    );
  }

  Widget _receiptCard(
    ThemeData theme,
    String loc,
    ReceiptRow row,
    bool canSeeProfit,
  ) {
    final customer = (row.customerName == null || row.customerName!.isEmpty)
        ? AppStrings.t('walk_in_customer', loc)
        : row.customerName!;
    final isVoid = row.status == 'void';
    final profitText = row.profitAvailable && row.grossProfit != null
        ? formatMoney(row.grossProfit!)
        : '—';
    final marginText = row.profitAvailable && row.marginPct != null
        ? '${formatMoney(row.marginPct!)}%'
        : '—';

    return Card(
      key: Key('receipt-row-${row.saleId}'),
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      color: theme.colorScheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: theme.colorScheme.outlineVariant),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => showReceiptDetailDialog(
          context,
          saleId: row.saleId,
          invoiceNumber: row.invoiceNumber,
        ),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          bidiIsolateLtr(row.invoiceNumber),
                          key: Key('receipt-row-invoice-${row.saleId}'),
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${bidiIsolateLtr(reportDateTimeLabel(row.saleDate))}'
                          ' · $customer',
                          key: Key('receipt-row-meta-${row.saleId}'),
                          style: theme.textTheme.bodySmall,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  numericText(
                    formatMoney(row.total),
                    key: Key('receipt-row-total-${row.saleId}'),
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  _chip(
                    theme,
                    _statusLabel(row.status, loc),
                    tone: isVoid
                        ? theme.colorScheme.error
                        : resolveReportTone(
                            ReportMetricTone.sales, theme),
                  ),
                  _chip(
                    theme,
                    _methodLabel(row.paymentMethod, loc),
                  ),
                  _chip(
                    theme,
                    _paymentStatusLabel(row.paymentStatus, loc),
                  ),
                  if (row.hasReturns)
                    _chip(
                      theme,
                      AppStrings.t('receipt_returns_indicator', loc),
                      tone: resolveReportTone(
                          ReportMetricTone.returnValue, theme),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 14,
                runSpacing: 4,
                children: [
                  _fact(
                    theme,
                    loc,
                    'receipt_col_products',
                    '${row.productCount}',
                    key: Key('receipt-row-products-${row.saleId}'),
                  ),
                  _fact(
                    theme,
                    loc,
                    'receipt_col_total_qty',
                    _qty(row.totalQuantity),
                    key: Key('receipt-row-qty-${row.saleId}'),
                  ),
                  if (canSeeProfit) ...[
                    _fact(
                      theme,
                      loc,
                      'receipt_col_profit',
                      profitText,
                      key: Key('receipt-row-profit-${row.saleId}'),
                      color: row.profitAvailable
                          ? resolveReportTone(ReportMetricTone.profit, theme)
                          : theme.colorScheme.outline,
                    ),
                    _fact(
                      theme,
                      loc,
                      'col_margin',
                      marginText,
                      key: Key('receipt-row-margin-${row.saleId}'),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _chip(ThemeData theme, String label, {Color? tone}) {
    final color = tone ?? theme.colorScheme.outline;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: color,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _fact(
    ThemeData theme,
    String loc,
    String labelKey,
    String value, {
    Key? key,
    Color? color,
  }) {
    return Text(
      '${AppStrings.t(labelKey, loc)}: ${bidiIsolateLtr(value)}',
      key: key,
      style: theme.textTheme.bodySmall?.copyWith(
        fontWeight: FontWeight.w600,
        color: color,
      ),
    );
  }
}
