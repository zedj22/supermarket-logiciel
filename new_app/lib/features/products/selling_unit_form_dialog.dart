// Create/edit selling unit dialog (Phase 6).
//
// Fields: name, unit type, multiplier, barcode, selling price, base flag.
// Business rules enforced client-side for UX (server is authoritative):
// - multiplier > 0; base unit multiplier must be 1
// - exactly one base unit (UI only offers the flag when none exists yet)
// - price is independent — never computed from multiplier × base price
// Returns via Navigator.pop on success; shows error inline otherwise.
//
// Staged mode (create-product flow): when [staged] is true Save returns
// the payload map — the product form submits children atomically.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/dialog_keyboard.dart';
import '../../core/error_text.dart';
import '../../core/strings.dart';
import '../../core/toast/app_toast.dart';
import '../../core/validation/form_validation.dart';
import '../../l10n/locale_provider.dart';
import 'models.dart';
import 'products_providers.dart';

const List<String> kSellingUnitTypes = [
  'piece',
  'kg',
  'gram',
  'liter',
  'milliliter',
  'meter',
  'pack',
];

/// Returns:
/// - `staged=true`  → Map payload
/// - `staged=false` → bool success
Future<Object?> showSellingUnitFormDialog(
  BuildContext context, {
  String? productId,
  SellingUnitModel? unit,
  bool canCreateBaseUnit = true,
  bool staged = false,
}) {
  assert(staged || productId != null, 'productId required unless staged');
  return showDialog<Object>(
    context: context,
    builder: (_) => SellingUnitFormDialog(
      productId: productId,
      unit: unit,
      canCreateBaseUnit: canCreateBaseUnit,
      staged: staged,
    ),
  );
}

class SellingUnitFormDialog extends ConsumerStatefulWidget {
  final String? productId;
  final SellingUnitModel? unit;
  final bool canCreateBaseUnit;
  final bool staged;

  const SellingUnitFormDialog({
    super.key,
    this.productId,
    this.unit,
    this.canCreateBaseUnit = true,
    this.staged = false,
  });

  @override
  ConsumerState<SellingUnitFormDialog> createState() =>
      _SellingUnitFormDialogState();
}

