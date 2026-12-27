// Sale detail dialog (UX FIX #4 Part B).
//
// Opens from a Sale History row: loads GET /api/v1/sales/{id}, shows
// header / lines / totals / payments, and exposes actions:
//   Print | Reprint | Copy invoice | Refresh | Close
//
// Print is NEVER part of the sale transaction — the sale is already
// committed. Print preview confirms before sending; any printer failure
// shows a localized error (sale stays intact; retry allowed).
//
// Known limitation: cashier user is not persisted by the API. All line
// display data (product, variant, selling unit + multiplier) comes from
// the historical snapshots captured at checkout (UX FIX #11) — no catalog
// API is ever called. Raw UUIDs are not shown in the primary UI (optional
// secondary technical section).
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/number_format.dart';
import '../../core/numeric_text.dart';
import '../../core/strings.dart';
import '../../l10n/locale_provider.dart';
import '../../l10n/receipt_language_provider.dart';
import '../auth/auth_provider.dart';
import '../auth/permission_helpers.dart';
import '../loyalty/loyalty_models.dart';
import '../loyalty/loyalty_providers.dart';
import '../returns/return_create_dialog.dart';
import '../returns/return_providers.dart';
import '../returns/return_void_dialog.dart';
import '../settings/settings_provider.dart';
import 'pos_error_message.dart';
import 'pos_models.dart';
import 'pos_providers.dart';
import 'pos_toast.dart';
import 'print_preview_dialog.dart';
import 'print_service.dart';
import '../../core/responsive/responsive.dart';

Future<void> showSaleDetailDialog(
  BuildContext context, {
  required String saleId,
  String? invoiceNumber,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) =>
        SaleDetailDialog(saleId: saleId, invoiceNumber: invoiceNumber),
  );
}

/// Receipt-browser links for the SAME detail dialog.
///
/// The Tab shortcut (POS) and the Sale History list hand one of these in, so
/// one dialog can walk the saved receipts without a second history view. The
/// dialog never fetches the list itself: it receives one sale id at a time
/// and reloads when that id changes. With `navigation == null` the dialog is
/// exactly the plain viewer it always was (no arrow keys, no navigator).
class SaleDetailNavigation {
  const SaleDetailNavigation({
    required this.canGoOlder,
    required this.canGoNewer,
    required this.onOlder,
    required this.onNewer,
    this.position,
  });

  /// A previous (older) receipt exists.
  final bool canGoOlder;

  /// A next (newer) receipt exists.
  final bool canGoNewer;

  final VoidCallback onOlder;
  final VoidCallback onNewer;

  /// `3 / 12` position counted from the NEWEST receipt; null when the total
  /// is unknown.
  final String? position;
}

/// Formats a base-unit quantity for display (48 → "48", 4.5 → "4.5").
/// Integer digits are space-grouped (presentation only).
String _fmtQty(double value) {
  if (value == value.roundToDouble()) {
    return formatGrouped(value.toInt().toString());
  }
  final fixed = value.toStringAsFixed(3);
  return formatGrouped(
    fixed.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), ''),
  );
}

