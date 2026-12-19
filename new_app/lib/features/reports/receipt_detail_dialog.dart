// Reports → Sales Receipts detail dialog.
//
// Loads GET /api/v1/reports/receipts/{id}: the frozen sale snapshots
// (header, lines, payments) plus internal cost/profit (report_financial).
// Printing calls the existing POS print pipeline with document_type
// "sale": the backend renders the same customer-safe receipt used at the
// point of sale, and never receives this admin detail object.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/numeric_text.dart';
import '../../core/responsive/responsive.dart';
import '../../core/strings.dart';
import '../../l10n/locale_provider.dart';
import '../auth/auth_provider.dart';
import '../auth/permission_helpers.dart';
import '../clients/customer_models.dart';
import '../pos/print_flow.dart';
import '../settings/settings_provider.dart';
import 'report_models.dart';
import 'report_widgets.dart';
import 'reports_error.dart';
import 'reports_providers.dart';

Future<void> showReceiptDetailDialog(
  BuildContext context, {
  required String saleId,
  String? invoiceNumber,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => ReceiptDetailDialog(
      saleId: saleId,
      invoiceNumber: invoiceNumber,
    ),
  );
}

class ReceiptDetailDialog extends ConsumerStatefulWidget {
  const ReceiptDetailDialog({
    super.key,
    required this.saleId,
    this.invoiceNumber,
  });

  final String saleId;
  final String? invoiceNumber;

  @override
  ConsumerState<ReceiptDetailDialog> createState() =>
      _ReceiptDetailDialogState();
}

