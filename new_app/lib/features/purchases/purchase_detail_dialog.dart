// Purchase detail dialog (Phase 11): historical lines, status badge,
// lifecycle actions (receive / cancel / draft delete) per permission.
//
// The document is append-only once received (Phase 0 rule 4): drafts
// can be edited or hard-deleted (audited), received documents can only
// be cancelled (symmetric reversal), cancelled documents are terminal.
// PMP is never shown as recomputed here — the server owns valuation.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/numeric_text.dart';
import '../../core/strings.dart';
import '../../l10n/locale_provider.dart';
import '../auth/permission_helpers.dart';
import '../pos/pos_toast.dart';
import '../pos/print_flow.dart';
import 'bulk_purchase_dialog.dart';
import 'purchase_models.dart';
import 'purchase_return_dialog.dart';
import 'purchase_returns_history_dialog.dart';
import 'purchases_error.dart';
import 'purchases_providers.dart';
import '../../core/responsive/responsive.dart';

String _timestampOf(DateTime? value) {
  if (value == null) return '';
  final m = value.month.toString().padLeft(2, '0');
  final d = value.day.toString().padLeft(2, '0');
  final h = value.hour.toString().padLeft(2, '0');
  final min = value.minute.toString().padLeft(2, '0');
  final s = value.second.toString().padLeft(2, '0');
  return '${value.year}-$m-$d $h:$min:$s';
}

Future<void> showPurchaseDetailDialog(
  BuildContext context, {
  required String purchaseId,
}) {
  return showDialog(
    context: context,
    builder: (_) => PurchaseDetailDialog(purchaseId: purchaseId),
  );
}

class PurchaseDetailDialog extends ConsumerStatefulWidget {
  final String purchaseId;

  const PurchaseDetailDialog({super.key, required this.purchaseId});

  @override
  ConsumerState<PurchaseDetailDialog> createState() =>
      _PurchaseDetailDialogState();
}

class _PurchaseDetailDialogState extends ConsumerState<PurchaseDetailDialog> {
  Future<void> _reload() async {
    ref.read(purchaseDetailProvider(widget.purchaseId).notifier).load();
    ref.read(purchasesProvider.notifier).refresh();
  }

  Color _statusColor(BuildContext context, String status) {
    final scheme = Theme.of(context).colorScheme;
    switch (status) {
      case PurchaseStatusValue.received:
        return scheme.primary;
      case PurchaseStatusValue.cancelled:
        return scheme.error;
      default:
        return scheme.tertiary;
    }
  }

  Future<void> _edit(PurchaseModel purchase) async {
    // Draft editing reopens the SAME purchase creation window used for a
    // new purchase (`BulkPurchaseDialog`), in draft-edit mode: it restores
    // every persisted field and updates THIS draft record in place.
    await showBulkPurchaseDialog(context, draft: purchase);
    if (!mounted) return;
    await _reload();
  }