/// Builds the plain-text receipt (legacy-internal since Phase 15 — the
/// PDF preview supersedes it for the print UI; kept for the text path).
///
/// Line rows come exclusively from the sale line's historical snapshots
/// (UX FIX #11): stored variant name, stored selling unit name and stored
/// multiplier (base quantity). Nothing is looked up in the catalog.
String buildReceiptText(SaleDetail sale, String locale) {
  final buffer = StringBuffer()
    ..writeln(AppStrings.t('invoice_number', locale))
    ..writeln(sale.invoiceNumber)
    ..writeln(
      '${AppStrings.t('sale_history', locale)}: '
      '${sale.saleDate.toLocal().toString().substring(0, 16)}',
    )
    ..writeln('${AppStrings.t('status', locale)}: ${sale.status}')
    ..writeln('-' * 32);
  for (final line in sale.lines) {
    final variant = line.variantName;
    final sellingUnit = line.sellingUnitName;
    final unitLabel = (sellingUnit != null && sellingUnit.isNotEmpty)
        ? sellingUnit
        : line.productUnit;
    final title = (variant != null && variant.isNotEmpty)
        ? '${line.productName} ($variant)'
        : line.productName;
    buffer.writeln(
      '$title  '
      '${formatGrouped(line.quantity)} $unitLabel  '
      '${formatGrouped(line.unitPrice)}  '
      '${formatGrouped(line.lineTotal)}',
    );
    final baseQty = line.baseQuantity;
    if (baseQty != null) {
      buffer.writeln(
        '  ${AppStrings.t('base', locale)}: '
        '${_fmtQty(baseQty)} ${line.productUnit}',
      );
    }
  }
  buffer.writeln('-' * 32);
  buffer.writeln(
    '${AppStrings.t('subtotal', locale)}: ${formatGrouped(sale.subtotal)}',
  );
  buffer.writeln(
    '${AppStrings.t('discount', locale)}: ${formatGrouped(sale.discount)}',
  );
  buffer.writeln(
    '${AppStrings.t('total', locale)}: ${formatGrouped(sale.total)}',
  );
  buffer.writeln(
    '${AppStrings.t('amount_paid', locale)}: ${formatGrouped(sale.paid)}',
  );
  buffer.writeln(
    '${AppStrings.t('change', locale)}: ${formatGrouped(sale.change)}',
  );
  if ((double.tryParse(sale.debt) ?? 0) > 0) {
    buffer.writeln(
      '${AppStrings.t('debt', locale)}: ${formatGrouped(sale.debt)}',
    );
  }
  buffer.writeln(
    '${AppStrings.t('payment_method', locale)}: ${sale.paymentMethod}',
  );
  // Phase E — loyalty summary. Rows appear only when the sale carries the
  // field (additive contract): a pre-loyalty / facturation receipt keeps
  // exactly its previous line set.
  final redeemedPoints = loyaltyNum(sale.loyaltyPointsRedeemed);
  if (redeemedPoints > 0) {
    buffer.writeln(
      '${AppStrings.t('loyalty_redeemed', locale)}: '
      '${formatLoyaltyPoints(redeemedPoints)} '
      '${AppStrings.t('loyalty_points', locale)} '
      '(${PaymentMath.money(loyaltyNum(sale.loyaltyRedeemedValue))} '
      '${AppStrings.t('currency', locale)})',
    );
  }
  final amountDue = loyaltyNum(sale.amountDue);
  if (amountDue > 0) {
    buffer.writeln(
      '${AppStrings.t('amount_due', locale)}: '
      '${PaymentMath.money(amountDue)}',
    );
  }
  final pointsEarned = loyaltyNum(sale.loyaltyPointsEarned);
  if (pointsEarned > 0) {
    buffer.writeln(
      '${AppStrings.t('loyalty_points_earned', locale)}: '
      '${formatLoyaltyPoints(pointsEarned)} '
      '${AppStrings.t('loyalty_points', locale)}',
    );
  }
  final cashbackEarned = loyaltyNum(sale.loyaltyCashbackEarned);
  if (cashbackEarned > 0) {
    buffer.writeln(
      '${AppStrings.t('loyalty_cashback_earned', locale)}: '
      '${PaymentMath.money(cashbackEarned)} '
      '${AppStrings.t('currency', locale)}',
    );
  }
  return buffer.toString();
}

class SaleDetailDialog extends ConsumerStatefulWidget {
  final String saleId;
  final String? invoiceNumber;

  /// Optional receipt-browser links (Ctrl+N shortcut / Sale History arrows).
  /// Null for the plain viewer opened from a history row.
  final SaleDetailNavigation? navigation;

  const SaleDetailDialog({
    super.key,
    required this.saleId,
    this.invoiceNumber,
    this.navigation,
  });

  @override
  ConsumerState<SaleDetailDialog> createState() => _SaleDetailDialogState();
}

