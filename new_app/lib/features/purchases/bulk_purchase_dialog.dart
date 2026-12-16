// Bulk purchase for products that already exist in the catalog.
//
// Products are often added straight to the catalog (price, cost, maybe an
// opening quantity) with no supplier and no purchase invoice. This dialog
// builds ONE purchase document for a multi-selection of them, reusing the
// existing purchase infrastructure end to end: the same `POST
// /purchases` payload, the same draft / receive lifecycle, the same
// selling-price-at-receipt policy and the same supplier ledger.
//
// Per-line stock switch — the important part
// ------------------------------------------
// Every line owns an independent "Add quantity to stock" checkbox, ON by
// default (a staged product reaches inventory unless the operator opts it
// out).
//   * checked   -> the line is on the invoice AND its quantity reaches
//                  inventory exactly once, at posting;
//   * unchecked -> the line stays on the invoice (quantity, unit cost and
//                  line total are part of the totals, the history and the
//                  payable) but posts no stock movement, no PMP change and
//                  no valuation change.
//
// Two GLOBAL controls sit above the lines and are deliberately different
// affordances:
//   * "Fill quantities with current stock" is pure convenience — it only
//     writes each line's OWN stock quantity into its quantity field (or
//     clears it). It never touches costs, prices, stock switches, supplier
//     or note, and it can never change inventory.
//   * "Add all products to stock" starts CHECKED — a new invoice stages its
//     products in stock — and flips the per-line stock switch on every
//     staged line. Individual lines stay editable afterwards, and the global
//     box is checked only when EVERY staged line is checked.
//
// Validation is per field: an invalid quantity, unit cost, selling price or
// payment paints ONLY its own input (red border, subtle red fill, message
// directly under the field) and the highlight disappears as soon as the
// value is corrected.
//
// Each line also opens the shared read-only purchase history dialog for
// that one product, without leaving (or resetting) the invoice.
// The flag is sent as `affects_inventory` and stored on the line; the
// backend enforces it at receipt/reversal. Nothing here is a UI-only
// switch, and Flutter never computes PMP — the totals below are display
// arithmetic on integer milli values.
//
// Optional supplier payment
// -------------------------
// "Amount paid to supplier" is a single OPTIONAL money field next to the
// invoice total. It is sent through the EXISTING purchase contract as
// `paid` — the same field, validation and posting the single-line editor
// uses — so no second payment mechanism exists:
//   * empty      -> `paid: "0"`: an unpaid invoice. The backend books the
//                   whole total as the supplier payable at receipt and
//                   records no payment anywhere (there is no cash-box or
//                   payment row to create);
//   * an amount  -> stored on the document; receipt books
//                   `max(total - paid, 0)` as the payable, so the remainder
//                   is exactly what is still owed to the supplier;
//   * overpaid   -> the payable clamps at 0. The excess stays on the
//                   document as information only: it is NEVER posted as a
//                   supplier advance, credit or any other supplier balance;
//   * the trailing icon in the field fills it with the CURRENT invoice
//                   total (the live total of the staged lines);
//   * draft      -> the amount is kept on the draft header only. It is
//                   never posted before the existing receive step, which
//                   is the only place a payable is created.
// A supplier-less invoice still accepts an amount: the backend books no
// payable at all (there is no supplier ledger account), so the UI says so
// instead of inventing a payee. Paid never touches stock, PMP, valuation
// or selling prices.
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/colors.dart';
import '../../core/dialog_keyboard.dart';
import '../../core/error_text.dart';
import '../../core/numeric_text.dart';
import '../../core/responsive/responsive.dart';
import '../../core/strings.dart';
import '../../core/toast/app_toast.dart';
import '../../l10n/locale_provider.dart';
import '../auth/auth_provider.dart';
import '../products/models.dart';
import '../products/product_form_dialog.dart';
import '../suppliers/supplier_form_dialog.dart';
import 'purchase_history_dialog.dart';
import 'purchase_multi_picker.dart';
import 'purchase_models.dart';
import 'purchase_pickers.dart';
import 'purchase_success_toast.dart';
import 'purchases_providers.dart';

/// Plain quantity text from a catalog decimal string.
///
/// The API sends stock as `12.000`; the quantity field wants `12`. Zero is
/// a REAL value (an empty shelf), so it renders as `0` rather than an
/// empty field: the operator sees what autofill used, and the existing
/// `qty > 0` validation still refuses to post it.
String _shortDraftDate(DateTime? value) {
  if (value == null) return '';
  final m = value.month.toString().padLeft(2, '0');
  final d = value.day.toString().padLeft(2, '0');
  return '${value.year}-$m-$d';
}

String stockQuantityText(String raw) {
  final milli = qtyToMilli(raw.trim());
  if (milli == null) return formatMoneyPlain(raw);
  final whole = milli ~/ 1000;
  final fraction = milli % 1000;
  if (fraction == 0) return '$whole';
  final digits = fraction
      .toString()
      .padLeft(3, '0')
      .replaceFirst(RegExp(r'0+$'), '');
  return '$whole.$digits';
}

/// A profit percentage as displayed on a line: `50%`, `33.3%`, `−20%`.
///
/// At most one decimal (a trailing `.0` is dropped) and the typographic
/// minus the rest of the app uses for negatives. The value is markup on the
/// purchase cost — `(selling − cost) / cost × 100` — and is display-only: the
/// API receives the cost and the selling price, never a percentage.
String formatProfitPercent(double percent) {
  final rounded = double.parse(percent.abs().toStringAsFixed(1));
  final digits = rounded == rounded.roundToDouble()
      ? rounded.toStringAsFixed(0)
      : rounded.toStringAsFixed(1);
  final sign = percent < 0 && rounded != 0 ? '−' : '';
  return '$sign$digits%';
}

Future<void> showBulkPurchaseDialog(
  BuildContext context, {
  PurchaseModel? draft,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => BulkPurchaseDialog(draft: draft),
  );
}

/// One staged line: the picked product plus its editable fields.
class _BulkLine {
  final ProductModel product;
  final TextEditingController quantity;
  final TextEditingController unitCost;
  final TextEditingController sellingPrice;

  /// Restored from a persisted draft line: variant the line targets (if
  /// any) and the purchase unit selection (id, snapshot name, multiplier).
  final String? variantId;
  String? purchaseUnitId;
  String? purchaseUnitName;
  String? unitMultiplier;

  /// Independent per-line stock switch (default: ON — a staged product
  /// reaches stock unless the operator opts it out).
  bool addsStock = true;

  _BulkLine({
    required this.product,
    required this.quantity,
    required this.unitCost,
    required this.sellingPrice,
    this.variantId,
    this.purchaseUnitId,
    this.purchaseUnitName,
    this.unitMultiplier,
  });

  /// Prefills from the PRODUCT'S OWN values — never from another
  /// product's history. A missing/zero cost or price is left empty
  /// (0 means "not configured" in the catalog model) instead of being
  /// silently replaced by an unrelated figure.
  factory _BulkLine.forProduct(ProductModel product) {
    final cost = moneyToMilli(product.cost);
    final price = moneyToMilli(product.price);
    return _BulkLine(
      product: product,
      quantity: TextEditingController(),
      unitCost: TextEditingController(
        text: cost == null || cost == 0 ? '' : formatMoneyPlain(product.cost),
      ),
      sellingPrice: TextEditingController(
        text: price == null || price == 0
            ? ''
            : formatMoneyPlain(product.price),
      ),
    );
  }