  Future<void> _receive(PurchaseModel purchase) async {
    final loc = ref.read(localeProvider).flutterLocale.languageCode;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('purchase-receive-confirm'),
        title: Text(AppStrings.t('receive_purchase_confirm', loc)),
        content: Text(purchase.invoiceNumber),
        actions: [
          TextButton(
            key: const Key('purchase-receive-cancel'),
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(AppStrings.t('cancel', loc)),
          ),
          ElevatedButton(
            key: const Key('purchase-receive-confirm-button'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(AppStrings.t('receive', loc)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final error =
        await ref.read(purchasesProvider.notifier).receive(purchase.id);
    if (!mounted) return;
    if (error == null) {
      showPosToast(
        context,
        message: AppStrings.t('purchase_received', loc),
        detail: purchase.invoiceNumber,
        kind: PosToastKind.success,
        key: const Key('purchase-receive-success-toast'),
      );
      await _reload();
    } else {
      showPosToast(
        context,
        message: error.message,
        detail: error.detail,
        kind: PosToastKind.error,
        key: const Key('purchase-receive-error-toast'),
      );
      // A 409 means the document already moved on — re-sync.
      await _reload();
    }
  }

  Future<void> _returnProducts(PurchaseModel purchase) async {
    final saved = await showPurchaseReturnDialog(
      context,
      purchase: purchase,
    );
    if (!mounted || !saved) return;
    await _reload();
  }

  Future<void> _cancel(PurchaseModel purchase) async {
    final loc = ref.read(localeProvider).flutterLocale.languageCode;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('purchase-cancel-confirm'),
        title: Text(AppStrings.t('cancel_purchase_confirm', loc)),
        content: Text(purchase.invoiceNumber),
        actions: [
          TextButton(
            key: const Key('purchase-cancel-dialog-cancel'),
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(AppStrings.t('cancel', loc)),
          ),
          ElevatedButton(
            key: const Key('purchase-cancel-confirm-button'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(AppStrings.t('cancel_purchase', loc)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final error =
        await ref.read(purchasesProvider.notifier).cancel(purchase.id);
    if (!mounted) return;
    if (error == null) {
      showPosToast(
        context,
        message: AppStrings.t('purchase_cancelled', loc),
        detail: purchase.invoiceNumber,
        kind: PosToastKind.success,
        key: const Key('purchase-cancel-success-toast'),
      );
      await _reload();
    } else {
      showPosToast(
        context,
        message: error.message,
        detail: error.detail,
        kind: PosToastKind.error,
        key: const Key('purchase-cancel-error-toast'),
      );
      await _reload();
    }
  }

  Future<void> _deleteDraft(PurchaseModel purchase) async {
    final loc = ref.read(localeProvider).flutterLocale.languageCode;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('purchase-delete-confirm'),
        title: Text(AppStrings.t('delete_draft_confirm', loc)),
        content: Text(purchase.invoiceNumber),
        actions: [
          TextButton(
            key: const Key('purchase-delete-dialog-cancel'),
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(AppStrings.t('cancel', loc)),
          ),
          ElevatedButton(
            key: const Key('purchase-delete-confirm-button'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(AppStrings.t('delete_draft', loc)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final error =
        await ref.read(purchasesProvider.notifier).deleteDraft(purchase.id);
    if (!mounted) return;
    if (error == null) {
      showPosToast(
        context,
        message: AppStrings.t('purchase_deleted', loc),
        detail: purchase.invoiceNumber,
        kind: PosToastKind.success,
        key: const Key('purchase-delete-success-toast'),
      );
      Navigator.pop(context); // close the detail dialog
      ref.read(purchasesProvider.notifier).refresh();
    } else {
      showPosToast(
        context,
        message: error.message,
        detail: error.detail,
        kind: PosToastKind.error,
        key: const Key('purchase-delete-error-toast'),
      );
      await _reload();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final canCreate = ref.watch(hasPermissionProvider('purchase_create'));
    final canDelete = ref.watch(hasPermissionProvider('purchase_delete'));
    final detail = ref.watch(purchaseDetailProvider(widget.purchaseId));

    return AlertDialog(
      key: const Key('purchase-detail-dialog'),
      title: Text(
        AppStrings.t('purchase_detail', loc),
        key: const Key('purchase-detail-title'),
      ),
      content: ResponsiveDialogBody(
        maxWidth: 820,
        preferredHeight: 560,
        child: detail.when(
          loading: () => const Center(
            key: Key('purchase-detail-loading'),
            child: CircularProgressIndicator(),
          ),
          error: (error, _) => Center(
            key: const Key('purchase-detail-error'),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(purchasesApiMessage(error, loc)),
                const SizedBox(height: 8),
                ElevatedButton(
                  key: const Key('purchase-detail-retry'),
                  onPressed: () => ref
                      .read(purchaseDetailProvider(widget.purchaseId).notifier)
                      .load(),
                  child: Text(AppStrings.t('retry', loc)),
                ),
              ],
            ),
          ),
          data: (purchase) {
            if (purchase == null) {
              return Center(
                key: const Key('purchase-detail-missing'),
                child: Text(AppStrings.t('purchase_not_found', loc)),
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Header + return summary scroll as ONE block. A short
                // window (1366x768 laptop) must never overflow the dialog:
                // the fixed block scrolls, the line list keeps the rest.
                Flexible(
                  fit: FlexFit.loose,
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                purchase.invoiceNumber,
                        key: const Key('purchase-detail-invoice'),
                        style: theme.textTheme.titleLarge,
                      ),
                    ),
                    Chip(
                      key: const Key('purchase-detail-status'),
                      backgroundColor:
                          _statusColor(context, purchase.status)
                              .withValues(alpha: 0.15),
                      label: Text(
                        AppStrings.t(
                          'purchase_status_${purchase.status}',
                          loc,
                        ),
                        style: TextStyle(
                          color: _statusColor(context, purchase.status),
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    IconButton(
                      key: const Key('purchase-detail-refresh'),
                      tooltip: AppStrings.t('refresh', loc),
                      onPressed: () => ref
                          .read(
                            purchaseDetailProvider(widget.purchaseId).notifier,
                          )
                          .load(),
                      icon: const Icon(Icons.refresh, size: 20),
                    ),
                  ],
                ),
                Text(
                  [
                    // Supplier is optional — always shown; a purchase with
                    // none reads "Supplier: No supplier".
                    '${AppStrings.t('supplier', loc)}: '
                    '${purchase.supplierName == null || purchase.supplierName!.isEmpty ? AppStrings.t('no_supplier', loc) : purchase.supplierName}',
                    if (purchase.purchaseDate != null)
                      '${AppStrings.t('date', loc)}: '
                      '${bidiIsolateLtr(_timestampOf(purchase.purchaseDate))}',
                    if (purchase.receivedAt != null)
                      '${AppStrings.t('received_at', loc)}: '
                      '${bidiIsolateLtr(_timestampOf(purchase.receivedAt))}',
                    if (purchase.cancelledAt != null)
                      '${AppStrings.t('cancelled_at', loc)}: '
                      '${bidiIsolateLtr(_timestampOf(purchase.cancelledAt))}',
                  ].join(' · '),
                  key: const Key('purchase-detail-meta'),
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
                Card(
                  key: const Key('purchase-detail-totals'),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            _DetailTotal(
                              labelKey: 'subtotal',
                              value: formatMoney(purchase.subtotal),
                              testKey: 'purchase-detail-subtotal',
                            ),
                            _DetailTotal(
                              labelKey: 'discount',
                              value: formatMoney(purchase.discount),
                              testKey: 'purchase-detail-discount',
                            ),
                            _DetailTotal(
                              labelKey: 'total',
                              value: formatMoney(purchase.total),
                              testKey: 'purchase-detail-total',
                              emphasized: true,
                            ),
                            _DetailTotal(
                              labelKey: 'paid',
                              value: formatMoney(purchase.paid),
                              testKey: 'purchase-detail-paid',
                            ),
                            _DetailTotal(
                              labelKey: 'remaining',
                              value: formatMoney(purchase.unpaid),
                              testKey: 'purchase-detail-remaining',
                            ),
                            // Only when the payment exceeded the total: the
                            // excess is the supplier advance, never a
                            // negative balance.
                            if (purchase.overpaymentMilli > 0)
                              _DetailTotal(
                                labelKey: 'bulk_purchase_overpayment',
                                value: formatMoney(purchase.overpayment),
                                testKey: 'purchase-detail-overpayment',
                              ),
                          ],
                        ),
                        if (purchase.expectedBenefitKnown) ...[
                          const Divider(height: 8),
                          _ExpectedBenefitSummary(
                            keyPrefix: 'purchase-detail-expected-benefit',
                            titleKey: 'expected_benefit_title',
                            percentLabelKey: 'expected_benefit_percent',
                            totalLabelKey: 'expected_benefit_total',
                            total: purchase.expectedBenefitTotal,
                            percent: purchase.expectedBenefitPercent,
                            noteKey: 'expected_benefit_note',
                            excludedLines: purchase.expectedBenefitExcludedLines,
                            unavailableText: AppStrings.t(
                              'expected_benefit_unavailable',
                              loc,
                            ),
                          ),
                          if (purchase.hasReturns &&
                              purchase.remainingExpectedBenefitKnown)
                            _ExpectedBenefitSummary(
                              keyPrefix:
                                  'purchase-detail-remaining-expected-benefit',
                              titleKey: 'remaining_expected_benefit_title',
                              percentLabelKey:
                                  'remaining_expected_benefit_percent',
                              totalLabelKey: 'remaining_expected_benefit_total',
                              total: purchase.remainingExpectedBenefitTotal,
                              percent: purchase.remainingExpectedBenefitPercent,
                              noteKey: 'remaining_expected_benefit_note',
                              excludedLines:
                                  purchase.remainingExpectedBenefitExcludedLines,
                              unavailableText: AppStrings.t(
                                'expected_benefit_unavailable',
                                loc,
                              ),
                            ),
                        ],
                        if (purchase.hasReturns) ...[
                          const Divider(height: 8),
                          // No separate heading row: every figure below is
                          // self-labelled and the divider separates the
                          // block. This keeps the whole summary inside a
                          // 1366x768 window without scrolling.
                          // Original figures stay visible above; these rows
                          // are the return adjustment, never a rewrite of
                          // the historical invoice.
                          Wrap(
                            key: const Key('purchase-detail-returns-summary'),
                            children: [
                              _DetailTotal(
                                labelKey: 'purchase_return_already_total',
                                value: formatMoney(purchase.returnedTotal),
                                testKey: 'purchase-detail-returned-total',
                                fixedWidth: 150,
                              ),
                              _DetailTotal(
                                labelKey: 'purchase_return_net_total',
                                value: formatMoney(purchase.netTotal),
                                testKey: 'purchase-detail-net-total',
                                emphasized: true,
                                fixedWidth: 150,
                              ),
                              // 150 each keeps all five figures on ONE row
                              // inside the ~800px card (a short 1366x768
                              // window must not push the quantity line out).
                              _DetailTotal(
                                labelKey: 'purchase_net_remaining',
                                value: formatMoney(purchase.netRemaining),
                                testKey: 'purchase-detail-net-remaining',
                                fixedWidth: 150,
                              ),
                              _DetailTotal(
                                labelKey: 'purchase_return_applied',
                                value: formatMoney(
                                  purchase.appliedPayableReduction,
                                ),
                                testKey: 'purchase-detail-applied-reduction',
                                fixedWidth: 150,
                              ),
                              if (purchase.hasUnappliedReturn)
                                _DetailTotal(
                                  labelKey: 'purchase_return_unapplied',
                                  value: formatMoney(
                                    purchase.unappliedReturnAmount,
                                  ),
                                  testKey: 'purchase-detail-unapplied',
                                  fixedWidth: 150,
                                ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          // Quantity totals and the unit disclaimer share one
                          // line to keep the whole summary inside the dialog.
                          Wrap(
                            spacing: 12,
                            runSpacing: 2,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                '${AppStrings.t('purchase_original_qty', loc)}: '
                                '${purchase.originalQuantityTotal}'
                                ' · '
                                '${AppStrings.t('purchase_returned_qty_total', loc)}: '
                                '${purchase.returnedQuantityTotal}'
                                ' · '
                                '${AppStrings.t('purchase_remaining_qty_total', loc)}: '
                                '${purchase.remainingQuantityTotal}',
                                key: const Key('purchase-detail-qty-summary'),
                                style: theme.textTheme.bodySmall,
                              ),
                              Text(
                                AppStrings.t('purchase_qty_units_note', loc),
                                key: const Key(
                                  'purchase-detail-qty-units-note',
                                ),
                                style: theme.textTheme.bodySmall?.copyWith(
                                  fontStyle: FontStyle.italic,
                                ),
                              ),
                            ],
                          ),
                          if (purchase.hasUnappliedReturn)
                            Text(
                              AppStrings.t(
                                'purchase_return_unapplied_hint',
                                loc,
                              ),
                              key: const Key(
                                'purchase-detail-unapplied-hint',
                              ),
                              style: theme.textTheme.bodySmall,
                            ),
                        ],
                      ],
                    ),
                  ),
                ),
                if (purchase.returns.isNotEmpty)
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton.icon(
                      key: const Key('purchase-detail-return-history'),
                      onPressed: () => showPurchaseReturnsHistoryDialog(
                        context,
                        purchase: purchase,
                      ),
                      icon: const Icon(Icons.history, size: 18),
                      label: Text(
                        '${AppStrings.t('purchase_return_history', loc)} '
                        '(${purchase.returns.length})',
                      ),
                    ),
                  ),
                if (purchase.note != null && purchase.note!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      '${AppStrings.t('note', loc)}: ${purchase.note}',
                      key: const Key('purchase-detail-note'),
                    ),
                  ),
                            const SizedBox(height: 8),
                      ],
                    ),
                  ),
                ),
                Text(
                  AppStrings.t('purchase_lines', loc),
                  key: const Key('purchase-detail-lines-title'),
                  style: theme.textTheme.titleSmall,
                ),
                const SizedBox(height: 4),
                Expanded(
                  child: purchase.lines.isEmpty
                      ? Center(
                          key: const Key('purchase-detail-lines-empty'),
                          child: Text(AppStrings.t('no_data', loc)),
                        )
                      : ListView.builder(
                          key: const Key('purchase-detail-lines'),
                          itemCount: purchase.lines.length,
                          itemBuilder: (context, index) {
                            final line = purchase.lines[index];
                            final unit = line.purchaseUnitName == null
                                ? line.productUnit
                                : '${line.purchaseUnitName}'
                                    ' ×${line.unitMultiplier ?? ''}';
                            return ListTile(
                              key: Key('purchase-detail-line-$index'),
                              dense: true,
                              isThreeLine: true,
                              title: Text(
                                [
                                  line.productName,
                                  if (line.variantId != null &&
                                      line.productSku != null)
                                    line.productSku!,
                                ].join(' · '),
                                key: Key('purchase-detail-line-name-$index'),
                              ),
                              // Original values first, then the return
                              // adjustment, per line. Every amount is its
                              // own LTR isolate (W7 bidi rule).
                              subtitle: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '${line.quantity} $unit × '
                                    '${bidiIsolateLtr(formatMoney(line.unitCost))}'
                                    ' · '
                                    '${AppStrings.t('purchase_original_line_total', loc)}: '
                                    '${bidiIsolateLtr(formatMoney(line.originalLineTotal))}',
                                    key: Key(
                                      'purchase-detail-line-math-$index',
                                    ),
                                  ),
                                  Text(
                                    '${AppStrings.t('purchase_return_already_returned', loc)}: '
                                    '${line.returnedQuantity}'
                                    ' · '
                                    '${AppStrings.t('purchase_return_remaining', loc)}: '
                                    '${line.remainingReturnableQuantity}'
                                    ' · '
                                    '${AppStrings.t('purchase_returned_line_amount', loc)}: '
                                    '${bidiIsolateLtr(formatMoney(line.returnedLineAmount))}',
                                    key: Key(
                                      'purchase-detail-line-returned-$index',
                                    ),
                                  ),
                                  Text(
                                    '${AppStrings.t('purchase_net_line_total', loc)}: '
                                    '${bidiIsolateLtr(formatMoney(line.netLineTotal))}',
                                    key: Key(
                                      'purchase-detail-line-net-$index',
                                    ),
                                  ),
                                ],
                              ),
                              // Trailing value = net line total after returns.
                              trailing: numericText(
                                formatMoney(line.netLineTotal),
                                key: Key('purchase-detail-line-total-$index'),
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            );
                          },
                        ),
                ),
              ],
            );
          },
        ),
      ),
      actions: [
        TextButton(
          key: const Key('purchase-detail-close'),
          onPressed: () => Navigator.pop(context),
          child: Text(AppStrings.t('close', loc)),
        ),
        // Printing is always an explicit action, and reuses the SAME
        // preview + Windows print flow as the POS sale detail (A4 invoice
        // or 80mm thermal receipt). The shared helper prints the confirmed
        // bytes through `printPdf`; before this wiring the preview result
        // was dropped, so no native print dialog ever opened.
        // A purchase with confirmed returns gets a SECOND, clearly labelled
        // statement; the original invoice print button below is unchanged.
        if (detail.value != null && detail.value!.hasReturns)
          TextButton.icon(
            key: const Key('purchase-detail-print-statement'),
            onPressed: () => showDocumentPrintFlow(
              context,
              documentType: 'purchase_statement',
              documentId: detail.value!.id,
              initialPaper: 'A4',
              papers: const ['A4', '80mm'],
            ),
            icon: const Icon(Icons.receipt_long_outlined, size: 18),
            label: Text(AppStrings.t('purchase_print_statement', loc)),
          ),
        if (detail.value != null)
          TextButton.icon(
            key: const Key('purchase-detail-print'),
            onPressed: () => showDocumentPrintFlow(
              context,
              documentType: 'purchase',
              documentId: detail.value!.id,
              initialPaper: 'A4',
              papers: const ['A4', '80mm'],
            ),
            icon: const Icon(Icons.print_outlined, size: 18),
            label: Text(AppStrings.t('print', loc)),
          ),
        if (detail.value != null && detail.value!.isDraft) ...[
          if (canCreate)
            OutlinedButton.icon(
              key: const Key('purchase-detail-edit'),
              onPressed: () => _edit(detail.value!),
              icon: const Icon(Icons.edit_outlined, size: 18),
              label: Text(AppStrings.t('edit', loc)),
            ),
          if (canCreate)
            ElevatedButton.icon(
              key: const Key('purchase-detail-receive'),
              onPressed: () => _receive(detail.value!),
              icon: const Icon(Icons.download_done, size: 18),
              label: Text(AppStrings.t('receive', loc)),
            ),
          if (canDelete)
            OutlinedButton.icon(
              key: const Key('purchase-detail-delete'),
              onPressed: () => _deleteDraft(detail.value!),
              icon: const Icon(Icons.delete_outline, size: 18),
              label: Text(AppStrings.t('delete_draft', loc)),
            ),
        ],
        if (detail.value != null && detail.value!.isReceived && canCreate)
          OutlinedButton.icon(
            key: const Key('purchase-detail-return'),
            onPressed: () => _returnProducts(detail.value!),
            icon: const Icon(Icons.assignment_return_outlined, size: 18),
            label: Text(AppStrings.t('purchase_return_action', loc)),
          ),
        if (detail.value != null && detail.value!.isReceived && canDelete)
          ElevatedButton.icon(
            key: const Key('purchase-detail-cancel'),
            onPressed: () => _cancel(detail.value!),
            icon: const Icon(Icons.cancel_outlined, size: 18),
            label: Text(AppStrings.t('cancel_purchase', loc)),
          ),
      ],
    );
  }
}

