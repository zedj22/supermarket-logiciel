// Add-manual-debt dialog (supplier payables adjustment).
//
// A manual debt raises the supplier payable WITHOUT a purchase: the
// backend appends a `manual_debt` ledger entry, so no purchase invoice,
// stock movement, product cost or fiscal document is created. It reuses
// the payment dialog conventions: exact decimal math via moneyToMilli
// (no floats), a per-dialog client_request_id so a double click or a
// network retry cannot post the debt twice, and the same localized error
// surface.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/numeric_text.dart';
import '../../core/strings.dart';
import '../../core/validation/form_validation.dart';
import '../../l10n/locale_provider.dart';
import 'supplier_models.dart';
import 'suppliers_providers.dart';

/// Returns the posted ledger entry, or null when the dialog was dismissed.
Future<SupplierPaymentResult?> showSupplierManualDebtDialog(
  BuildContext context, {
  required SupplierModel supplier,
}) {
  return showDialog(
    context: context,
    builder: (_) => SupplierManualDebtDialog(supplier: supplier),
  );
}

class SupplierManualDebtDialog extends ConsumerStatefulWidget {
  final SupplierModel supplier;

  const SupplierManualDebtDialog({super.key, required this.supplier});

  @override
  ConsumerState<SupplierManualDebtDialog> createState() =>
      _SupplierManualDebtDialogState();
}