  /// Restores a staged line from a persisted draft: every stored value is
  /// kept verbatim (quantity in document units, cost per document unit,
  /// selling-price snapshot, unit/variant selection and stock switch).
  /// Missing snapshot values stay empty (never invented).
  factory _BulkLine.fromDraftLine(PurchaseLineModel line) {
    final product = ProductModel(
      id: line.productId,
      name: line.productName,
      barcode: line.productBarcode,
      sku: line.productSku,
      unit: line.productUnit,
    );
    final staged = _BulkLine(
      product: product,
      quantity: TextEditingController(text: stockQuantityText(line.quantity)),
      unitCost: TextEditingController(text: formatMoneyPlain(line.unitCost)),
      sellingPrice: TextEditingController(
        text: line.sellingPrice == null
            ? ''
            : formatMoneyPlain(line.sellingPrice!),
      ),
      variantId: line.variantId,
      purchaseUnitId: line.purchaseUnitId,
      purchaseUnitName: line.purchaseUnitName,
      unitMultiplier: line.unitMultiplier,
    );
    staged.addsStock = line.affectsInventory;
    return staged;
  }

  /// Display-only line total (quantity × unit cost), integer milli math.
  int get lineTotalMilli {
    final q = qtyToMilli(quantity.text.trim());
    final c = moneyToMilli(unitCost.text.trim());
    if (q == null || c == null) return 0;
    return (q * c + 500) ~/ 1000;
  }

  String get lineTotal => milliToMoney(lineTotalMilli);

  /// Parsed unit cost, or null while the field is empty/invalid.
  int? get costMilli => moneyToMilli(unitCost.text.trim());

  /// Parsed selling price, or null while the field is empty.
  int? get priceMilli => moneyToMilli(sellingPrice.text.trim());

  /// Base-unit cost in milli: a package line's `unitCost` is per document
  /// unit, so the per-base-unit comparison divides by the multiplier.
  int? get baseCostMilli => baseUnitCostMilli(costMilli, unitMultiplier);

  /// Profit per BASE unit (selling − base cost) in milli, or null when
  /// either figure is missing.
  int? get profitMilli {
    final cost = baseCostMilli;
    final price = priceMilli;
    if (cost == null || price == null) return null;
    return price - cost;
  }

  /// Quantity this line would add to stock, in the product's base unit
  /// (document quantity × purchase-unit multiplier when one is selected).
  int get baseQtyMilli {
    final raw = quantity.text.trim();
    final q = qtyToMilli(raw);
    if (q == null) return 0;
    final multiplier = unitMultiplier;
    if (purchaseUnitId == null &&
        (multiplier == null || multiplier.trim().isEmpty)) {
      return q;
    }
    return baseQtyEquivalentMilli(raw, multiplier) ?? q;
  }

  void dispose() {
    quantity.dispose();
    unitCost.dispose();
    sellingPrice.dispose();
  }

  /// One `POST /purchases` line — the same payload shape the single-line
  /// editor produces, plus the stock switch when it is turned off and the
  /// restored variant / purchase-unit selections.
  Map<String, dynamic> toPayload() {
    return DraftLine(
      productId: product.id,
      productName: product.name,
      variantId: variantId,
      purchaseUnitId: purchaseUnitId,
      purchaseUnitName: purchaseUnitName,
      multiplier: unitMultiplier,
      quantity: quantity.text.trim(),
      unitCost: unitCost.text.trim(),
      sellingPrice: sellingPrice.text.trim().isEmpty
          ? null
          : sellingPrice.text.trim(),
      affectsInventory: addsStock,
    ).toPayload();
  }
}

class BulkPurchaseDialog extends ConsumerStatefulWidget {
  const BulkPurchaseDialog({super.key, this.draft});

  /// Existing draft opened for editing. Null = the normal new-purchase
  /// window. When set, saving updates THIS record (`PUT /purchases/{id}`),
  /// never creating a second draft.
  final PurchaseModel? draft;

  bool get isEditingDraft => draft != null;

  @override
  ConsumerState<BulkPurchaseDialog> createState() => _BulkPurchaseDialogState();
}

class _BulkPurchaseDialogState extends ConsumerState<BulkPurchaseDialog> {
  final List<_BulkLine> _lines = [];
  final TextEditingController _note = TextEditingController();
  final TextEditingController _discount = TextEditingController();

  /// Optional amount paid to the supplier, as typed (`''` = not paid yet).
  /// Empty is NEVER read as a full payment: it means "unpaid".
  final TextEditingController _paid = TextEditingController();

  /// Explicit accounting choice for the unpaid remainder:
  /// TRUE (default — the "do not register the remaining balance as supplier
  /// payable" box opens UNCHECKED) books the positive remainder as a
  /// supplier payable at receipt. FALSE leaves the total/paid/remaining
  /// exactly as entered but creates no payable in the supplier ledger.
  bool _registersPayable = true;

  /// Global stock intent for the lines staged NEXT: it starts ON (a new
  /// invoice adds its products to inventory) and follows the global switch,
  /// so an operator who unchecks it keeps staging financial-only lines.
  bool _stockIntent = true;

  /// Per-field validation messages, keyed like `line-0-qty` / `paid`.
  /// Each message is rendered under ITS OWN field only, so one error never
  /// paints unrelated inputs.
  Map<String, String> _fieldErrors = const {};

  String? _supplierId;
  String? _supplierName;

  /// True while the existing supplier form is open/creating, so a second
  /// tap can never start a parallel creation.
  bool _addingSupplier = false;

  late final String _clientRequestId;

  /// Version this editor sends as `expected_version`. It advances after our
  /// own successful PUT so a retry after a failed receive is not rejected as
  /// a stale edit.
  int _expectedVersion = 1;
  bool _saving = false;
  String? _error;
  String? _errorDetail;

  @override
  void initState() {
    super.initState();
    _clientRequestId =
        '${DateTime.now().microsecondsSinceEpoch}-${identityHashCode(this)}';
    final draft = widget.draft;
    if (draft != null) {
      // Restore every persisted draft field in the SAME creation window.
      _expectedVersion = draft.version;
      _supplierId = draft.supplierId;
      _supplierName = draft.supplierName ?? draft.supplierId;
      _note.text = draft.note ?? '';
      final paidMilli = moneyToMilli(draft.paid);
      _paid.text = (paidMilli == null || paidMilli == 0)
          ? ''
          : formatMoneyPlain(draft.paid);
      final discountMilli = moneyToMilli(draft.discount);
      _discount.text = (discountMilli == null || discountMilli == 0)
          ? ''
          : formatMoneyPlain(draft.discount);
      _registersPayable = draft.registersPayable;
      for (final line in draft.lines) {
        _lines.add(_BulkLine.fromDraftLine(line));
      }
      _stockIntent = _lines.isEmpty
          ? true
          : _lines.every((line) => line.addsStock);
    }
  }

  @override
  void dispose() {
    for (final line in _lines) {
      line.dispose();
    }
    _note.dispose();
    _discount.dispose();
    _paid.dispose();
    super.dispose();
  }

  // ── Document totals (display only) ───────────────────────────────────

  int get _subtotalMilli {
    var sum = 0;
    for (final line in _lines) {
      sum += line.lineTotalMilli;
    }
    return sum;
  }

  /// Parsed invoice discount, or null while empty/unparsable.
  int? get _discountMilli {
    final raw = _discount.text.trim();
    if (raw.isEmpty) return null;
    return moneyToMilli(raw);
  }

  int get _discountEffectiveMilli => _discountMilli ?? 0;

  /// Document total after the invoice discount (never negative).
  int get _invoiceTotalMilli =>
      math.max(0, _subtotalMilli - _discountEffectiveMilli);

