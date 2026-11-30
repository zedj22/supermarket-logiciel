// Cash Change Calculator — a LOCAL calculation utility for the till.
//
// The cashier types what the customer handed over and the dialog shows the
// change to return (or, when the tender is short, the amount still due).
// It reads the sale's own `total` from the MOST RECENT completed checkout
// (`PosCartState.lastResult` — the server-confirmed figure, discounts, VAT
// and charges included) and never reconstructs a total from cart lines.
//
// Strictly read-only: this file has no notifier, no HTTP call and no
// write of any kind. Opening it, typing in it and closing it cannot create
// a sale, register a payment, touch the last sale, a customer balance, the
// cash register, a ledger entry or inventory. It only subtracts two
// thousandths-safe money strings and renders the difference.
//
// Money handling follows the project rule: values are parsed to integer
// thousandths with `moneyToMilli` (never through floating-point
// arithmetic) and only formatted back for display with the shared
// `formatGroupedFixed` helper, so `500.00 - 300.00` is exactly `200.00`.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/money.dart';
import '../../core/number_format.dart';
import '../../core/strings.dart';
import '../../l10n/locale_provider.dart';
import 'pos_providers.dart';
import '../../core/responsive/responsive.dart';

/// What the received amount currently means for this receipt.
enum CashChangeStatus {
  /// Nothing typed yet — no calculation is shown (never a fake `0`).
  empty,

  /// The text is not a non-negative money amount (letters, `-20`, `1.2.3`).
  invalid,

  /// The customer paid more than the receipt total: return the difference.
  change,

  /// Paid exactly the total: nothing to return, nothing due.
  exact,

  /// Paid less than the total: show the amount still due, never a
  /// negative "change".
  remaining,
}

/// One calculation result — pure data, no widget and no side effect.
class CashChangeOutcome {
  const CashChangeOutcome({
    required this.status,
    required this.receiptTotalMilli,
    required this.receivedMilli,
    required this.differenceMilli,
  });

  final CashChangeStatus status;

  /// The completed receipt's own total, in thousandths.
  final int receiptTotalMilli;

  /// The parsed tender, in thousandths (0 when empty/invalid).
  final int receivedMilli;

  /// Absolute difference in thousandths (0 for empty/invalid/exact).
  final int differenceMilli;

  bool get hasChange => status == CashChangeStatus.change;
  bool get hasRemaining => status == CashChangeStatus.remaining;
}

/// Format thousandths for display: `200000` → `200.00`, grouped.
String cashChangeMoney(int milli) =>
    formatGroupedFixed(milli / 1000, 2);

/// `received - receiptTotal`, thousandths in and thousandths out.
///
/// Empty input is [CashChangeStatus.empty] (nothing has been calculated
/// yet), anything that is not a plain non-negative amount — including a
/// negative value — is [CashChangeStatus.invalid], and the two directions
/// are separated so the UI can never print a negative amount as change to
/// return.
CashChangeOutcome computeCashChange({
  required String receiptTotal,
  required String received,
}) {
  final totalMilli = moneyToMilli(receiptTotal) ?? 0;
  final raw = stripGrouping(received).trim();
  if (raw.isEmpty) {
    return CashChangeOutcome(
      status: CashChangeStatus.empty,
      receiptTotalMilli: totalMilli,
      receivedMilli: 0,
      differenceMilli: 0,
    );
  }
  // `moneyToMilli` rejects negatives and malformed text (never rounds
  // client-side): both surface as the invalid state.
  final receivedMilli = moneyToMilli(raw);
  if (receivedMilli == null) {
    return CashChangeOutcome(
      status: CashChangeStatus.invalid,
      receiptTotalMilli: totalMilli,
      receivedMilli: 0,
      differenceMilli: 0,
    );
  }
  final delta = receivedMilli - totalMilli;
  return CashChangeOutcome(
    status: delta > 0
        ? CashChangeStatus.change
        : (delta < 0 ? CashChangeStatus.remaining : CashChangeStatus.exact),
    receiptTotalMilli: totalMilli,
    receivedMilli: receivedMilli,
    differenceMilli: delta.abs(),
  );
}

/// Opens the calculator (button and Ctrl+Shift+C both land here).
Future<void> showCashChangeDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (_) => const CashChangeDialog(),
  );
}

class CashChangeDialog extends ConsumerStatefulWidget {
  const CashChangeDialog({super.key});