class _SupplierManualDebtDialogState
    extends ConsumerState<SupplierManualDebtDialog>
    with FormValidationMixin<SupplierManualDebtDialog> {
  late final TextEditingController _amount;
  late final TextEditingController _description;
  late final TextEditingController _dateText;

  late final String _clientRequestId;
  late DateTime _date;
  bool _submitting = false;
  bool _descriptionTouched = false;
  String? _error;
  String? _errorDetail;

  int get _balanceMilli => moneyToMilli(widget.supplier.balance) ?? 0;

  int? get _amountMilli => moneyToMilli(_amount.text);

  /// Valid when parsed and strictly positive (zero/negative rejected).
  bool get _amountValid {
    final milli = _amountMilli;
    return milli != null && milli > 0;
  }

  bool get _descriptionValid => _description.text.trim().isNotEmpty;

  bool get _canSubmit => _amountValid && _descriptionValid && !_submitting;

  @override
  void initState() {
    super.initState();
    _amount = TextEditingController();
    _description = TextEditingController();
    _date = DateUtils.dateOnly(DateTime.now());
    _dateText = TextEditingController(text: _dateLabel(_date));
    _clientRequestId =
        'manual-debt-${DateTime.now().microsecondsSinceEpoch}-'
        '${identityHashCode(this)}';
  }

  @override
  void dispose() {
    _amount.dispose();
    _description.dispose();
    _dateText.dispose();
    super.dispose();
  }

  static String _dateLabel(DateTime value) =>
      '${value.year.toString().padLeft(4, '0')}-'
      '${value.month.toString().padLeft(2, '0')}-'
      '${value.day.toString().padLeft(2, '0')}';

  /// Only back-dated entries send `entry_date`: today keeps the server
  /// default so the entry lands naturally at the end of the ledger. A
  /// past date keeps the current time of day so its position inside that
  /// day is deterministic.
  String? _entryDatePayload() {
    final now = DateTime.now();
    final today = DateUtils.dateOnly(now);
    if (!_date.isBefore(today)) return null;
    final local = DateTime(
      _date.year,
      _date.month,
      _date.day,
      now.hour,
      now.minute,
      now.second,
    );
    return local.toUtc().toIso8601String();
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime(2020, 1, 1),
      lastDate: DateTime.now(),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _date = DateUtils.dateOnly(picked);
      _dateText.text = _dateLabel(_date);
      _error = null;
      _errorDetail = null;
    });
  }

  /// Live per-field feedback: positive amount and a non-empty, non-blank
  /// description. The submit button stays disabled until both are valid
  /// (existing behaviour). A changed error raises one localized warning
  /// toast; correcting a field clears its error (and the stale toast).
  void _syncErrors(String loc) {
    final errors = <String, String>{};
    if (_amount.text.trim().isNotEmpty && !_amountValid) {
      errors['amount'] = AppStrings.t('invalid_amount', loc);
    }
    if (_descriptionTouched && !_descriptionValid) {
      errors['description'] =
          AppStrings.t('manual_debt_description_required', loc);
    }
    final previous = Map<String, String>.of(fieldErrors);
    final changed = errors.keys.any((k) => errors[k] != previous[k]);
    if (errors.isEmpty) {
      clearAllFieldErrors();
      return;
    }
    setFieldErrors(errors);
    if (changed) showValidationToast(context, loc, errors);
  }

  Future<void> _submit() async {
    if (!_canSubmit) return;
    setState(() {
      _submitting = true;
      _error = null;
      _errorDetail = null;
    });

    final entryDate = _entryDatePayload();
    final result = await ref.read(supplierPaymentProvider).addManualDebt(
      widget.supplier.id,
      {
        'amount': _amount.text.trim(),
        'note': _description.text.trim(),
        'entry_date': ?entryDate,
        'client_request_id': _clientRequestId,
      },
    );

    if (!mounted) return;
    final (entry, error) = result;
    if (entry != null) {
      Navigator.pop(context, entry);
    } else {
      setState(() {
        _submitting = false;
        _error = error?.message;
        _errorDetail = error?.detail;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final amountM = _amountMilli;
    final int? newBalance =
        amountM != null && amountM > 0 ? _balanceMilli + amountM : null;

    return AlertDialog(
      key: const Key('supplier-manual-debt-dialog'),
      title: Text(
        AppStrings.t('add_manual_debt', loc),
        key: const Key('supplier-manual-debt-title'),
      ),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${widget.supplier.name} · '
                '${AppStrings.t('balance', loc)}: '
                '${bidiIsolateLtr(formatMoney(widget.supplier.balance))}',
                key: const Key('supplier-manual-debt-balance'),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('supplier-manual-debt-amount-field'),
                controller: _amount,
                enabled: !_submitting,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                  LengthLimitingTextInputFormatter(15),
                ],
                decoration: validatedInput(
                  'amount',
                  InputDecoration(
                    labelText: AppStrings.t('amount', loc),
                  ),
                ),
                onChanged: (_) {
                  setState(() {
                    _error = null;
                    _errorDetail = null;
                  });
                  _syncErrors(loc);
                },
              ),
              const SizedBox(height: 8),
              TextField(
                key: const Key('supplier-manual-debt-description-field'),
                controller: _description,
                enabled: !_submitting,
                maxLength: 2000,
                decoration: validatedInput(
                  'description',
                  InputDecoration(
                    labelText: AppStrings.t('manual_debt_description', loc),
                    hintText:
                        AppStrings.t('manual_debt_description_hint', loc),
                    counterText: '',
                  ),
                ),
                onChanged: (_) {
                  _descriptionTouched = true;
                  setState(() {
                    _error = null;
                    _errorDetail = null;
                  });
                  _syncErrors(loc);
                },
              ),
              const SizedBox(height: 8),
              TextField(
                key: const Key('supplier-manual-debt-date-field'),
                readOnly: true,
                enabled: !_submitting,
                controller: _dateText,
                decoration: InputDecoration(
                  labelText: AppStrings.t('manual_debt_date', loc),
                  suffixIcon: IconButton(
                    key: const Key('supplier-manual-debt-date-picker'),
                    icon: const Icon(Icons.calendar_today_outlined),
                    tooltip: AppStrings.t('manual_debt_date', loc),
                    onPressed: _submitting ? null : _pickDate,
                  ),
                ),
              ),
              if (newBalance != null) ...[
                const SizedBox(height: 8),
                Text(
                  '${AppStrings.t('manual_debt_new_balance', loc)}: '
                  '${bidiIsolateLtr(formatMoney(milliToMoney(newBalance)))}',
                  key: const Key('supplier-manual-debt-new-balance'),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  key: const Key('supplier-manual-debt-error'),
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
                if (_errorDetail != null && _errorDetail!.isNotEmpty)
                  Text(
                    _errorDetail!,
                    key: const Key('supplier-manual-debt-error-detail'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const Key('supplier-manual-debt-cancel'),
          onPressed: _submitting ? null : () => Navigator.pop(context),
          child: Text(AppStrings.t('cancel', loc)),
        ),
        ElevatedButton(
          key: const Key('supplier-manual-debt-submit'),
          onPressed: _canSubmit ? _submit : null,
          child: _submitting
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(AppStrings.t('save', loc)),
        ),
      ],
    );
  }
}