  /// Parsed payment amount, or null when the field is empty/unparsable.
  int? get _paidMilli {
    final raw = _paid.text.trim();
    if (raw.isEmpty) return null;
    return moneyToMilli(raw);
  }

  /// What the invoice records as paid: an empty field is 0, never the total.
  int get _paidEffectiveMilli => _paidMilli ?? 0;

  /// `max(total - paid, 0)`: the supplier payable is never negative, so an
  /// exact payment and an overpayment both leave a zero remainder.
  int get _remainingMilli =>
      math.max(0, _invoiceTotalMilli - _paidEffectiveMilli);

  /// paid - total, clamped at 0: the excess over the invoice total.
  /// Display information ONLY — the backend books no supplier advance,
  /// credit or other balance from it.
  int get _overpaidMilli =>
      math.max(0, _paidEffectiveMilli - _invoiceTotalMilli);

  bool get _isOverpaid => _overpaidMilli > 0;

  String get _paymentStatusKey {
    if (_paidEffectiveMilli <= 0) return 'bulk_purchase_payment_unpaid';
    if (_isOverpaid) return 'bulk_purchase_payment_overpaid';
    if (_remainingMilli == 0) return 'bulk_purchase_payment_paid';
    return 'bulk_purchase_payment_partial';
  }

  int get _stockLines => _lines.where((line) => line.addsStock).length;

  int get _financialOnlyLines => _lines.length - _stockLines;

  /// Sum of the quantities that will actually reach inventory. Each value
  /// is already in its product's BASE unit (the bulk flow records base
  /// quantities), so the figure is a raw base-unit sum — the dialog labels
  /// it as such rather than implying one shared unit.
  int get _stockQtyMilli {
    var sum = 0;
    for (final line in _lines) {
      if (line.addsStock) sum += line.baseQtyMilli;
    }
    return sum;
  }

  // ── Validation / payload ─────────────────────────────────────────────

  /// Every invalid field, keyed by its own position in the form.
  ///
  /// The rules are unchanged (quantity > 0, a parsable non-negative unit
  /// cost, an optional parsable selling price, an optional parsable
  /// payment); only the reporting is per field, so each message can sit
  /// under — and highlight — exactly the input that carries it.
  Map<String, String> _fieldValidation(String loc) {
    final errors = <String, String>{};
    for (var i = 0; i < _lines.length; i++) {
      final line = _lines[i];
      final qty = qtyToMilli(line.quantity.text.trim());
      if (qty == null || qty <= 0) {
        errors['line-$i-qty'] = AppStrings.t('invalid_qty', loc);
      }
      if (moneyToMilli(line.unitCost.text.trim()) == null) {
        errors['line-$i-cost'] = AppStrings.t('invalid_amount', loc);
      }
      final price = line.sellingPrice.text.trim();
      if (price.isNotEmpty && moneyToMilli(price) == null) {
        errors['line-$i-price'] = AppStrings.t('invalid_amount', loc);
      }
      // Purchase-unit (package) lines require a whole document quantity —
      // the same rule the backend enforces for package lines.
      if (line.purchaseUnitId != null &&
          qty != null &&
          qty > 0 &&
          !isWholeQty(line.quantity.text.trim())) {
        errors['line-$i-qty'] = AppStrings.t('purchase_line_invalid', loc);
      }
    }
    final discount = _discount.text.trim();
    if (discount.isNotEmpty) {
      final discountMilli = moneyToMilli(discount);
      if (discountMilli == null) {
        errors['discount'] = AppStrings.t('invalid_amount', loc);
      } else if (discountMilli > _subtotalMilli) {
        errors['discount'] = AppStrings.t('discount_exceeds_subtotal', loc);
      }
    }
    // Payment is optional, but when entered it must be a valid non-negative
    // amount. Any amount is allowed — an excess over the total is a
    // legitimate overpayment (supplier advance), never an error.
    final paid = _paid.text.trim();
    if (paid.isNotEmpty && moneyToMilli(paid) == null) {
      errors['paid'] = AppStrings.t('invalid_amount', loc);
    }
    return errors;
  }

  String? _validate(String loc) {
    // Supplier is optional: a supplier-less purchase is a valid document
    // with no payable, exactly like the single-line editor.
    if (_lines.isEmpty) return AppStrings.t('bulk_purchase_empty', loc);
    final errors = _fieldValidation(loc);
    return errors.isEmpty ? null : errors.values.first;
  }

  /// Re-checks only the fields already flagged, so a corrected value loses
  /// its highlight at once while untouched inputs are never flagged here.
  void _onFieldChanged() {
    final loc = ref.read(localeProvider).flutterLocale.languageCode;
    final fresh = _fieldErrors.isEmpty
        ? const <String, String>{}
        : _fieldValidation(loc);
    final next = <String, String>{
      for (final key in _fieldErrors.keys)
        if (fresh[key] != null) key: fresh[key]!,
    };
    setState(() {
      _fieldErrors = next;
      _error = next.isEmpty ? null : next.values.first;
      _errorDetail = null;
    });
  }

  /// One invoice field's decoration.
  ///
  /// An invalid field gets the design system's error tone — a red border, a
  /// subtle red fill and its message directly under the field — and nothing
  /// else on the form changes.
  InputDecoration _fieldDecoration(
    ThemeData theme, {
    required String label,
    String? errorText,
    Key? errorKey,
    String? suffixText,
    Widget? suffixIcon,
  }) {
    final invalid = errorText != null;
    final errorColor = theme.colorScheme.error;
    OutlineInputBorder errorBorder() => OutlineInputBorder(
      borderRadius: BorderRadius.circular(6),
      borderSide: BorderSide(color: errorColor, width: 1.2),
    );
    return InputDecoration(
      labelText: label,
      suffixText: suffixText,
      suffixIcon: suffixIcon,
      isDense: true,
      filled: invalid,
      fillColor: invalid ? errorColor.withValues(alpha: 0.06) : null,
      border: invalid ? errorBorder() : null,
      enabledBorder: invalid ? errorBorder() : null,
      focusedBorder: invalid ? errorBorder() : null,
      error: invalid
          ? Text(
              errorText,
              key: errorKey,
              style: theme.textTheme.bodySmall?.copyWith(color: errorColor),
            )
          : null,
    );
  }

  Map<String, dynamic> _payload({required bool receive}) {
    final note = _note.text.trim();
    return {
      'supplier_id': _supplierId,
      'lines': [for (final line in _lines) line.toPayload()],
      'discount': _discountMilli == null ? '0' : _discount.text.trim(),
      // Empty means "nothing paid yet" — the existing contract's unpaid
      // document (paid 0), never an invented full payment.
      'paid': _paidMilli == null ? '0' : _paid.text.trim(),
      // The invoice total is never rewritten by this choice: only whether
      // the unpaid remainder becomes a supplier payable.
      'registers_payable': _registersPayable,
      if (note.isNotEmpty) 'note': note,
      'receive': receive,
      'client_request_id': _clientRequestId,
    };
  }

  /// `PUT /purchases/{id}` body — updates the SAME draft record.
  ///
  /// Never sends `receive` / `client_request_id` (update-only contract).
  /// `expected_version` carries the version the draft was opened at so a
  /// newer edit from another window/user is rejected (409) instead of
  /// silently overwritten. `note` is always sent (null clears it).
  Map<String, dynamic> _updatePayload() {
    final note = _note.text.trim();
    return {
      'supplier_id': _supplierId,
      'lines': [for (final line in _lines) line.toPayload()],
      'discount': _discountMilli == null ? '0' : _discount.text.trim(),
      'paid': _paidMilli == null ? '0' : _paid.text.trim(),
      'registers_payable': _registersPayable,
      'note': note.isEmpty ? null : note,
      'expected_version': _expectedVersion,
    };
  }