class _SellingUnitFormDialogState
    extends ConsumerState<SellingUnitFormDialog>
    with FormValidationMixin<SellingUnitFormDialog> {
  late final TextEditingController _name;
  late final TextEditingController _multiplier;
  late final TextEditingController _barcode;
  late final TextEditingController _price;
  String _unitType = 'piece';
  bool _isBaseUnit = false;
  bool _saving = false;
  String? _error;

  bool get _isEdit => widget.unit != null;

  @override
  void initState() {
    super.initState();
    final u = widget.unit;
    _name = TextEditingController(text: u?.name ?? '');
    _multiplier = TextEditingController(text: u != null ? _trim(u.multiplier) : '1');
    _barcode = TextEditingController(text: u?.barcode ?? '');
    _price = TextEditingController(
      text: u?.sellingPrice != null ? _trim(u!.sellingPrice!) : '',
    );
    _unitType = u?.unitType ?? 'piece';
    _isBaseUnit = u?.isBaseUnit ?? false;
  }

  static String _trim(String value) {
    if (!value.contains('.')) return value;
    return value.replaceFirst(RegExp(r'\.?0+$'), '');
  }

  @override
  void dispose() {
    _name.dispose();
    _multiplier.dispose();
    _barcode.dispose();
    _price.dispose();
    super.dispose();
  }

  Map<String, String> _validateFields(String loc) {
    final errors = <String, String>{};
    if (_name.text.trim().isEmpty) {
      errors['name'] = localizedFieldMessage(
        loc,
        'field_required_named',
        AppStrings.t('selling_unit_name', loc),
      );
    }
    final mult = double.tryParse(_multiplier.text.trim());
    if (mult == null || mult <= 0) {
      errors['multiplier'] = localizedFieldMessage(
        loc,
        'field_must_be_positive',
        AppStrings.t('multiplier', loc),
      );
    } else if (_isBaseUnit && mult != 1) {
      errors['multiplier'] = '${AppStrings.t('base_unit', loc)} = 1';
    }
    final price = _price.text.trim();
    if (price.isNotEmpty) {
      final p = double.tryParse(price);
      if (p == null || p < 0) {
        errors['price'] = localizedFieldMessage(
          loc,
          'field_must_be_non_negative',
          AppStrings.t('price_per_unit', loc),
        );
      }
    }
    return errors;
  }

  Map<String, dynamic> _payload() {
    String? nonEmpty(TextEditingController c) {
      final v = c.text.trim();
      return v.isEmpty ? null : v;
    }

    if (_isEdit) {
      return {
        'name': _name.text.trim(),
        'unit_type': _unitType,
        'multiplier': _multiplier.text.trim(),
        if (nonEmpty(_barcode) != null) 'barcode': nonEmpty(_barcode),
        if (_price.text.trim().isNotEmpty)
          'selling_price': _price.text.trim()
        else
          'selling_price': null,
      };
    }
    return {
      'name': _name.text.trim(),
      'unit_type': _unitType,
      'multiplier': _multiplier.text.trim(),
      if (nonEmpty(_barcode) != null) 'barcode': nonEmpty(_barcode),
      if (_price.text.trim().isNotEmpty)
        'selling_price': _price.text.trim(),
      'is_base_unit': _isBaseUnit,
    };
  }

  Future<void> _submit() async {
    final loc = ref.read(localeProvider).flutterLocale.languageCode;
    final errors = _validateFields(loc);
    if (errors.isNotEmpty) {
      setState(() => _error = errors.values.first);
      // Localized warning keeps the dialog open AND is visible even while
      // the invalid field has scrolled out of the body.
      handleValidationFailure(context, loc, errors);
      return;
    }
    clearAllFieldErrors();
    setState(() {
      _saving = true;
      _error = null;
    });

    final payload = _payload();

    // Staged (create-product): return payload — parent submits atomically.
    if (widget.staged) {
      if (!mounted) return;
      Navigator.pop(context, payload);
      return;
    }

    final notifier = ref.read(sellingUnitsProvider.notifier);
    final error = _isEdit
        ? await notifier.update(widget.productId!, widget.unit!.id, payload)
        : await notifier.create(widget.productId!, payload);

    if (!mounted) return;
    if (error == null) {
      Navigator.pop(context, true);
    } else {
      setState(() {
        _saving = false;
        _error = error;
      });
      AppToast.error(
        context,
        AppStrings.t('save_failed', ref.read(localeProvider).flutterLocale.languageCode),
        detail: sanitizeErrorDetail(error),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final theme = Theme.of(context);

    return AlertDialog(
      key: const Key('selling-unit-form-dialog'),
      title: Text(
        AppStrings.t(_isEdit ? 'edit_selling_unit' : 'add_selling_unit', loc),
      ),
      content: DialogKeyboardScope(
        onPrimaryAction: _submit,
        primaryEnabled: !_saving,
        child: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                key: const Key('selling-unit-name-field'),
                controller: _name,
                decoration: validatedInput(
                  'name',
                  InputDecoration(
                    labelText: AppStrings.t('selling_unit_name', loc),
                  ),
                ),
                onChanged: (_) => clearFieldError('name'),
                autofocus: true,
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      key: const Key('selling-unit-type-field'),
                      isExpanded: true,
                      initialValue: _unitType,
                      decoration: InputDecoration(
                        labelText: AppStrings.t('unit', loc),
                      ),
                      items: [
                        for (final t in kSellingUnitTypes)
                          DropdownMenuItem(
                            value: t,
                            child: Text(AppStrings.unitLabel(t, loc)),
                          ),
                      ],
                      onChanged: (v) {
                        if (v != null) setState(() => _unitType = v);
                      },
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextField(
                      key: const Key('selling-unit-multiplier-field'),
                      controller: _multiplier,
                      keyboardType:
                          const TextInputType.numberWithOptions(decimal: true),
                      decoration: validatedInput(
                        'multiplier',
                        InputDecoration(
                          labelText: AppStrings.t('multiplier', loc),
                          helperText: AppStrings.t('multiplier_hint', loc),
                        ),
                      ),
                      onChanged: (_) => clearFieldError('multiplier'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('selling-unit-barcode-field'),
                controller: _barcode,
                decoration: InputDecoration(
                  labelText: AppStrings.t('barcode', loc),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('selling-unit-price-field'),
                controller: _price,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: validatedInput(
                  'price',
                  InputDecoration(
                    labelText: AppStrings.t('price_per_unit', loc),
                    helperText: AppStrings.t('inherit_price', loc),
                  ),
                ),
                onChanged: (_) => clearFieldError('price'),
              ),
              if (!_isEdit && widget.canCreateBaseUnit) ...[
                const SizedBox(height: 8),
                CheckboxListTile(
                  key: const Key('selling-unit-base-checkbox'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text(AppStrings.t('is_base_unit', loc)),
                  value: _isBaseUnit,
                  onChanged: (v) {
                    clearFieldError('multiplier');
                    setState(() {
                      _isBaseUnit = v ?? false;
                      if (_isBaseUnit) _multiplier.text = '1';
                    });
                  },
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  key: const Key('selling-unit-form-error'),
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ],
            ],
          ),
        ),
      ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context, false),
          child: Text(AppStrings.t('cancel', loc)),
        ),
        ElevatedButton(
          key: const Key('selling-unit-form-submit'),
          onPressed: _saving ? null : _submit,
          child: Text(AppStrings.t('save', loc)),
        ),
      ],
    );
  }
}
