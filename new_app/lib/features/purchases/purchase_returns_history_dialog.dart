// Purchase return history: append-only return documents attached to one
// purchase. Every row opens its own detail; no purchase line is editable.
import 'package:flutter/material.dart';

import '../../core/numeric_text.dart';
import '../../core/responsive/responsive.dart';
import '../../core/strings.dart';
import 'purchase_models.dart';

Future<void> showPurchaseReturnsHistoryDialog(
  BuildContext context, {
  required PurchaseModel purchase,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => _PurchaseReturnsHistoryDialog(purchase: purchase),
  );
}

String _stamp(DateTime? value) {
  if (value == null) return '';
  final m = value.month.toString().padLeft(2, '0');
  final d = value.day.toString().padLeft(2, '0');
  final h = value.hour.toString().padLeft(2, '0');
  final min = value.minute.toString().padLeft(2, '0');
  return '${value.year}-$m-$d $h:$min';
}

class _PurchaseReturnsHistoryDialog extends StatelessWidget {
  final PurchaseModel purchase;

  const _PurchaseReturnsHistoryDialog({required this.purchase});

  @override
  Widget build(BuildContext context) {
    final loc = Localizations.localeOf(context).languageCode;
    final theme = Theme.of(context);
    return AlertDialog(
      key: const Key('purchase-returns-history-dialog'),
      title: Text(AppStrings.t('purchase_return_history', loc)),
      content: ResponsiveDialogBody(
        maxWidth: 760,
        preferredHeight: 480,
        child: purchase.returns.isEmpty
            ? Center(
                child: Text(
                  AppStrings.t('purchase_return_none', loc),
                  key: const Key('purchase-returns-history-empty'),
                ),
              )
            : ListView.builder(
                key: const Key('purchase-returns-history-list'),
                itemCount: purchase.returns.length,
                itemBuilder: (context, index) {
                  final ret = purchase.returns[index];
                  return ListTile(
                    key: Key('purchase-return-row-$index'),
                    leading: const Icon(Icons.assignment_return_outlined),
                    title: Text(ret.returnNumber),
                    subtitle: Text(
                      '${_stamp(ret.returnDate)} · '
                      '${ret.lines.length} '
                      '${AppStrings.t('purchase_return_lines_label', loc)}',
                    ),
                    trailing: numericText(
                      formatMoney(ret.total),
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    onTap: () => showDialog<void>(
                      context: context,
                      builder: (_) => _ReturnDetailDialog(ret: ret),
                    ),
                  );
                },
              ),
      ),
      actions: [
        TextButton(
          key: const Key('purchase-returns-history-close'),
          onPressed: () => Navigator.pop(context),
          child: Text(AppStrings.t('close', loc)),
        ),
      ],
    );
  }
}

class _ReturnDetailDialog extends StatelessWidget {
  final PurchaseReturnModel ret;

  const _ReturnDetailDialog({required this.ret});

  @override
  Widget build(BuildContext context) {
    final loc = Localizations.localeOf(context).languageCode;
    final theme = Theme.of(context);
    return AlertDialog(
      key: const Key('purchase-return-detail-dialog'),
      title: Text(
        '${AppStrings.t('purchase_return_document', loc)} ${ret.returnNumber}',
      ),
      content: SizedBox(
        width: 640,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${ret.invoiceNumber} · ${_stamp(ret.returnDate)}',
              style: theme.textTheme.bodySmall,
            ),
            if (ret.note != null && ret.note!.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(ret.note!),
              ),
            const SizedBox(height: 8),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: ret.lines.length,
                itemBuilder: (context, index) {
                  final line = ret.lines[index];
                  return ListTile(
                    dense: true,
                    title: Text(line.productName),
                    subtitle: Text(
                      '${line.quantity} × '
                      '${formatMoney(line.unitCost)}'
                      ' · ${AppStrings.t('purchase_return_stock_returned', loc)}: '
                      '${line.quantityBase}',
                    ),
                    trailing: numericText(formatMoney(line.lineTotal)),
                  );
                },
              ),
            ),
            const Divider(),
            Row(
              children: [
                Expanded(
                  child: Text(
                    AppStrings.t('purchase_return_total', loc),
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                numericText(
                  formatMoney(ret.total),
                  key: const Key('purchase-return-detail-total'),
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '${AppStrings.t('purchase_return_applied', loc)}: '
                '${bidiIsolateLtr(formatMoney(ret.payableReduction))}',
                key: const Key('purchase-return-detail-applied'),
                style: theme.textTheme.bodySmall,
              ),
            ),
            if ((moneyToMilli(ret.unappliedAmount) ?? 0) != 0) ...[
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '${AppStrings.t('purchase_return_unapplied', loc)}: '
                  '${bidiIsolateLtr(formatMoney(ret.unappliedAmount))}',
                  key: const Key('purchase-return-detail-unapplied'),
                  style: theme.textTheme.bodySmall,
                ),
              ),
              Text(
                AppStrings.t('purchase_return_unapplied_hint', loc),
                key: const Key('purchase-return-detail-unapplied-hint'),
                style: theme.textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(AppStrings.t('close', loc)),
        ),
      ],
    );
  }
}