/// Expected resale benefit block on the purchase detail card.
///
/// Values are SERVER-computed (one canonical domain calculation shared
/// with the PDFs); this widget only formats them. Returns-only rows show
/// the remaining-stock figures separately, cut down to the non-returned
/// quantity — returned products are never counted there.
class _ExpectedBenefitSummary extends StatelessWidget {
  final String keyPrefix;
  final String titleKey;
  final String percentLabelKey;
  final String totalLabelKey;
  final String? total;
  final String? percent;
  final String noteKey;
  final int excludedLines;
  final String unavailableText;

  const _ExpectedBenefitSummary({
    required this.keyPrefix,
    required this.titleKey,
    required this.percentLabelKey,
    required this.totalLabelKey,
    required this.total,
    required this.percent,
    required this.noteKey,
    required this.excludedLines,
    required this.unavailableText,
  });

  @override
  Widget build(BuildContext context) {
    final loc = Localizations.localeOf(context).languageCode;
    final theme = Theme.of(context);
    final hasValue = total != null;
    return Padding(
      key: Key('$keyPrefix-summary'),
      padding: const EdgeInsets.only(bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            AppStrings.t(titleKey, loc),
            key: Key('$keyPrefix-title'),
            style: theme.textTheme.bodySmall?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          if (hasValue)
            Wrap(
              children: [
                _DetailTotal(
                  labelKey: percentLabelKey,
                  value: formatBenefitPercent(percent),
                  testKey: '$keyPrefix-percent',
                  fixedWidth: 170,
                ),
                _DetailTotal(
                  labelKey: totalLabelKey,
                  value: formatMoney(total!),
                  testKey: '$keyPrefix-total',
                  emphasized: true,
                  fixedWidth: 190,
                ),
              ],
            )
          else
            Text(
              excludedLines > 0
                  ? '$unavailableText ($excludedLines)'
                  : unavailableText,
              key: Key('$keyPrefix-unavailable'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          Text(
            AppStrings.t(noteKey, loc),
            key: Key('$keyPrefix-note'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.hintColor,
              fontStyle: FontStyle.italic,
            ),
          ),
        ],
      ),
    );
  }
}

class _DetailTotal extends StatelessWidget {
  final String labelKey;
  final String value;
  final bool emphasized;
  final String testKey;

  /// Inside a `Wrap` an `Expanded` has no bounded width, so those rows pass
  /// a fixed width instead.
  final double? fixedWidth;

  const _DetailTotal({
    required this.labelKey,
    required this.value,
    required this.testKey,
    this.emphasized = false,
    this.fixedWidth,
  });

  @override
  Widget build(BuildContext context) {
    final loc = Localizations.localeOf(context).languageCode;
    final theme = Theme.of(context);
    return fixedWidth == null
        ? Expanded(child: _buildBody(context, loc, theme))
        : SizedBox(
            width: fixedWidth,
            child: _buildBody(context, loc, theme),
          );
  }

  Widget _buildBody(BuildContext context, String loc, ThemeData theme) {
    return Padding(
      key: Key(testKey),
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              AppStrings.t(labelKey, loc),
              style: theme.textTheme.bodySmall,
            ),
            numericText(
              value,
              key: Key('$testKey-value'),
              style: emphasized
                  ? theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    )
                  : theme.textTheme.titleSmall,
            ),
          ],
      ),
    );
  }
}