class _ReceiptDetailDialogState extends ConsumerState<ReceiptDetailDialog> {
  ReceiptDetail? _detail;
  bool _loading = false;
  bool _printBusy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    Future.microtask(_load);
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final dio = ref.read(apiClientProvider).dio;
    try {
      final response = await dio.get(
        '$kReportsPath/receipts/${widget.saleId}',
      );
      final data = response.data as Map<String, dynamic>? ?? const {};
      final detail = ReceiptDetail.fromJson(data);
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _loading = false;
      });
    } on DioException catch (e) {
      final loc = ref.read(localeProvider).flutterLocale.languageCode;
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = reportsApiMessage(e, loc);
      });
    } catch (_) {
      final loc = ref.read(localeProvider).flutterLocale.languageCode;
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = AppStrings.t('api_error_retry', loc);
      });
    }
  }

  /// Customer-safe print: same POS pipeline (`document_type: "sale"`).
  /// The backend rebuilds the receipt from the sale row and strips every
  /// internal field — no admin detail object is passed to the template.
  Future<void> _print() async {
    if (_printBusy) return;
    setState(() => _printBusy = true);
    String initialPaper = '80mm';
    try {
      final store = await loadStoreSettingsOnce(ref);
      initialPaper = store?.defaultPaper ?? '80mm';
    } catch (_) {
      initialPaper = '80mm';
    }
    if (!mounted) return;
    setState(() => _printBusy = false);
    await showDocumentPrintFlow(
      context,
      documentType: 'sale',
      documentId: widget.saleId,
      initialPaper: initialPaper,
    );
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

  String _money(String raw) => formatMoney(raw);

  String _qty(String raw) {
    final value = double.tryParse(raw);
    if (value == null) return raw;
    if (value == 0) return '0';
    return formatMoney(raw);
  }

  Widget _infoRow(
    ThemeData theme,
    String label,
    String value, {
    Key? valueKey,
    Color? color,
    bool numeric = false,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            flex: 2,
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.outline,
              ),
            ),
          ),
          Expanded(
            flex: 3,
            child: Text(
              numeric ? bidiIsolateLtr(value) : value,
              key: valueKey,
              style: theme.textTheme.bodyMedium?.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }

  Widget _amountRow(
    ThemeData theme,
    String label,
    String value, {
    Key? key,
    bool emphasize = false,
    Color? color,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: emphasize ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
          numericText(
            value,
            key: key,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: emphasize ? FontWeight.w700 : FontWeight.w600,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(ThemeData theme, String loc, String key, IconData icon) {
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 6),
      child: Row(
        children: [
          Icon(icon, size: 18, color: theme.colorScheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              AppStrings.t(key, loc),
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(ThemeData theme, String loc, ReceiptDetail detail) {
    final totals = detail.totals;
    final canSeeProfit = ref.watch(hasPermissionProvider('report_financial'));
    final lineIsReturned = detail.returns.isNotEmpty;

    return ListView(
      key: const Key('receipt-detail-body'),
      children: [
        if (detail.status == 'void')
          Container(
            key: const Key('receipt-detail-void'),
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: theme.colorScheme.errorContainer,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              [
                AppStrings.t('status_void', loc),
                if (detail.voidReason != null && detail.voidReason!.isNotEmpty)
                  detail.voidReason!,
              ].join(' · '),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onErrorContainer,
              ),
            ),
          ),
        _infoRow(
          theme,
          AppStrings.t('status', loc),
          _statusLabel(detail.status, loc),
          valueKey: const Key('receipt-detail-status'),
        ),
        _infoRow(
          theme,
          AppStrings.t('col_date', loc),
          reportDateTimeLabel(detail.saleDate),
          valueKey: const Key('receipt-detail-date'),
          numeric: true,
        ),
        _infoRow(
          theme,
          AppStrings.t('customer', loc),
          (detail.customerName == null || detail.customerName!.isEmpty)
              ? AppStrings.t('walk_in_customer', loc)
              : detail.customerName!,
          valueKey: const Key('receipt-detail-customer'),
        ),
        if (detail.customerPhone != null && detail.customerPhone!.isNotEmpty)
          _infoRow(
            theme,
            AppStrings.t('phone', loc),
            detail.customerPhone!,
            valueKey: const Key('receipt-detail-phone'),
            numeric: true,
          ),
        if (detail.cashierName != null && detail.cashierName!.isNotEmpty)
          _infoRow(
            theme,
            AppStrings.t('receipt_cashier', loc),
            detail.cashierName!,
          ),
        _infoRow(
          theme,
          AppStrings.t('payment_method', loc),
          _methodLabel(detail.paymentMethod, loc),
        ),
        _infoRow(
          theme,
          AppStrings.t('receipt_payment_status', loc),
          _paymentStatusLabel(totals.paymentStatus, loc),
          valueKey: const Key('receipt-detail-payment-status'),
        ),
        if (detail.note != null && detail.note!.isNotEmpty)
          _infoRow(theme, AppStrings.t('receipt_notes', loc), detail.note!),

        _sectionTitle(theme, loc, 'receipt_lines', Icons.shopping_cart_outlined),
        for (var i = 0; i < detail.lines.length; i++)
          _lineCard(theme, loc, detail.lines[i], i, canSeeProfit,
              lineIsReturned: lineIsReturned),

        _sectionTitle(
            theme, loc, 'receipt_financial_summary', Icons.receipt_long_outlined),
        _amountRow(
          theme,
          AppStrings.t('subtotal', loc),
          _money(totals.subtotal),
          key: const Key('receipt-detail-subtotal'),
        ),
        if ((double.tryParse(totals.discount) ?? 0) != 0)
          _amountRow(
            theme,
            AppStrings.t('discount', loc),
            _money(totals.discount),
          ),
        _amountRow(
          theme,
          AppStrings.t('total', loc),
          _money(totals.total),
          key: const Key('receipt-detail-total'),
          emphasize: true,
        ),
        _amountRow(
          theme,
          AppStrings.t('amount_paid', loc),
          _money(totals.paid),
          key: const Key('receipt-detail-paid'),
        ),
        if ((double.tryParse(totals.changeAmount) ?? 0) != 0)
          _amountRow(
            theme,
            AppStrings.t('change', loc),
            _money(totals.changeAmount),
          ),
        if ((double.tryParse(totals.debt) ?? 0) != 0)
          _amountRow(
            theme,
            AppStrings.t('remaining', loc),
            _money(totals.debt),
            key: const Key('receipt-detail-debt'),
            color: theme.colorScheme.error,
          ),
        if (totals.returnsCount > 0)
          _amountRow(
            theme,
            AppStrings.t('kpi_returns_total', loc),
            _money(totals.returnsTotal),
            key: const Key('receipt-detail-returns-total'),
          ),

        if (detail.returns.isNotEmpty) ...[
          _sectionTitle(
              theme, loc, 'receipt_returns_section', Icons.undo_outlined),
          for (final ret in detail.returns)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      '${bidiIsolateLtr(ret.returnNumber)} · '
                      '${bidiIsolateLtr(reportDateTimeLabel(ret.returnDate))}',
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                  numericText(_money(ret.total),
                      style: theme.textTheme.bodySmall),
                ],
              ),
            ),
        ],

        if (detail.payments.isNotEmpty) ...[
          _sectionTitle(theme, loc, 'payment', Icons.payments_outlined),
          for (final payment in detail.payments)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    _methodLabel(payment.method, loc),
                    style: theme.textTheme.bodySmall,
                  ),
                  numericText(_money(payment.amount),
                      style: theme.textTheme.bodySmall),
                ],
              ),
            ),
        ],

        if (canSeeProfit) _profitSection(theme, loc, detail),

        const SizedBox(height: 12),
      ],
    );
  }

  Widget _lineCard(
    ThemeData theme,
    String loc,
    ReceiptLine line,
    int index,
    bool canSeeProfit, {
    required bool lineIsReturned,
  }) {
    final variant = line.variantName;
    final unitLabel = (line.sellingUnitName != null &&
            line.sellingUnitName!.isNotEmpty)
        ? line.sellingUnitName!
        : AppStrings.unitLabel(line.productUnit, loc);
    final returned = double.tryParse(line.returnedQuantity) ?? 0;
    return Card(
      key: Key('receipt-detail-line-$index'),
      margin: const EdgeInsets.only(bottom: 6),
      elevation: 0,
      color: theme.colorScheme.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.all(10),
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
                        line.productName,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (variant != null && variant.isNotEmpty)
                        Text(variant, style: theme.textTheme.bodySmall),
                      if ((line.productSku != null &&
                              line.productSku!.isNotEmpty) ||
                          (line.productBarcode != null &&
                              line.productBarcode!.isNotEmpty))
                        Text(
                          [
                            if (line.productSku != null &&
                                line.productSku!.isNotEmpty)
                              bidiIsolateLtr(line.productSku!),
                            if (line.productBarcode != null &&
                                line.productBarcode!.isNotEmpty)
                              bidiIsolateLtr(line.productBarcode!),
                          ].join(' · '),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.outline,
                          ),
                        ),
                    ],
                  ),
                ),
                numericText(
                  _money(line.lineTotal),
                  key: Key('receipt-detail-line-total-$index'),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '${bidiIsolateLtr('${_qty(line.quantity)} $unitLabel')} × '
              '${bidiIsolateLtr(_money(line.unitPrice))}',
              key: Key('receipt-detail-line-qty-$index'),
              style: theme.textTheme.bodySmall,
            ),
            if ((double.tryParse(line.lineDiscount) ?? 0) != 0)
              Text(
                '${AppStrings.t('discount', loc)}: '
                '${bidiIsolateLtr(_money(line.lineDiscount))}',
                style: theme.textTheme.bodySmall,
              ),
            if (returned > 0)
              Text(
                '${AppStrings.t('receipt_returned_qty', loc)}: '
                '${bidiIsolateLtr('${_qty(line.returnedQuantity)} $unitLabel')}'
                ' · ${bidiIsolateLtr(_money(line.returnedAmount))}',
                key: Key('receipt-detail-line-returned-$index'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.tertiary,
                ),
              ),
            if (canSeeProfit && line.kind != 'custom')
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '${AppStrings.t('unit_cost', loc)}: '
                  '${bidiIsolateLtr(_money(line.unitCost))} · '
                  '${AppStrings.t('receipt_line_profit', loc)}: '
                  '${bidiIsolateLtr(
                    line.lineGrossProfit == null
                        ? '—'
                        : _money(line.lineGrossProfit!),
                  )}',
                  key: Key('receipt-detail-line-profit-$index'),
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.outline,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _profitSection(ThemeData theme, String loc, ReceiptDetail detail) {
    final totals = detail.totals;
    final available = totals.profitAvailable;
    return Column(
      key: const Key('receipt-profit-section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionTitle(
          theme,
          loc,
          'receipt_profit_section',
          Icons.trending_up,
        ),
        if (!available)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text(
              AppStrings.t('receipt_profit_unavailable_void', loc),
              key: const Key('receipt-profit-void-note'),
              style: theme.textTheme.bodySmall,
            ),
          )
        else ...[
          _amountRow(
            theme,
            AppStrings.t('kpi_cogs', loc),
            totals.cogs == null ? '—' : _money(totals.cogs!),
            key: const Key('receipt-profit-cogs'),
          ),
          if ((double.tryParse(totals.returnsCost ?? '0') ?? 0) != 0)
            _amountRow(
              theme,
              AppStrings.t('kpi_returns_cost', loc),
              _money(totals.returnsCost!),
            ),
          _amountRow(
            theme,
            AppStrings.t('kpi_cogs_net', loc),
            totals.cogsNet == null ? '—' : _money(totals.cogsNet!),
          ),
          _amountRow(
            theme,
            AppStrings.t('receipt_net_revenue', loc),
            totals.netRevenue == null ? '—' : _money(totals.netRevenue!),
          ),
          _amountRow(
            theme,
            AppStrings.t('kpi_gross_profit', loc),
            totals.grossProfit == null ? '—' : _money(totals.grossProfit!),
            key: const Key('receipt-profit-gross'),
            emphasize: true,
          ),
          _amountRow(
            theme,
            AppStrings.t('col_margin', loc),
            totals.marginPct == null
                ? '—'
                : '${formatMoney(totals.marginPct!)}%',
            key: const Key('receipt-profit-margin'),
          ),
          if (totals.profitPartial)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                AppStrings.t('receipt_profit_partial', loc),
                key: const Key('receipt-profit-partial-note'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.outline,
                ),
              ),
            ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final detail = _detail;
    final invoiceNumber = detail?.invoiceNumber ?? widget.invoiceNumber;
    final title =
        invoiceNumber ?? AppStrings.t('receipt_detail_title', loc);

    return AlertDialog(
      key: const Key('receipt-detail-dialog'),
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            invoiceNumber != null ? bidiIsolateLtr(title) : title,
            key: const Key('receipt-detail-invoice'),
          ),
          Text(
            AppStrings.t('receipt_detail_title', loc),
            style: theme.textTheme.bodySmall,
          ),
        ],
      ),
      content: ResponsiveDialogBody(
        maxWidth: 760,
        preferredHeight: 560,
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _error!,
                          key: const Key('receipt-detail-error'),
                          style: TextStyle(color: theme.colorScheme.error),
                        ),
                        const SizedBox(height: 8),
                        TextButton(
                          key: const Key('receipt-detail-retry'),
                          onPressed: _load,
                          child: Text(AppStrings.t('retry', loc)),
                        ),
                      ],
                    ),
                  )
                : detail == null
                    ? Center(child: Text(AppStrings.t('api_error_retry', loc)))
                    : _buildBody(theme, loc, detail),
      ),
      actions: [
        TextButton(
          key: const Key('receipt-detail-close'),
          onPressed: () => Navigator.pop(context),
          child: Text(AppStrings.t('close', loc)),
        ),
        OutlinedButton.icon(
          key: const Key('receipt-detail-refresh'),
          onPressed: _loading ? null : _load,
          icon: const Icon(Icons.refresh, size: 18),
          label: Text(AppStrings.t('refresh', loc)),
        ),
        ElevatedButton.icon(
          key: const Key('receipt-print'),
          onPressed: (_loading || _printBusy) ? null : _print,
          icon: _printBusy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.print_outlined, size: 18),
          label: Text(AppStrings.t('print', loc)),
        ),
      ],
    );
  }
}