  @override
  ConsumerState<CashChangeDialog> createState() => _CashChangeDialogState();
}

class _CashChangeDialogState extends ConsumerState<CashChangeDialog> {
  late final TextEditingController _received;

  @override
  void initState() {
    super.initState();
    _received = TextEditingController();
  }

  @override
  void dispose() {
    _received.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final currency = AppStrings.t('currency', loc);
    // The most recent COMPLETED sale, exactly as checkout reported it.
    final last = ref.watch(posCartProvider.select((cart) => cart.lastResult));

    final List<Widget> content;
    if (last == null) {
      // No completed receipt in this session: an informative empty state,
      // never an invented total.
      content = [
        Row(
          children: [
            Icon(Icons.info_outline, size: 20, color: cs.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                AppStrings.t('cash_change_no_receipt', loc),
                key: const Key('cash-change-empty'),
                style: theme.textTheme.bodyMedium,
              ),
            ),
          ],
        ),
      ];
    } else {
      final outcome = computeCashChange(
        receiptTotal: last.total,
        received: _received.text,
      );
      content = [
        _infoRow(
          theme,
          label: AppStrings.t('invoice_number', loc),
          value: last.invoiceNumber,
          valueKey: const Key('cash-change-invoice'),
        ),
        const SizedBox(height: 6),
        _infoRow(
          theme,
          label: AppStrings.t('cash_change_receipt_total', loc),
          value: '${cashChangeMoney(outcome.receiptTotalMilli)} $currency',
          valueKey: const Key('cash-change-total'),
          emphasized: true,
        ),
        const SizedBox(height: 12),
        TextField(
          key: const Key('cash-change-input'),
          controller: _received,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'[0-9. ]')),
          ],
          decoration: InputDecoration(
            labelText: AppStrings.t('cash_change_amount_received', loc),
            border: const OutlineInputBorder(),
          ),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 12),
        _resultRow(theme, loc, outcome, currency),
      ];
    }

    return AlertDialog(
      key: const Key('cash-change-dialog'),
      title: Text(AppStrings.t('cash_change', loc)),
      content: ResponsiveDialogBody(
        maxWidth: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: content,
        ),
      ),
      actions: [
        TextButton(
          key: const Key('cash-change-close'),
          onPressed: () => Navigator.pop(context),
          child: Text(AppStrings.t('close', loc)),
        ),
      ],
    );
  }

  /// One `label … value` line; the total uses the money emphasis.
  Widget _infoRow(
    ThemeData theme, {
    required String label,
    required String value,
    required Key valueKey,
    bool emphasized = false,
  }) {
    return Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurface.withValues(alpha: 0.75),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Text(
          value,
          key: valueKey,
          style: theme.textTheme.bodyMedium?.copyWith(
            fontWeight: emphasized ? FontWeight.w700 : FontWeight.w600,
            fontSize: emphasized ? 17 : 14,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }

  /// Change to return, an exact-payment confirmation, an outstanding
  /// amount, or the validation message for empty/invalid input.
  Widget _resultRow(
    ThemeData theme,
    String loc,
    CashChangeOutcome outcome,
    String currency,
  ) {
    final cs = theme.colorScheme;
    switch (outcome.status) {
      case CashChangeStatus.empty:
        return Text(
          AppStrings.t('cash_change_amount_received', loc),
          key: const Key('cash-change-hint'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: cs.onSurface.withValues(alpha: 0.65),
          ),
        );
      case CashChangeStatus.invalid:
        return Text(
          AppStrings.t('invalid_amount', loc),
          key: const Key('cash-change-error'),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: cs.error,
            fontWeight: FontWeight.w600,
          ),
        );
      case CashChangeStatus.change:
      case CashChangeStatus.exact:
      case CashChangeStatus.remaining:
        final remaining = outcome.status == CashChangeStatus.remaining;
        final label = remaining
            ? AppStrings.t('cash_change_remaining_due', loc)
            : AppStrings.t('change', loc);
        final color = remaining ? cs.error : cs.primary;
        return Row(
          key: const Key('cash-change-result'),
          children: [
            Expanded(
              child: Text(
                label,
                style: theme.textTheme.bodyLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${cashChangeMoney(outcome.differenceMilli)} $currency',
              key: const Key('cash-change-value'),
              style: theme.textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w700,
                color: color,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        );
    }
  }
}
