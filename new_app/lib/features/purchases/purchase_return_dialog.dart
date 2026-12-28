// Partial purchase return dialog.
//
// Lists the original lines with their purchased / already returned /
// remaining quantities. The server remains authoritative: this dialog only
// collects document-unit quantities and shows display arithmetic. A return
// never edits the original purchase.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/error_text.dart';
import '../../core/numeric_text.dart';
import '../../core/responsive/responsive.dart';
import '../../core/strings.dart';
import '../../core/toast/app_toast.dart';
import '../../core/validation/form_validation.dart';
import '../../l10n/locale_provider.dart';
import 'purchase_models.dart';
import 'purchases_providers.dart';

Future<bool> showPurchaseReturnDialog(
  BuildContext context, {
  required PurchaseModel purchase,
}) async {
  final saved = await showDialog<bool>(
    context: context,
    builder: (_) => PurchaseReturnDialog(purchase: purchase),
  );
  return saved ?? false;
}

class PurchaseReturnDialog extends ConsumerStatefulWidget {
  final PurchaseModel purchase;

  const PurchaseReturnDialog({super.key, required this.purchase});

  @override
  ConsumerState<PurchaseReturnDialog> createState() =>
      _PurchaseReturnDialogState();
}

class _PurchaseReturnDialogState extends ConsumerState<PurchaseReturnDialog>
    with FormValidationMixin<PurchaseReturnDialog> {
  final Map<String, TextEditingController> _qty = {};
  final TextEditingController _note = TextEditingController();
  late final String _clientRequestId;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    for (final line in widget.purchase.lines) {
      if (qtyToMilli(line.remainingReturnableQuantity) != null &&
          qtyToMilli(line.remainingReturnableQuantity)! > 0) {
        _qty[line.id] = TextEditingController();
      }
    }
    _clientRequestId =
        'pret-${DateTime.now().microsecondsSinceEpoch}-${identityHashCode(this)}';
  }

  @override
  void dispose() {
    for (final controller in _qty.values) {
      controller.dispose();
    }
    _note.dispose();
    super.dispose();
  }

  String get _loc => ref.read(localeProvider).flutterLocale.languageCode;

  PurchaseLineModel? _line(String id) {
    for (final line in widget.purchase.lines) {
      if (line.id == id) return line;
    }
    return null;
  }

  int _requestedMilli(String lineId) =>
      qtyToMilli(_qty[lineId]?.text.trim() ?? '') ?? 0;

  int get _totalMilli {
    var total = 0;
    for (final line in widget.purchase.lines) {
      final qty = _requestedMilli(line.id);
      final cost = moneyToMilli(line.unitCost) ?? 0;
      total += (qty * cost + 500) ~/ 1000;
    }
    return total;
  }

  Map<String, String> _validateFields() {
    final loc = _loc;
    final errors = <String, String>{};
    var any = false;
    for (final entry in _qty.entries) {
      final text = entry.value.text.trim();
      if (text.isEmpty) continue;
      final field = 'line-${entry.key}';
      final qty = qtyToMilli(text);
      if (qty == null || qty <= 0) {
        errors[field] = AppStrings.t('invalid_qty', loc);
        continue;
      }
      final line = _line(entry.key)!;
      final remaining = qtyToMilli(line.remainingReturnableQuantity) ?? 0;
      if (qty > remaining) {
        errors[field] = AppStrings.t('purchase_return_qty_exceeds', loc);
        continue;
      }
      any = true;
    }
    if (!any && errors.isEmpty) {
      errors['lines'] = AppStrings.t('purchase_return_select_line', loc);
    }
    return errors;
  }

  Future<void> _submit() async {
    if (_saving) return;
    final errors = _validateFields();
    if (errors.isNotEmpty) {
      setState(() => _error = errors.values.first);
      handleValidationFailure(context, _loc, errors);
      return;
    }
    clearAllFieldErrors();
    final loc = _loc;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('purchase-return-confirm-dialog'),
        title: Text(AppStrings.t('purchase_return_confirm_title', loc)),
        content: Text(
          '${AppStrings.t('purchase_return_confirm_body', loc)}\n'
          '${AppStrings.t('purchase_return_total', loc)}: '
          '${formatMoney(milliToMoney(_totalMilli))}',
        ),
        actions: [
          TextButton(
            key: const Key('purchase-return-confirm-cancel'),
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(AppStrings.t('cancel', loc)),
          ),
          ElevatedButton(
            key: const Key('purchase-return-confirm-submit'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(AppStrings.t('confirm', loc)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _saving = true;
      _error = null;
    });
    final lines = <Map<String, dynamic>>[];
    for (final entry in _qty.entries) {
      final qty = _requestedMilli(entry.key);
      if (qty > 0) {
        lines.add({
          'purchase_line_id': entry.key,
          'quantity': milliToMoney(qty),
        });
      }
    }
    final (saved, error) = await ref
        .read(purchasesProvider.notifier)
        .createReturn(widget.purchase.id, {
          'client_request_id': _clientRequestId,
          'lines': lines,
          if (_note.text.trim().isNotEmpty) 'note': _note.text.trim(),
        });
    if (!mounted) return;
    if (error != null) {
      setState(() {
        _saving = false;
        _error = error.message;
      });
      AppToast.error(
        context,
        error.message,
        detail: sanitizeErrorDetail(error.detail),
      );
      return;
    }
    Navigator.pop(context, true);
    AppToast.success(
      context,
      saved?.returnNumber ?? AppStrings.t('purchase_return_success', loc),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final returnable = widget.purchase.lines.where((line) {
      final remaining = qtyToMilli(line.remainingReturnableQuantity) ?? 0;
      return remaining > 0;
    }).toList();

    return AlertDialog(
      key: const Key('purchase-return-dialog'),
      title: Text(AppStrings.t('purchase_return_title', loc)),
      content: ResponsiveDialogBody(
        maxWidth: 860,
        preferredHeight: 560,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.purchase.invoiceNumber,
              key: const Key('purchase-return-invoice'),
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 8),
            if (returnable.isEmpty)
              Expanded(
                child: Center(
                  child: Text(
                    AppStrings.t('purchase_return_no_lines', loc),
                    key: const Key('purchase-return-empty'),
                  ),
                ),
              )
            else
              Expanded(
                child: ListView.builder(
                  key: const Key('purchase-return-lines'),
                  itemCount: returnable.length,
                  itemBuilder: (context, index) {
                    final line = returnable[index];
                    final controller = _qty[line.id]!;
                    final requested = _requestedMilli(line.id);
                    final cost = moneyToMilli(line.unitCost) ?? 0;
                    final total = (requested * cost + 500) ~/ 1000;
                    return Card(
                      key: Key('purchase-return-line-$index'),
                      child: Padding(
                        padding: const EdgeInsets.all(10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              line.productName,
                              key: Key('purchase-return-name-$index'),
                              style: theme.textTheme.titleSmall,
                            ),
                            Text(
                              '${AppStrings.t('purchase_return_original_qty', loc)}: '
                              '${line.quantity}'
                              ' · ${AppStrings.t('purchase_return_already_returned', loc)}: '
                              '${line.returnedQuantity}'
                              ' · ${AppStrings.t('purchase_return_remaining', loc)}: '
                              '${line.remainingReturnableQuantity}'
                              ' · ${AppStrings.t('purchase_return_unit_cost', loc)}: '
                              '${formatMoney(line.unitCost)}',
                              key: Key('purchase-return-meta-$index'),
                              style: theme.textTheme.bodySmall,
                            ),
                            const SizedBox(height: 6),
                            Row(
                              children: [
                                SizedBox(
                                  width: 150,
                                  child: TextField(
                                    key: Key('purchase-return-qty-$index'),
                                    controller: controller,
                                    keyboardType:
                                        const TextInputType.numberWithOptions(
                                      decimal: true,
                                    ),
                                    decoration: validatedInput(
                                      'line-${line.id}',
                                      InputDecoration(
                                        labelText: AppStrings.t(
                                          'purchase_return_quantity',
                                          loc,
                                        ),
                                        isDense: true,
                                        border: const OutlineInputBorder(),
                                      ),
                                    ),
                                    onChanged: (_) {
                                      clearFieldError('line-${line.id}');
                                      clearFieldError('lines');
                                      setState(() {});
                                    },
                                  ),
                                ),
                                const SizedBox(width: 16),
                                Expanded(
                                  child: numericText(
                                    formatMoney(milliToMoney(total)),
                                    key: Key('purchase-return-line-total-$index'),
                                    style:
                                        theme.textTheme.titleSmall?.copyWith(
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            const SizedBox(height: 8),
            TextField(
              key: const Key('purchase-return-note'),
              controller: _note,
              maxLength: 2000,
              decoration: InputDecoration(
                labelText: AppStrings.t('purchase_return_reason', loc),
                isDense: true,
                border: const OutlineInputBorder(),
              ),
            ),
            if (_error != null)
              Text(
                _error!,
                key: const Key('purchase-return-error'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            Row(
              children: [
                Expanded(
                  child: Text(
                    AppStrings.t('purchase_return_total', loc),
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                numericText(
                  formatMoney(milliToMoney(_totalMilli)),
                  key: const Key('purchase-return-total'),
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const Key('purchase-return-cancel'),
          onPressed: _saving ? null : () => Navigator.pop(context, false),
          child: Text(AppStrings.t('cancel', loc)),
        ),
        ElevatedButton.icon(
          key: const Key('purchase-return-submit'),
          onPressed: _saving || returnable.isEmpty ? null : _submit,
          icon: _saving
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.assignment_return_outlined, size: 18),
          label: Text(AppStrings.t('purchase_return_action', loc)),
        ),
      ],
    );
  }
}