class _SaleDetailDialogState extends ConsumerState<SaleDetailDialog> {
  SaleDetail? _sale;
  bool _loading = false;
  String? _error;
  bool _printBusy = false;
  String? _printError;

  @override
  void initState() {
    super.initState();
    Future.microtask(_load);
  }

  @override
  void didUpdateWidget(covariant SaleDetailDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.saleId != widget.saleId) {
      // Receipt navigation: the SAME viewer shows another saved sale. Drop
      // the old document first (its invoice number would stay in the title
      // while the new GET is in flight) and load the new one.
      setState(() {
        _sale = null;
        _printError = null;
      });
      Future.microtask(_load);
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final dio = ref.read(apiClientProvider).dio;
    try {
      final response = await dio.get('/api/v1/sales/${widget.saleId}');
      final data = response.data as Map<String, dynamic>? ?? const {};
      final sale = SaleDetail.fromJson(data);
      if (!mounted) return;
      setState(() {
        _sale = sale;
        _loading = false;
      });
    } on DioException catch (e) {
      final loc = ref.read(localeProvider).flutterLocale.languageCode;
      // Localized headline first (UX FIX #12 — FIX #5); backend English
      // text is never the primary line of a POS error.
      final message = posApiMessage(e, loc);
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = message;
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

  Future<void> _copyInvoice() async {
    final invoice = _sale?.invoiceNumber ?? widget.invoiceNumber ?? '';
    if (invoice.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: invoice));
    if (!mounted) return;
    final loc = ref.read(localeProvider).flutterLocale.languageCode;
    showPosToast(
      context,
      message: AppStrings.t('invoice_copied', loc),
      kind: PosToastKind.success,
    );
  }

  /// Phase 12 VOID (GATE 1 + GATE 9): terminal, reason mandatory, the
  /// sale snapshot keeps its totals and only gains the void attribution.
  Future<void> _void() async {
    final sale = _sale;
    if (sale == null || sale.isVoided) return;
    final loc = ref.read(localeProvider).flutterLocale.languageCode;
    final reason = await showVoidReasonDialog(
      context,
      invoiceNumber: sale.invoiceNumber,
    );
    if (reason == null || !mounted) return;

    final deviceId = await ref.read(posDeviceIdProvider.future);
    final (result, error) = await ref
        .read(returnsApiProvider)
        .voidSale(saleId: sale.id, reason: reason, deviceId: deviceId);
    if (!mounted) return;
    if (error != null) {
      showPosToast(
        context,
        message: error.message,
        detail: error.detail,
        kind: PosToastKind.error,
        key: const Key('sale-void-error-toast'),
      );
      return;
    }
    final cashDetail = result == null || result.cashPending == '0'
        ? null
        // Bidi: Arabic label natural; the amount is one LTR isolate (the
        // toast detail is rendered in a forced-LTR paragraph — W7).
        : '${AppStrings.t('return_cash_pending', loc)}: '
              '${bidiIsolateLtr(result.cashPending)}';
    showPosToast(
      context,
      message: AppStrings.t('void_success', loc),
      detail: cashDetail,
      kind: PosToastKind.success,
      key: const Key('sale-void-success-toast'),
    );
    await _load();
    _refreshPosLoyalty();
  }

  /// Phase E — a void/return clawback moved the sale customer's loyalty
  /// balances; refresh the POS session snapshot when one is alive behind
  /// this dialog (no-op otherwise; the next attach always re-reads).
  void _refreshPosLoyalty() {
    if (!ref.exists(posLoyaltyProvider)) return;
    unawaited(ref.read(posLoyaltyProvider.notifier).reload());
  }

  /// Phase 12 linked return: the dialog prices every line server-side and
  /// the invoice detail is refreshed from the API afterwards.
  Future<void> _returnItems() async {
    final sale = _sale;
    if (sale == null || sale.isVoided) return;
    final loc = ref.read(localeProvider).flutterLocale.languageCode;
    final result = await showReturnCreateDialog(context, sale: sale);
    if (result == null || !mounted) return;
    showPosToast(
      context,
      message: result.idempotentReplay
          ? AppStrings.t('return_replay', loc)
          : AppStrings.t('return_success', loc),
      detail:
          '${AppStrings.t('return_refund_total', loc)}: '
          '${bidiIsolateLtr(result.refundTotal)}',
      kind: PosToastKind.success,
      key: const Key('sale-return-success-toast'),
    );
    await _load();
    _refreshPosLoyalty();
  }

  /// Phase 15 §6.2 E: preview-first PDF flow — the backend renders the
  /// document, the dialog rasterizes the SAME bytes that will be printed,
  /// and Confirm hands them to `printPdf` (system dialog). Cancel is
  /// neutral: no print, no toast (§16.2).
  Future<void> _showPrintPreview() async {
    final sale = _sale;
    if (sale == null || _printBusy) return;
    String? deviceId;
    try {
      deviceId = await ref.read(posDeviceIdProvider.future);
    } catch (_) {
      deviceId = null;
    }
    // §17.6: the owner's default paper opens the preview pre-selected.
    final store = await loadStoreSettingsOnce(ref);
    if (!mounted) return;
    final result = await showPrintPreviewDialog(
      context,
      documentType: 'sale',
      documentId: sale.id,
      initialPaper: store?.defaultPaper ?? '80mm',
      deviceId: deviceId,
      documentLocale: ref.read(receiptLanguageProvider).name,
    );
    if (result == null || !mounted) return; // cancelled — neutral
    await _print(result);
  }

  Future<void> _print(PrintPreviewResult result) async {
    setState(() {
      _printBusy = true;
      _printError = null;
    });
    final loc = ref.read(localeProvider).flutterLocale.languageCode;
    try {
      await ref
          .read(printServiceProvider)
          .printPdf(
            result.bytes,
            paper: result.paper,
            filename: result.filename,
          );
      if (!mounted) return;
      setState(() => _printBusy = false);
    } on PrintServiceException catch (e) {
      if (!mounted) return;
      setState(() {
        _printBusy = false;
        // Never "success" on failure — localized error only.
        final headline = (e.code != null)
            ? AppStrings.t(e.code!, loc)
            : AppStrings.t('print_failed', loc);
        _printError = e.message.isEmpty || e.code != null
            ? headline
            : '$headline: ${e.message}';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _printBusy = false;
        _printError = AppStrings.t('print_failed', loc);
      });
    }
  }

  String _fmtMoney(String raw) {
    final v = double.tryParse(raw);
    return v == null ? formatGrouped(raw) : formatGroupedFixed(v, 2);
  }

  @override
  Widget build(BuildContext context) {
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final theme = Theme.of(context);
    final sale = _sale;
    final canVoid = ref.watch(hasPermissionProvider('pos_void'));
    final canReturn = ref.watch(hasPermissionProvider('pos_return'));

    final navigation = widget.navigation;
    final dialog = AlertDialog(
      key: const Key('sale-detail-dialog'),
      title: Row(
        children: [
          Expanded(
            child: Text(
              sale?.invoiceNumber ?? widget.invoiceNumber ?? '',
              key: const Key('sale-detail-invoice'),
            ),
          ),
          if (navigation != null) _navigationRow(loc, navigation),
        ],
      ),
      content: ResponsiveDialogBody(
        maxWidth: 560,
        preferredHeight: 440,
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null
            ? Center(
                child: Text(
                  _error!,
                  key: const Key('sale-detail-error'),
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              )
            : sale == null
            ? Center(child: Text(AppStrings.t('api_error_retry', loc)))
            : SingleChildScrollView(
                key: const Key('sale-detail-body'),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _metaRow(loc, theme, sale),
                    const SizedBox(height: 8),
                    Text(
                      AppStrings.t('sales', loc),
                      key: const Key('sale-detail-lines-title'),
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: 4),
                    _linesTable(loc, theme, sale.lines),
                    const Divider(height: 16),
                    _totals(theme, sale, loc),
                    const SizedBox(height: 8),
                    Text(
                      '${AppStrings.t('payment_method', loc)}: '
                      '${sale.paymentMethod}',
                      key: const Key('sale-detail-payment'),
                      style: theme.textTheme.bodyMedium,
                    ),
                    if (sale.customerId != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        AppStrings.t('customer', loc),
                        key: const Key('sale-detail-customer'),
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                    if (_printError != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        _printError!,
                        key: const Key('print-error'),
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    ],
                    // Secondary technical section (IDs only).
                    const SizedBox(height: 12),
                    Text(
                      'id: ${sale.id}'
                      '${sale.deviceId != null ? ' · device: ${sale.deviceId}' : ''}',
                      key: const Key('sale-detail-technical'),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.outline,
                      ),
                    ),
                  ],
                ),
              ),
      ),
      actions: [
        TextButton(
          key: const Key('sale-copy-invoice'),
          onPressed: sale == null ? null : _copyInvoice,
          child: Text(AppStrings.t('copy_invoice', loc)),
        ),
        if (canReturn)
          TextButton(
            key: const Key('sale-return'),
            onPressed: sale == null || sale.isVoided ? null : _returnItems,
            child: Text(AppStrings.t('return_create', loc)),
          ),
        if (canVoid)
          TextButton(
            key: const Key('sale-void'),
            onPressed: sale == null || sale.isVoided ? null : _void,
            child: Text(AppStrings.t('void_invoice', loc)),
          ),
        TextButton(
          key: const Key('sale-detail-refresh'),
          onPressed: _loading ? null : _load,
          child: Text(AppStrings.t('refresh', loc)),
        ),
        TextButton(
          key: const Key('sale-reprint'),
          onPressed: sale == null || _printBusy ? null : _showPrintPreview,
          child: Text(AppStrings.t('reprint', loc)),
        ),
        ElevatedButton(
          key: const Key('sale-print'),
          onPressed: sale == null || _printBusy ? null : _showPrintPreview,
          child: _printBusy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(AppStrings.t('print', loc)),
        ),
        TextButton(
          key: const Key('sale-detail-close'),
          onPressed: () => Navigator.pop(context),
          child: Text(AppStrings.t('close', loc)),
        ),
      ],
    );

    if (navigation == null) return dialog;
    // Arrow keys belong to the receipt viewer while it is open: the modal
    // route's scope owns them here, so no POS shortcut can see a press.
    // A boundary press (no older / no newer receipt) does nothing.
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
          if (navigation.canGoOlder) navigation.onOlder();
        },
        const SingleActivator(LogicalKeyboardKey.arrowRight): () {
          if (navigation.canGoNewer) navigation.onNewer();
        },
      },
      child: Focus(autofocus: true, child: dialog),
    );
  }

  /// Compact navigator (older ‹ position › newer) for the receipt viewer.
  ///
  /// Forced LTR on purpose: the buttons follow the RECEIPT order, not the
  /// UI language, so "older" stays on the left in every locale.
  Widget _navigationRow(String loc, SaleDetailNavigation nav) {
    final position = nav.position;
    return Row(
      key: const Key('sale-detail-navigator'),
      mainAxisSize: MainAxisSize.min,
      textDirection: TextDirection.ltr,
      children: [
        IconButton(
          key: const Key('sale-nav-older'),
          tooltip: AppStrings.t('prev', loc),
          visualDensity: VisualDensity.compact,
          onPressed: nav.canGoOlder ? nav.onOlder : null,
          icon: const Icon(Icons.chevron_left),
        ),
        if (position != null)
          Text(
            bidiIsolateLtr(position),
            key: const Key('sale-nav-position'),
            style: Theme.of(context).textTheme.labelMedium,
          ),
        IconButton(
          key: const Key('sale-nav-newer'),
          tooltip: AppStrings.t('next', loc),
          visualDensity: VisualDensity.compact,
          onPressed: nav.canGoNewer ? nav.onNewer : null,
          icon: const Icon(Icons.chevron_right),
        ),
      ],
    );
  }

  Widget _metaRow(String loc, ThemeData theme, SaleDetail sale) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${AppStrings.t('status', loc)}: ${sale.status}',
          key: const Key('sale-detail-status'),
          style: theme.textTheme.bodySmall,
        ),
        Text(
          sale.saleDate.toLocal().toString().substring(0, 16),
          key: const Key('sale-detail-date'),
          style: theme.textTheme.bodySmall,
        ),
        if (sale.isVoided) ...[
          const SizedBox(height: 4),
          // GATE 9: totals stay untouched, only this attribution is shown.
          Text(
            [
              AppStrings.t('status_void', loc),
              if (sale.voidReason != null && sale.voidReason!.isNotEmpty)
                sale.voidReason!,
              if (sale.voidedAt != null)
                sale.voidedAt!.toLocal().toString().substring(0, 16),
            ].join(' · '),
            key: const Key('sale-detail-voided'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
        ],
      ],
    );
  }

  Widget _tableCell({
    required Widget child,
    required AlignmentGeometry alignment,
    Key? key,
  }) {
    return Padding(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
      child: Align(alignment: alignment, child: child),
    );
  }

  /// Structured receipt table: Product | Qty | Unit Price | Total.
  ///
  /// Each value gets its own column. The table follows the ambient
  /// Directionality (start column on the right in Arabic RTL), while every
  /// numeric cell is aligned to the end edge and its amount uses
  /// [numericText] so grouping spaces / decimals / currency never reorder.
  Widget _linesTable(
    String loc,
    ThemeData theme,
    List<SaleDetailLine> lines,
  ) {
    final cs = theme.colorScheme;
    final currency = AppStrings.t('currency', loc);
    final headerStyle = theme.textTheme.labelMedium?.copyWith(
      fontWeight: FontWeight.w700,
      color: cs.onSurfaceVariant,
    );

    final header = TableRow(
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.6),
      ),
      children: [
        _tableCell(
          alignment: AlignmentDirectional.centerStart,
          child: Text(
            AppStrings.t('col_product', loc),
            key: const Key('sale-detail-col-product'),
            style: headerStyle,
          ),
        ),
        _tableCell(
          alignment: AlignmentDirectional.centerEnd,
          child: Text(
            AppStrings.t('quantity', loc),
            key: const Key('sale-detail-col-qty'),
            textAlign: TextAlign.end,
            style: headerStyle,
          ),
        ),
        _tableCell(
          alignment: AlignmentDirectional.centerEnd,
          child: Text(
            AppStrings.t('unit_price', loc),
            key: const Key('sale-detail-col-unit-price'),
            textAlign: TextAlign.end,
            style: headerStyle,
          ),
        ),
        _tableCell(
          alignment: AlignmentDirectional.centerEnd,
          child: Text(
            AppStrings.t('total', loc),
            key: const Key('sale-detail-col-total'),
            textAlign: TextAlign.end,
            style: headerStyle,
          ),
        ),
      ],
    );

    final rows = <TableRow>[
      header,
      for (var index = 0; index < lines.length; index++)
        _lineRow(loc, theme, lines[index], index, currency),
    ];

    return Table(
      key: const Key('sale-detail-lines-table'),
      defaultVerticalAlignment: TableCellVerticalAlignment.middle,
      border: TableBorder(
        horizontalInside: BorderSide(
          color: cs.outline.withValues(alpha: 0.18),
        ),
      ),
      columnWidths: const <int, TableColumnWidth>{
        0: FlexColumnWidth(3),
        1: FlexColumnWidth(1.5),
        2: FlexColumnWidth(1.7),
        3: FlexColumnWidth(1.7),
      },
      children: rows,
    );
  }

  TableRow _lineRow(
    String loc,
    ThemeData theme,
    SaleDetailLine line,
    int index,
    String currency,
  ) {
    final sellingUnit = line.sellingUnitName;
    final hasSellingUnit = sellingUnit != null && sellingUnit.isNotEmpty;
    // Historical selling-unit name (raw, like a product name); otherwise
    // the localized base-unit label.
    final unitLabel = hasSellingUnit
        ? sellingUnit
        : AppStrings.unitLabel(line.productUnit, loc);
    final variant = line.variantName;
    final baseQty = line.baseQuantity;
    return TableRow(
      children: [
        _tableCell(
          key: Key('sale-detail-line-$index'),
          alignment: AlignmentDirectional.centerStart,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                line.productName,
                key: Key('sale-detail-line-name-$index'),
                softWrap: true,
                style: theme.textTheme.bodyMedium,
              ),
              if (variant != null && variant.isNotEmpty)
                Text(
                  variant,
                  key: Key('sale-detail-line-variant-$index'),
                  style: theme.textTheme.bodySmall,
                ),
              if (hasSellingUnit && baseQty != null)
                // Bidi: the Arabic "Base:" label stays natural; only the
                // grouped quantity is an LTR isolate.
                Text(
                  '${AppStrings.t('base', loc)}: '
                  '${bidiIsolateLtr(_fmtQty(baseQty))} '
                  '${AppStrings.unitLabel(line.productUnit, loc)}',
                  key: Key('sale-detail-line-base-$index'),
                  style: theme.textTheme.labelMedium,
                ),
            ],
          ),
        ),
        _tableCell(
          alignment: AlignmentDirectional.centerEnd,
          child: Text(
            '${line.quantity} $unitLabel',
            key: Key('sale-detail-line-qty-$index'),
            textAlign: TextAlign.end,
            softWrap: true,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        _tableCell(
          alignment: AlignmentDirectional.centerEnd,
          child: numericText(
            '${_fmtMoney(line.unitPrice)} $currency',
            key: Key('sale-detail-line-unit-price-$index'),
            textAlign: TextAlign.end,
            style: theme.textTheme.bodyMedium,
          ),
        ),
        _tableCell(
          alignment: AlignmentDirectional.centerEnd,
          child: numericText(
            _fmtMoney(line.lineTotal),
            key: Key('sale-detail-line-total-$index'),
            textAlign: TextAlign.end,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ],
    );
  }

  Widget _totals(ThemeData theme, SaleDetail sale, String loc) {
    final cs = theme.colorScheme;
    Widget row(String label, String value, {Key? key, bool strong = false}) =>
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                label,
                style: (strong
                        ? theme.textTheme.titleSmall
                        : theme.textTheme.bodyMedium)
                    ?.copyWith(fontWeight: FontWeight.w500),
              ),
              numericText(
                value,
                key: key,
                style: (strong
                        ? theme.textTheme.titleSmall
                        : theme.textTheme.bodyMedium)
                    ?.copyWith(
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
              ),
            ],
          ),
        );

    return Container(
      key: const Key('sale-detail-summary'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: cs.outline.withValues(alpha: 0.2)),
      ),
      child: Column(
        children: [
          row(
            AppStrings.t('subtotal', loc),
            _fmtMoney(sale.subtotal),
            key: const Key('sale-detail-subtotal'),
          ),
          row(
            AppStrings.t('discount', loc),
            _fmtMoney(sale.discount),
            key: const Key('sale-detail-discount'),
          ),
          Divider(
            height: 12,
            color: cs.outline.withValues(alpha: 0.25),
          ),
          row(
            AppStrings.t('total', loc),
            _fmtMoney(sale.total),
            key: const Key('sale-detail-total'),
            strong: true,
          ),
          row(
            AppStrings.t('amount_paid', loc),
            _fmtMoney(sale.paid),
            key: const Key('sale-detail-paid'),
          ),
          row(
            AppStrings.t('change', loc),
            _fmtMoney(sale.change),
            key: const Key('sale-detail-change'),
          ),
          if ((double.tryParse(sale.debt) ?? 0) > 0)
            row(
              AppStrings.t('debt', loc),
              _fmtMoney(sale.debt),
              key: const Key('sale-detail-debt'),
            ),
        ],
      ),
    );
  }
}