  /// Lets the operator switch a restored/edited line between base unit and
  /// the product's active purchase units (same endpoint as the single-line
  /// editor). Changing the unit updates the document unit + multiplier;
  /// quantity/cost stay as typed and are validated against the new unit.
  Future<void> _pickLineUnit(_BulkLine line, String loc) async {
    if (_saving) return;
    List<PurchaseUnitModel> units = const [];
    try {
      final dio = ref.read(apiClientProvider).dio;
      final response = await dio.get(
        '/api/v1/products/${line.product.id}/purchase-units',
        queryParameters: {'include_archived': false},
      );
      final data = response.data as Map<String, dynamic>? ?? const {};
      units = (data['items'] as List<dynamic>? ?? const [])
          .map((e) => PurchaseUnitModel.fromJson(e as Map<String, dynamic>))
          .where((u) => !u.isArchived)
          .toList();
    } catch (_) {
      units = const [];
    }
    if (!mounted) return;
    // Keep the restored unit selectable even if it was archived server-side
    // (the draft still references it and progress must not be lost).
    if (line.purchaseUnitId != null &&
        !units.any((u) => u.id == line.purchaseUnitId)) {
      units = [
        ...units,
        PurchaseUnitModel(
          id: line.purchaseUnitId!,
          productId: line.product.id,
          name: line.purchaseUnitName ?? line.purchaseUnitId!,
          multiplier: line.unitMultiplier ?? '1',
          isArchived: true,
        ),
      ];
    }
    final chosen = await showDialog<String?>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        key: const Key('bulk-purchase-unit-picker'),
        title: Text(AppStrings.t('purchase_unit', loc)),
        children: [
          SimpleDialogOption(
            key: const Key('bulk-purchase-unit-base'),
            onPressed: () => Navigator.pop(dialogContext, ''),
            child: Text(AppStrings.t('base_unit', loc)),
          ),
          for (final unit in units)
            SimpleDialogOption(
              key: Key('bulk-purchase-unit-option-${unit.id}'),
              onPressed: () => Navigator.pop(dialogContext, unit.id),
              child: Text('${unit.name} ×${unit.multiplier}'),
            ),
        ],
      ),
    );
    if (chosen == null || !mounted) return; // cancelled
    setState(() {
      if (chosen.isEmpty) {
        line.purchaseUnitId = null;
        line.purchaseUnitName = null;
        line.unitMultiplier = null;
      } else {
        final unit = units.firstWhere((u) => u.id == chosen);
        line.purchaseUnitId = unit.id;
        line.purchaseUnitName = unit.name;
        line.unitMultiplier = unit.multiplier;
      }
      _error = null;
      _errorDetail = null;
    });
  }

  // ── Selection ────────────────────────────────────────────────────────

  Future<void> _addProducts() async {
    final picked = await showPurchaseProductMultiPicker(
      context,
      excludeIds: {for (final line in _lines) line.product.id},
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    // New lines inherit the CURRENT global intent: a fresh invoice stages
    // them in stock (the switch starts checked), and an operator who turned
    // it off keeps staging financial-only lines.
    final allStock = _stockIntent;
    setState(() {
      for (final product in picked) {
        if (_lines.any((line) => line.product.id == product.id)) continue;
        final line = _BulkLine.forProduct(product);
        line.addsStock = allStock;
        if (_quantityAutofill) {
          line.quantity.text = stockQuantityText(product.quantity);
        }
        _lines.add(line);
      }
      _error = null;
      _errorDetail = null;
    });
  }

  /// Quick-create a product from INSIDE the purchase workflow.
  ///
  /// The form opens in purchase mode: selling price, cost and quantity may
  /// be left empty because those figures belong to the purchase line, not
  /// to the catalog row. The new product is staged immediately (its line
  /// starts with empty quantity/cost/price) and every already-staged line
  /// keeps its unsaved edits. Creating a product posts no purchase, no
  /// stock movement, no PMP change and no catalog price change.
  Future<void> _addNewProduct() async {
    final created = await showProductFormDialog(context, purchaseMode: true);
    if (created == null || !mounted) return;
    if (_lines.any((line) => line.product.id == created.id)) return;
    setState(() {
      final line = _BulkLine.forProduct(created);
      line.addsStock = _stockIntent;
      if (_quantityAutofill) {
        line.quantity.text = stockQuantityText(created.quantity);
      }
      _lines.add(line);
      _error = null;
      _errorDetail = null;
    });
  }

  /// Global quantity autofill MODE — convenience only.
  ///
  /// It is a mode, not a live binding:
  ///   * switching it ON writes every line's OWN current stock into its
  ///     quantity field (a manual entry made before that is overwritten —
  ///     that is exactly what "fill from stock" means);
  ///   * switching it OFF clears every quantity field;
  ///   * editing a quantity by hand afterwards leaves the mode untouched,
  ///     so OFF then ON returns every line to its own stock quantity.
  /// Costs, selling prices, per-line stock switches, supplier and note are
  /// never read or written here, and inventory is never touched.
  bool _quantityAutofill = false;

  /// The global stock switch reflects the LINES: checked only when every
  /// staged line is checked (mixed and all-off both read as unchecked).
  bool get _allLinesAddStock =>
      _lines.isNotEmpty && _lines.every((line) => line.addsStock);

  /// Before the first line is staged the switch shows the INTENT, so a new
  /// invoice opens with "Add all products to stock" already checked.
  bool get _globalStockValue =>
      _lines.isEmpty ? _stockIntent : _allLinesAddStock;

  void _toggleQuantityAutofill(bool value) {
    setState(() {
      _quantityAutofill = value;
      for (final line in _lines) {
        line.quantity.text = value
            ? stockQuantityText(line.product.quantity)
            : '';
      }
      _error = null;
      _errorDetail = null;
    });
  }

  void _toggleAllStock(bool value) {
    setState(() {
      _stockIntent = value;
      for (final line in _lines) {
        line.addsStock = value;
      }
      _error = null;
      _errorDetail = null;
    });
  }

  /// Fills the payment field with the CURRENT invoice total, so the
  /// operator settles the invoice in one tap. The total is the live sum of
  /// the staged lines (quantities, unit costs, added/removed lines), never a
  /// cached figure; the field keeps its canonical money format and the
  /// payment/remaining summaries update in the same frame.
  void _fillPaidWithTotal() {
    setState(() {
      _paid.text = milliToMoney(_invoiceTotalMilli);
      _paid.selection = TextSelection.collapsed(offset: _paid.text.length);
    });
    // A previously flagged payment error disappears with the valid value.
    _onFieldChanged();
  }

  /// Removes one line. Every OTHER line keeps its unsaved edits — no state
  /// is rebuilt from the server here.
  void _removeLine(int index) {
    setState(() {
      _lines.removeAt(index).dispose();
      // Line keys are positional: drop them rather than point at the line
      // that just moved into this slot.
      _fieldErrors = const {};
      _error = null;
      _errorDetail = null;
    });
  }

  Future<void> _pickSupplier() async {
    final supplier = await showPurchaseSupplierPicker(context);
    if (supplier == null || !mounted) return;
    setState(() {
      _supplierId = supplier.id;
      _supplierName = supplier.name;
      _error = null;
      _errorDetail = null;
    });
  }

  /// Quick-add a supplier without leaving the invoice.
  ///
  /// This opens the SAME supplier form the Suppliers screen uses — its
  /// fields, validation, payload and save/error handling are untouched and
  /// nothing supplier-related is reimplemented here. On a successful create
  /// the form returns the new supplier (and has already refreshed the
  /// suppliers list, which is also why the picker sees it immediately), so
  /// it is selected in place. Every staged line, quantity, unit cost,
  /// selling price, stock switch, payment amount and note is preserved:
  /// this method only writes the supplier link. A cancelled form returns
  /// null and changes nothing.
  Future<void> _quickAddSupplier() async {
    // One creation at a time: a second tap while the form is open (or while
    // the invoice itself is posting) is ignored.
    if (_saving || _addingSupplier) return;
    setState(() {
      _addingSupplier = true;
      _error = null;
      _errorDetail = null;
    });
    final created = await showSupplierFormDialog(context);
    if (!mounted) return;
    setState(() {
      _addingSupplier = false;
      if (created != null) {
        _supplierId = created.id;
        _supplierName = created.name;
      }
    });
  }

  void _clearSupplier() {
    setState(() {
      _supplierId = null;
      _supplierName = null;
    });
  }

  // ── Actions ──────────────────────────────────────────────────────────

  /// Posting confirmation when part of the invoice will not reach stock.
  /// The financial record is still complete, but the operator must know
  /// that those lines leave inventory untouched.
  Future<bool> _confirmPartialStock(String loc) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('bulk-purchase-confirm'),
        title: Text(AppStrings.t('bulk_purchase_confirm_title', loc)),
        content: Text(AppStrings.t('bulk_purchase_confirm_body', loc)),
        actions: [
          TextButton(
            key: const Key('bulk-purchase-confirm-cancel'),
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(AppStrings.t('cancel', loc)),
          ),
          ElevatedButton(
            key: const Key('bulk-purchase-confirm-ok'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(AppStrings.t('confirm', loc)),
          ),
        ],
      ),
    );
    return result == true;
  }

  Future<void> _submit({required bool receive}) async {
    if (_saving) return;
    final loc = ref.read(localeProvider).flutterLocale.languageCode;
    final validation = _validate(loc);
    if (validation != null) {
      setState(() {
        _fieldErrors = _fieldValidation(loc);
        _error = validation;
        _errorDetail = null;
      });
      AppToast.warning(context, validation);
      return;
    }
    if (receive && _financialOnlyLines > 0) {
      final confirmed = await _confirmPartialStock(loc);
      if (!confirmed || !mounted) return;
    }

    setState(() {
      _saving = true;
      _fieldErrors = const {};
      _error = null;
      _errorDetail = null;
    });

    final notifier = ref.read(purchasesProvider.notifier);
    if (widget.isEditingDraft) {
      final draft = widget.draft!;
      // Same draft record: PUT /purchases/{id}. No stock, no ledger entry
      // — the backend keeps every draft update side-effect free.
      final updateError = await notifier.update(draft.id, _updatePayload());
      if (!mounted) return;
      if (updateError != null) {
        setState(() {
          _saving = false;
          _error = updateError.message;
          _errorDetail = updateError.detail;
        });
        AppToast.error(
          context,
          updateError.message,
          detail: sanitizeErrorDetail(updateError.detail),
        );
        return;
      }
      // The server bumps the version once per successful draft PUT; keep
      // the local guard in step for a retry if receive then fails.
      _expectedVersion += 1;
      if (receive) {
        // Finalization goes through the existing receive endpoint: atomic,
        // idempotent state guard, stock + payable posted exactly once.
        final receiveError = await notifier.receive(draft.id);
        if (!mounted) return;
        if (receiveError != null) {
          setState(() {
            _saving = false;
            _error = receiveError.message;
            _errorDetail = receiveError.detail;
          });
          AppToast.error(
            context,
            receiveError.message,
            detail: sanitizeErrorDetail(receiveError.detail),
          );
          return;
        }
      }
      if (!context.mounted) return;
      final rootContext = Navigator.of(context).context;
      Navigator.pop(context);
      showPurchaseSuccessToast(
        rootContext,
        message: AppStrings.t(
          receive ? 'purchase_received' : 'purchase_draft_saved',
          loc,
        ),
        invoiceNumber: draft.invoiceNumber,
        loc: loc,
        toastKey: const Key('bulk-purchase-success-toast'),
        printActionKey: const Key('bulk-purchase-print-action'),
        purchaseId: draft.id,
      );
      return;
    }

    final (purchase, error) = await notifier.create(_payload(receive: receive));
    if (!mounted) return;
    if (error != null) {
      setState(() {
        _saving = false;
        _error = error.message;
        _errorDetail = error.detail;
      });
      AppToast.error(
        context,
        error.message,
        detail: sanitizeErrorDetail(error.detail),
      );
      return;
    }
    // The Navigator's own context survives this dialog, so the toast's
    // print action can still open the preview after the dialog is gone.
    if (!context.mounted) return;
    final rootContext = Navigator.of(context).context;
    final purchaseId = purchase?.id;
    Navigator.pop(context);
    showPurchaseSuccessToast(
      rootContext,
      message: AppStrings.t(
        receive ? 'purchase_received' : 'purchase_draft_saved',
        loc,
      ),
      invoiceNumber: purchase?.invoiceNumber,
      loc: loc,
      toastKey: const Key('bulk-purchase-success-toast'),
      printActionKey: const Key('bulk-purchase-print-action'),
      purchaseId: purchaseId,
    );
  }

  // ── Build ────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final theme = Theme.of(context);
    // Taller window => taller body, so the two global controls and the
    // payment block (whose "no payable" hint is shown by default) never
    // squeeze the line list out of the dialog. On a 1280x720 laptop the body
    // keeps every fixed row and still leaves the line list its own room.
    final bodyHeight = math.min(
      800.0,
      math.max(
        280.0,
        MediaQuery.sizeOf(context).height - AppBreakpoints.dialogChrome - 8,
      ),
    );

    return AlertDialog(
      key: const Key('bulk-purchase-dialog'),
      title: Text(
        AppStrings.t(
          widget.isEditingDraft ? 'edit_purchase_draft' : 'bulk_purchase_title',
          loc,
        ),
        key: const Key('bulk-purchase-title'),
      ),
      content: DialogKeyboardScope(
        // Enter posts the invoice (the line fields submit natively).
        onPrimaryAction: () => _submit(receive: true),
        primaryEnabled: !_saving,
        fieldsSubmitNatively: true,
        child: ResponsiveDialogBody(
          maxWidth: 900,
          preferredHeight: bodyHeight,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.isEditingDraft) ...[
                Container(
                  key: const Key('bulk-purchase-editing-draft'),
                  margin: const EdgeInsets.only(bottom: 6),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primaryContainer.withValues(
                      alpha: 0.45,
                    ),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    [
                      AppStrings.t('bulk_purchase_editing_draft', loc),
                      widget.draft!.invoiceNumber,
                      _shortDraftDate(widget.draft!.purchaseDate),
                    ].where((part) => part.isNotEmpty).join(' · '),
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
              // Supplier: optional, exactly like the single-line editor.
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _supplierName ?? AppStrings.t('no_supplier', loc),
                      key: const Key('bulk-purchase-supplier'),
                      style: theme.textTheme.titleSmall?.copyWith(
                        color: _supplierName == null ? theme.hintColor : null,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  OutlinedButton.icon(
                    key: const Key('bulk-purchase-pick-supplier'),
                    onPressed: (_saving || _addingSupplier)
                        ? null
                        : _pickSupplier,
                    icon: const Icon(Icons.search, size: 18),
                    label: Text(AppStrings.t('select', loc)),
                  ),
                  const SizedBox(width: 8),
                  // Same affordance as the single-line editor: the full
                  // supplier form opens on top of this invoice.
                  OutlinedButton.icon(
                    key: const Key('bulk-purchase-quick-add-supplier'),
                    onPressed: (_saving || _addingSupplier)
                        ? null
                        : _quickAddSupplier,
                    // No spinner here: the supplier form on top owns the
                    // progress state, and an always-animating indicator in
                    // this dialog would keep repainting behind it.
                    icon: const Icon(Icons.add, size: 18),
                    label: Text(AppStrings.t('add_supplier', loc)),
                  ),
                  if (_supplierName != null) ...[
                    const SizedBox(width: 8),
                    IconButton(
                      key: const Key('bulk-purchase-clear-supplier'),
                      tooltip: AppStrings.t('delete', loc),
                      onPressed: _saving ? null : _clearSupplier,
                      icon: const Icon(Icons.close, size: 18),
                    ),
                  ],
                ],
              ),
              Text(
                AppStrings.t('bulk_purchase_hint', loc),
                key: const Key('bulk-purchase-hint'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.hintColor,
                ),
              ),
              const SizedBox(height: 4),
              // Global controls. Two distinct affordances, visually
              // separated: quantity autofill (convenience only, primary
              // icon) and stock inclusion (the real inventory switch,
              // warehouse icon + checked-lines count).
              Container(
                key: const Key('bulk-purchase-global-controls'),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest.withValues(
                    alpha: 0.35,
                  ),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: theme.dividerColor),
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 2,
                ),
                child: Column(
                  children: [
                    _GlobalToggle(
                      controlKey: const Key('bulk-purchase-fill-qty'),
                      value: _quantityAutofill,
                      icon: Icons.inventory_2_outlined,
                      label: AppStrings.t(
                        'bulk_purchase_fill_qty_from_stock',
                        loc,
                      ),
                      hint: AppStrings.t('bulk_purchase_fill_qty_hint', loc),
                      onChanged: _saving ? null : _toggleQuantityAutofill,
                    ),
                    Divider(height: 1, color: theme.dividerColor),
                    _GlobalToggle(
                      controlKey: const Key('bulk-purchase-stock-all'),
                      value: _globalStockValue,
                      icon: Icons.warehouse_outlined,
                      label: AppStrings.t(
                        'bulk_purchase_add_all_to_stock',
                        loc,
                      ),
                      trailing: _lines.isEmpty
                          ? null
                          : '$_stockLines / ${_lines.length}',
                      onChanged: (_saving || _lines.isEmpty)
                          ? null
                          : _toggleAllStock,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 2),
              Row(
                children: [
                  Text(
                    '${AppStrings.t('bulk_purchase_stock_lines', loc)}: '
                    '$_stockLines',
                    key: const Key('bulk-purchase-stock-lines'),
                    style: theme.textTheme.bodySmall,
                  ),
                  const Spacer(),
                  // Quick-create a product that is not in the catalog yet,
                  // then stage it as a line of THIS invoice.
                  TextButton.icon(
                    key: const Key('bulk-purchase-add-new-product'),
                    onPressed: _saving ? null : _addNewProduct,
                    icon: const Icon(Icons.add_box_outlined, size: 18),
                    label: Text(
                      AppStrings.t('bulk_purchase_add_new_product', loc),
                    ),
                  ),
                  TextButton.icon(
                    key: const Key('bulk-purchase-add-products'),
                    onPressed: _saving ? null : _addProducts,
                    icon: const Icon(Icons.playlist_add, size: 18),
                    label: Text(
                      AppStrings.t('bulk_purchase_add_products', loc),
                    ),
                  ),
                ],
              ),
              Expanded(
                child: _lines.isEmpty
                    ? Center(
                        key: const Key('bulk-purchase-empty'),
                        child: Text(AppStrings.t('bulk_purchase_empty', loc)),
                      )
                    : ListView.builder(
                        key: const Key('bulk-purchase-lines'),
                        itemCount: _lines.length,
                        itemBuilder: (context, index) =>
                            _buildLine(_lines[index], index, loc, theme),
                      ),
              ),
              const Divider(height: 8),
              Wrap(
                spacing: 24,
                runSpacing: 4,
                children: [
                  _Summary(
                    labelKey: 'bulk_purchase_invoice_total',
                    value: formatMoney(milliToMoney(_invoiceTotalMilli)),
                    testKey: 'bulk-purchase-total',
                    emphasized: true,
                  ),
                  _Summary(
                    labelKey: 'bulk_purchase_stock_qty',
                    value:
                        '${formatMoney(milliToMoney(_stockQtyMilli))} '
                        '${AppStrings.t('bulk_purchase_base_units', loc)}',
                    testKey: 'bulk-purchase-stock-qty',
                  ),
                  _Summary(
                    labelKey: 'bulk_purchase_financial_lines',
                    value: '$_financialOnlyLines',
                    testKey: 'bulk-purchase-financial-lines',
                  ),
                ],
              ),
              const SizedBox(height: 2),
              // Optional supplier payment: one field plus the live
              // total / paid / remaining / status summary. Kept compact so
              // the product lines keep their room.
              Container(
                key: const Key('bulk-purchase-payment-section'),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest.withValues(
                    alpha: 0.35,
                  ),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: theme.dividerColor),
                ),
                padding: const EdgeInsets.fromLTRB(10, 2, 10, 2),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Wrap(
                      spacing: 12,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        SizedBox(
                          width: 150,
                          child: TextField(
                            key: const Key('bulk-purchase-discount'),
                            controller: _discount,
                            enabled: !_saving,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                            ),
                            inputFormatters: [
                              FilteringTextInputFormatter.allow(
                                RegExp(r'[0-9.]'),
                              ),
                              LengthLimitingTextInputFormatter(15),
                            ],
                            decoration: _fieldDecoration(
                              theme,
                              label: AppStrings.t('discount', loc),
                              errorText: _fieldErrors['discount'],
                              errorKey: const Key(
                                'bulk-purchase-discount-error',
                              ),
                            ),
                            onChanged: (_) => _onFieldChanged(),
                          ),
                        ),
                        SizedBox(
                          width: 230,
                          child: TextField(
                            key: const Key('bulk-purchase-paid'),
                            controller: _paid,
                            enabled: !_saving,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                            ),
                            inputFormatters: [
                              // Digits and a decimal separator only: a
                              // negative amount cannot be typed, and the
                              // server rejects one anyway (paid >= 0).
                              FilteringTextInputFormatter.allow(
                                RegExp(r'[0-9.]'),
                              ),
                              LengthLimitingTextInputFormatter(15),
                            ],
                            decoration: _fieldDecoration(
                              theme,
                              label: AppStrings.t(
                                'bulk_purchase_paid_to_supplier',
                                loc,
                              ),
                              errorText: _fieldErrors['paid'],
                              errorKey: const Key('bulk-purchase-paid-error'),
                              suffixIcon: IconButton(
                                key: const Key('bulk-purchase-paid-fill'),
                                tooltip: AppStrings.t(
                                  'bulk_purchase_fill_paid',
                                  loc,
                                ),
                                visualDensity: VisualDensity.compact,
                                onPressed: _saving ? null : _fillPaidWithTotal,
                                icon: const Icon(Icons.calculate, size: 18),
                              ),
                            ),
                            // Enter here never submits the invoice.
                            onChanged: (_) => _onFieldChanged(),
                          ),
                        ),
                        if (_paid.text.trim().isEmpty)
                          Text(
                            AppStrings.t('bulk_purchase_paid_hint', loc),
                            key: const Key('bulk-purchase-paid-hint'),
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.hintColor,
                            ),
                          ),
                        _Summary(
                          labelKey: 'paid',
                          value: formatMoney(milliToMoney(_paidEffectiveMilli)),
                          testKey: 'bulk-purchase-paid-amount',
                        ),
                        _Summary(
                          labelKey: 'remaining',
                          value: formatMoney(milliToMoney(_remainingMilli)),
                          testKey: 'bulk-purchase-remaining',
                          emphasized: true,
                        ),
                        // Shown only when the payment exceeds the total: the
                        // excess is the supplier advance, never a negative
                        // remaining balance.
                        if (_isOverpaid)
                          _Summary(
                            labelKey: 'bulk_purchase_overpayment',
                            value: formatMoney(
                              milliToMoney(_overpaidMilli),
                            ),
                            testKey: 'bulk-purchase-overpayment',
                            emphasized: true,
                          ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: _paymentStatusColor(theme).withValues(
                              alpha: 0.15,
                            ),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            AppStrings.t(_paymentStatusKey, loc),
                            key: const Key('bulk-purchase-payment-status'),
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: _paymentStatusColor(theme),
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                    // Explicit accounting choice, UNCHECKED by default: a
                    // new invoice registers its positive unpaid remainder as
                    // a supplier payable. Checking the box opts out. `value`
                    // is inverted because the label states the opt-out.
                    // The tile owns its own Material: the box below paints a
                    // background colour, which would otherwise hide its ink.
                    Material(
                      type: MaterialType.transparency,
                      child: CheckboxListTile(
                        key: const Key('bulk-purchase-no-payable'),
                        value: !_registersPayable,
                        dense: true,
                        visualDensity: VisualDensity.compact,
                        contentPadding: EdgeInsets.zero,
                        controlAffinity: ListTileControlAffinity.leading,
                        title: Text(
                          AppStrings.t('bulk_purchase_no_payable', loc),
                          style: theme.textTheme.bodySmall,
                        ),
                        onChanged: _saving
                            ? null
                            : (value) => setState(() {
                                _registersPayable = !(value ?? false);
                              }),
                      ),
                    ),
                    if (!_registersPayable && _remainingMilli > 0)
                      Text(
                        AppStrings.t('bulk_purchase_no_payable_hint', loc),
                        key: const Key('bulk-purchase-no-payable-hint'),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.hintColor,
                        ),
                      ),
                    // Existing accounting: a supplier-less purchase books
                    // no payable, so the remainder is not owed to anyone.
                    if (_supplierId == null &&
                        _paidEffectiveMilli > 0 &&
                        _remainingMilli > 0)
                      Text(
                        AppStrings.t('bulk_purchase_paid_no_supplier_hint', loc),
                        key: const Key('bulk-purchase-paid-no-supplier-hint'),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.hintColor,
                        ),
                      ),
                  ],
                ),
              ),
              TextField(
                key: const Key('bulk-purchase-note'),
                controller: _note,
                enabled: !_saving,
                maxLength: 2000,
                decoration: InputDecoration(
                  labelText: AppStrings.t('note', loc),
                  counterText: '',
                  isDense: true,
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 6),
                Text(
                  _error!,
                  key: const Key('bulk-purchase-error'),
                  style: TextStyle(color: theme.colorScheme.error),
                  textAlign: TextAlign.center,
                ),
                if (_errorDetail != null && _errorDetail!.isNotEmpty)
                  Text(
                    _errorDetail!,
                    key: const Key('bulk-purchase-error-detail'),
                    style: theme.textTheme.bodySmall,
                    textAlign: TextAlign.center,
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const Key('bulk-purchase-cancel'),
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: Text(AppStrings.t('cancel', loc)),
        ),
        OutlinedButton(
          key: const Key('bulk-purchase-save-draft'),
          onPressed: _saving ? null : () => _submit(receive: false),
          child: Text(AppStrings.t('save_draft', loc)),
        ),
        ElevatedButton(
          key: const Key('bulk-purchase-save-receive'),
          onPressed: _saving ? null : () => _submit(receive: true),
          child: _saving
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(AppStrings.t('save_and_receive', loc)),
        ),
      ],
    );
  }

  /// Badge colour for the live payment status: unpaid is the error tone,
  /// partially paid the tertiary tone, fully paid the primary tone and an
  /// overpayment the secondary tone.
  Color _paymentStatusColor(ThemeData theme) {
    if (_paidEffectiveMilli <= 0) return theme.colorScheme.error;
    if (_isOverpaid) return theme.colorScheme.secondary;
    if (_remainingMilli == 0) return theme.colorScheme.primary;
    return theme.colorScheme.tertiary;
  }

  /// One editable line card. Stock-affecting and financial-only lines are
  /// visually distinct (border + tint + badge + hint), and every field
  /// belongs to this line only.
  Widget _buildLine(_BulkLine line, int index, String loc, ThemeData theme) {
    final unit =
        line.purchaseUnitName ?? AppStrings.unitLabel(line.product.unit, loc);
    final sku = line.product.sku;
    final scheme = theme.colorScheme;
    return Container(
      key: Key('bulk-purchase-line-$index'),
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: line.addsStock
            ? null
            : scheme.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: line.addsStock ? theme.dividerColor : scheme.tertiary,
          width: line.addsStock ? 1 : 1.5,
        ),
      ),
      // The card owns the tint, so the checkbox tile inside needs its own
      // Material: a ListTile paints its background/ink on the nearest
      // Material ancestor, which a decorated box above it would hide.
      child: Material(
        type: MaterialType.transparency,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          line.product.name,
                          key: Key('bulk-purchase-line-name-$index'),
                          style: theme.textTheme.titleSmall,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (sku != null && sku.isNotEmpty)
                          Text(
                            sku,
                            key: Key('bulk-purchase-line-sku-$index'),
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.hintColor,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (!line.addsStock)
                    Flexible(
                      child: Container(
                        key: Key('bulk-purchase-line-badge-$index'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.tertiary.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          AppStrings.t('bulk_purchase_no_stock', loc),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: scheme.tertiary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  // Compact, unobtrusive history action: opens the shared
                  // read-only dialog for THIS product without touching the
                  // staged invoice.
                  IconButton(
                    key: Key('bulk-purchase-line-history-$index'),
                    tooltip: AppStrings.t('purchase_history', loc),
                    visualDensity: VisualDensity.compact,
                    onPressed: _saving
                        ? null
                        : () => showPurchaseHistoryDialog(
                            context,
                            productId: line.product.id,
                            productName: line.product.name,
                          ),
                    icon: const Icon(Icons.history, size: 18),
                  ),
                  IconButton(
                    key: Key('bulk-purchase-line-remove-$index'),
                    tooltip: AppStrings.t('delete', loc),
                    onPressed: _saving ? null : () => _removeLine(index),
                    icon: const Icon(Icons.close, size: 18),
                  ),
                ],
              ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  OutlinedButton.icon(
                    key: Key('bulk-purchase-line-unit-$index'),
                    onPressed: _saving ? null : () => _pickLineUnit(line, loc),
                    icon: const Icon(Icons.straighten, size: 16),
                    label: Text(
                      line.purchaseUnitId == null
                          ? AppStrings.t('base_unit', loc)
                          : '${line.purchaseUnitName ?? ''}'
                                ' ×${line.unitMultiplier ?? ''}',
                    ),
                  ),
                  SizedBox(
                    width: 140,
                    child: TextField(
                      key: Key('bulk-purchase-line-qty-$index'),
                      controller: line.quantity,
                      enabled: !_saving,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      inputFormatters: [
                        FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                        LengthLimitingTextInputFormatter(15),
                      ],
                      decoration: _fieldDecoration(
                        theme,
                        label: AppStrings.t('quantity', loc),
                        suffixText: unit.isEmpty ? null : unit,
                        errorText: _fieldErrors['line-$index-qty'],
                        errorKey: Key('bulk-purchase-line-qty-error-$index'),
                      ),
                      onChanged: (_) => _onFieldChanged(),
                    ),
                  ),
                  SizedBox(
                    width: 140,
                    child: TextField(
                      key: Key('bulk-purchase-line-cost-$index'),
                      controller: line.unitCost,
                      enabled: !_saving,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      inputFormatters: [
                        FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                        LengthLimitingTextInputFormatter(15),
                      ],
                      decoration: _fieldDecoration(
                        theme,
                        label: AppStrings.t('unit_cost', loc),
                        errorText: _fieldErrors['line-$index-cost'],
                        errorKey: Key('bulk-purchase-line-cost-error-$index'),
                      ),
                      onChanged: (_) => _onFieldChanged(),
                    ),
                  ),
                  SizedBox(
                    width: 140,
                    child: TextField(
                      key: Key('bulk-purchase-line-price-$index'),
                      controller: line.sellingPrice,
                      enabled: !_saving,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      inputFormatters: [
                        FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                        LengthLimitingTextInputFormatter(15),
                      ],
                      decoration: _fieldDecoration(
                        theme,
                        label: AppStrings.t('selling_price', loc),
                        errorText: _fieldErrors['line-$index-price'],
                        errorKey: Key('bulk-purchase-line-price-error-$index'),
                      ),
                      onChanged: (_) => _onFieldChanged(),
                    ),
                  ),
                ],
              ),
              CheckboxListTile(
                key: Key('bulk-purchase-line-stock-$index'),
                value: line.addsStock,
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(
                  AppStrings.t('bulk_purchase_add_to_stock', loc),
                  style: theme.textTheme.bodyMedium,
                ),
                onChanged: _saving
                    ? null
                    : (value) => setState(() {
                        line.addsStock = value ?? false;
                        // Keep the intent for the lines staged next in step
                        // with the operator's last explicit choice.
                        _stockIntent = _allLinesAddStock;
                        _error = null;
                      }),
              ),
              if (!line.addsStock)
                Text(
                  AppStrings.t('bulk_purchase_no_stock_hint', loc),
                  key: Key('bulk-purchase-line-hint-$index'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.tertiary,
                  ),
                ),
              const SizedBox(height: 2),
              // Profit badge + line total share one wrapping row: they sit
              // side by side on a normal window and stack instead of
              // overflowing on a narrow one.
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 4,
                children: [
                  _ProfitBadge(line: line, index: index, loc: loc),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        AppStrings.t('line_total', loc),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.hintColor,
                        ),
                      ),
                      const SizedBox(width: 8),
                      numericText(
                        formatMoney(line.lineTotal),
                        key: Key('bulk-purchase-line-total-$index'),
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One line's live markup summary: profit per unit and the profit
/// percentage, both read from that line's own cost/price fields.
///
/// `profit = selling price − purchase cost` and
/// `percentage = profit / purchase cost × 100`, so cost 1 000 sold at 1 500
/// reads `+500 DA · 50%`. Editing either field rebuilds the line (the dialog
/// setStates on every change), and no two lines share a figure.
///
/// A missing price, an empty/invalid cost or a zero cost has no percentage
/// (division by zero is never attempted): both values read `—` in the hint
/// tone. A below-cost price shows the negative amount and percentage in the
/// error colour with a downward icon; a positive one uses the app's success
/// green. Nothing here is sent to the API.
class _ProfitBadge extends StatelessWidget {
  final _BulkLine line;
  final int index;
  final String loc;

  const _ProfitBadge({
    required this.line,
    required this.index,
    required this.loc,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cost = baseUnitCostMilli(line.costMilli, line.unitMultiplier);
    final price = line.priceMilli;
    final available = cost != null && cost > 0 && price != null;
    final Color color;
    final String amount;
    final String percent;
    if (!available) {
      color = theme.hintColor;
      amount = '—';
      percent = '—';
    } else {
      final profit = price - cost;
      final negative = profit < 0;
      color = negative ? theme.colorScheme.error : AppColors.success;
      // Both values are rendered with `numericText`, which already forces
      // an LTR paragraph — no extra bidi isolates in the string itself.
      amount =
          '${negative ? '−' : '+'}'
          '${formatMoney(milliToMoney(profit.abs()))} '
          '${AppStrings.t('currency', loc)}';
      percent = formatProfitPercent(profit * 100.0 / cost);
    }
    final valueStyle = theme.textTheme.bodySmall?.copyWith(
      fontWeight: FontWeight.w700,
      color: color,
    );
    return Container(
      key: Key('bulk-purchase-line-profit-$index'),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            available
                ? (line.profitMilli! < 0
                      ? Icons.trending_down
                      : Icons.trending_up)
                : Icons.remove,
            size: 14,
            color: color,
          ),
          const SizedBox(width: 4),
          Text(
            '${AppStrings.t('bulk_purchase_profit', loc)}: ',
            style: theme.textTheme.bodySmall?.copyWith(color: color),
          ),
          numericText(
            amount,
            key: Key('bulk-purchase-line-profit-amount-$index'),
            style: valueStyle,
          ),
          Text(
            ' · ',
            style: theme.textTheme.bodySmall?.copyWith(color: color),
          ),
          numericText(
            percent,
            key: Key('bulk-purchase-line-profit-percent-$index'),
            style: valueStyle,
          ),
        ],
      ),
    );
  }
}

class _Summary extends StatelessWidget {
  final String labelKey;
  final String value;
  final String testKey;
  final bool emphasized;

  const _Summary({
    required this.labelKey,
    required this.value,
    required this.testKey,
    this.emphasized = false,
  });

  @override
  Widget build(BuildContext context) {
    final loc = Localizations.localeOf(context).languageCode;
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '${AppStrings.t(labelKey, loc)}: ',
          style: emphasized
              ? theme.textTheme.titleSmall
              : theme.textTheme.bodySmall,
        ),
        numericText(
          value,
          key: Key(testKey),
          style: emphasized
              ? theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                )
              : theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
        ),
      ],
    );
  }
}

/// One compact global checkbox row: icon, control, label (+ optional hint)
/// and an optional trailing count. Used for BOTH global controls, whose
/// icons and hints keep them visually distinct.
class _GlobalToggle extends StatelessWidget {
  final Key controlKey;
  final bool value;
  final IconData icon;
  final String label;
  final String? hint;
  final String? trailing;
  final ValueChanged<bool>? onChanged;

  const _GlobalToggle({
    required this.controlKey,
    required this.value,
    required this.icon,
    required this.label,
    this.hint,
    this.trailing,
    this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final toggle = onChanged == null ? null : () => onChanged!(!value);
    return Row(
      children: [
        Icon(icon, size: 18, color: theme.colorScheme.primary),
        Checkbox(
          key: controlKey,
          value: value,
          visualDensity: VisualDensity.compact,
          onChanged: onChanged == null
              ? null
              : (next) => onChanged!(next ?? false),
        ),
        Expanded(
          child: InkWell(
            onTap: toggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: theme.textTheme.bodyMedium,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (hint != null)
                    Text(
                      hint!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.hintColor,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
          ),
        ),
        if (trailing != null)
          Text(
            trailing!,
            key: const Key('bulk-purchase-stock-all-count'),
            style: theme.textTheme.bodySmall,
          ),
      ],
    );
  }
}
