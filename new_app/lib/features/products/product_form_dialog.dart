// Create/edit product dialog (Phase 5, UI refinement).
//
// Responsive sectioned form:
//   Product Information | Pricing | Additional Information | Product Image | Actions
// Two-column fields on wide screens; single-column scrollable form on narrow
// (usable at 600×500). Image path is set via ProductImagePickerService
// (native file picker) with preview / choose / replace / remove — never a
// raw path text field. Cancel closes without error; missing/invalid path
// renders a placeholder (no crash).
//
// Stock (Phase 17):
//   `PUT /products/{id}` has NO `quantity` field — sending one was silently
//   dropped by Pydantic, so the quantity appeared to save while the backend
//   never changed it. Quantity is now:
//     * create → still sent in the body (the create endpoint seeds stock);
//     * edit + `inventory_adjust` → PUT first, then an audited
//       `POST /inventory/adjust` with `operation: set`; the dialog only
//       reports success when BOTH calls succeed;
//     * edit without `inventory_adjust` → read-only, with a route to /stock.
//   PUT runs before the adjustment so a rejected adjustment leaves the
//   dialog open (and the product data saved) instead of a false success.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/barcode_scanner.dart';
import '../../core/scan_diagnostics.dart';
import '../../core/dialog_keyboard.dart';
import '../../core/error_text.dart';
import '../../core/form_navigation.dart';
import '../../core/toast/app_toast.dart';
import '../../core/validation/form_validation.dart';
import '../../core/markup_percent.dart';
import '../../core/number_format.dart';
import '../../core/numeric_text.dart';
import '../../core/strings.dart';
import '../../l10n/locale_provider.dart';
import '../auth/permission_helpers.dart';
import 'models.dart';
import 'product_image_picker_service.dart';
import 'products_providers.dart';
import 'purchase_unit_form_dialog.dart';
import 'selling_unit_form_dialog.dart';
import 'variant_form_dialog.dart';
import '../../core/responsive/responsive.dart';

const List<String> kProductUnits = [
  'piece',
  'kg',
  'gram',
  'liter',
  'milliliter',
  'meter',
  'pack',
];

/// Opens the product form. Returns the freshly created [ProductModel] on
/// a successful create (so a caller like the purchase editor can select
/// it immediately), or null on cancel / edit / failure.
///
/// [barcode] seeds the barcode field in CREATE mode (the POS unknown-
/// barcode scan action passes the scanned code). Edit mode keeps the
/// product's own barcode — the prefill can never rewrite an existing one.
Future<ProductModel?> showProductFormDialog(
  BuildContext context, {
  ProductModel? product,
  String? barcode,
  bool purchaseMode = false,
}) {
  return showDialog<ProductModel>(
    context: context,
    builder: (_) => ProductFormDialog(
      product: product,
      barcode: barcode,
      purchaseMode: purchaseMode,
    ),
  );
}

/// Phase 17 — the two figures shown under the product form's Pricing row.
///
/// Returns `(profit, markup)`, both DISPLAY ONLY (nothing is persisted):
/// * `profit` = `price - cost` in exact thousandths (`'2000.000'`),
/// * `markup` = `((price - cost) / cost) * 100`, rendered `NN.NN%` — the
///   percentage the selling price adds ON TOP of the cost (markup on
///   cost).
///
/// The maths itself is NOT duplicated here: it delegates to the shared
/// [profitAndMarkupRaw] helper in `core/markup_percent.dart`, the single
/// definition of the app-wide profit percentage (markup on cost, never
/// margin on selling price). This wrapper only keeps the form's own
/// name and positional signature.
///
/// Either half is null when its input cannot be parsed; `markup` is also
/// null when the cost is not strictly positive — never divide by zero and
/// never show a percentage that cannot mean anything.
(String?, String?) productFormProfitMarkup(String priceRaw, String costRaw) =>
    profitAndMarkupRaw(priceRaw: priceRaw, costRaw: costRaw);

/// One additional-barcode input: its own controller and focus node, so a
/// code can be typed, edited, scanned into and removed independently of
/// every other code, and takes its place in Up/Down navigation.
class _SecondaryBarcodeField {
  _SecondaryBarcodeField({required this.id, String text = ''})
    : controller = TextEditingController(text: text),
      focusNode = FocusNode(debugLabel: 'product-extra-barcode-$id');

  final int id;
  final TextEditingController controller;
  final FocusNode focusNode;

  void dispose() {
    controller.dispose();
    focusNode.dispose();
  }
}

class ProductFormDialog extends ConsumerStatefulWidget {
  final ProductModel? product;

  /// Create-mode barcode prefill — ignored when [product] is set.
  final String? barcode;

  /// Purchase quick-create mode (create only). Selling price, cost and
  /// quantity may then be left empty: they are entered on the purchase
  /// line instead. Every OTHER rule (name, barcodes, units, wholesale
  /// pairing, expiry, image) is unchanged, and the normal catalog form
  /// keeps its existing validations entirely.
  final bool purchaseMode;

  const ProductFormDialog({
    super.key,
    this.product,
    this.barcode,
    this.purchaseMode = false,
  });

  @override
  ConsumerState<ProductFormDialog> createState() => _ProductFormDialogState();
}

class _ProductFormDialogState extends ConsumerState<ProductFormDialog>
    with FormValidationMixin<ProductFormDialog> {
  late final BarcodeScanHandler _scanHandler;
  late final TextEditingController _name;
  late final TextEditingController _barcode;
  late final TextEditingController _sku;
  late final TextEditingController _price;
  late final TextEditingController _cost;
  late final TextEditingController _quantity;
  late final TextEditingController _threshold;
  late final TextEditingController _wholesalePrice;
  late final TextEditingController _wholesaleMinQty;
  late final TextEditingController _description;
  late final TextEditingController _expiryDate;

  // One node per navigable input. Up/Down walk exactly this set in visual
  // order (see [FormArrowNavigation] and [_navigationOrder]) — never the
  // widget tree's own traversal, which would land on buttons and skip
  // nothing conditionally hidden.
  late final FocusNode _nameFocus;
  late final FocusNode _barcodeFocus;
  late final FocusNode _skuFocus;
  late final FocusNode _unitFocus;
  late final FocusNode _categoryFocus;
  late final FocusNode _priceFocus;
  late final FocusNode _costFocus;
  late final FocusNode _quantityFocus;
  late final FocusNode _thresholdFocus;
  late final FocusNode _wholesalePriceFocus;
  late final FocusNode _wholesaleMinQtyFocus;
  late final FocusNode _vatFocus;
  late final FocusNode _descriptionFocus;
  late final FocusNode _expiryDateFocus;

  String? _categoryId;
  String _unit = 'piece';
  // Phase 17 TVA — strict {0, 9, 19}, never free-typed.
  static const List<int> kVatRates = [0, 9, 19];
  int _vatRate = 0;
  String? _imagePath;
  bool _saving = false;

  /// POS opens this form with the scanned code already filled in. The
  /// operator's next scan then REPLACES that prefilled code (the D:
  /// behaviour) instead of becoming a secondary barcode; every later
  /// scan joins the additional-barcode set as usual.
  bool _replacePrefilledOnNextScan = false;
  String? _error;

  // Staged children (create mode) — submitted atomically with the product.
  // Additional (secondary) barcodes of this product. The main one is
  // `_barcode`; every entry here is ONE visible input with its own
  // controller and focus node, in display order.
  final List<_SecondaryBarcodeField> _extraFields = <_SecondaryBarcodeField>[];

  // Fields removed while the dialog is open. They are disposed with the
  // dialog (never mid-build): the TextField that owns a controller may
  // still be unmounting when the row is removed.
  final List<_SecondaryBarcodeField> _retiredExtraFields =
      <_SecondaryBarcodeField>[];
  int _extraSeq = 0;

  /// True once the EXISTING secondary set has been read from the API.
  /// Until then an edit must never send `barcodes` — a failed load would
  /// otherwise wipe codes the user never saw.
  bool _barcodesLoaded = false;
  String? _barcodeError;

  final List<VariantModel> _stagedVariants = <VariantModel>[];
  final List<SellingUnitModel> _stagedSellingUnits = <SellingUnitModel>[];
  final List<PurchaseUnitModel> _stagedPurchaseUnits = <PurchaseUnitModel>[];
  int _stagedSeq = 0;

  bool get _isEdit => widget.product != null;

  /// The quantity the user wants, as a backend decimal string.
  String get _quantityValue =>
      _quantity.text.trim().isEmpty ? '0' : _quantity.text.trim();

  /// True when the stock value actually moved — compared numerically so
  /// `240` and `240.000` are the same stock, never a phantom adjustment.
  bool get _quantityChanged {
    if (!_isEdit) return false;
    final next = num.tryParse(_quantityValue);
    final current = num.tryParse(widget.product!.quantity);
    if (next == null || current == null) return false;
    return next != current;
  }

  @override
  void initState() {
    super.initState();
    final p = widget.product;
    _name = TextEditingController(text: p?.name ?? '');
    _barcode = TextEditingController(text: p?.barcode ?? widget.barcode ?? '');
    _sku = TextEditingController(text: p?.sku ?? '');
    _price = TextEditingController(
      text: p != null ? _trimDecimal(p.price) : '',
    );
    _cost = TextEditingController(text: p != null ? _trimDecimal(p.cost) : '');
    _quantity = TextEditingController(
      text: p != null ? _trimDecimal(p.quantity) : '',
    );
    _threshold = TextEditingController(
      text: p != null ? _trimDecimal(p.lowStockThreshold) : '',
    );
    final wholesalePrice = p?.wholesalePrice;
    final wholesaleMinQty = p?.wholesaleMinQty;
    _wholesalePrice = TextEditingController(
      text: wholesalePrice == null ? '' : _trimDecimal(wholesalePrice),
    );
    _wholesaleMinQty = TextEditingController(
      text: wholesaleMinQty == null ? '' : _trimDecimal(wholesaleMinQty),
    );
    _vatRate = p?.vatRate ?? 0;
    _description = TextEditingController(text: p?.description ?? '');
    _expiryDate = TextEditingController(text: p?.expiryDate ?? '');
    _nameFocus = FocusNode(debugLabel: 'product-name');
    _barcodeFocus = FocusNode(debugLabel: 'product-barcode');
    _skuFocus = FocusNode(debugLabel: 'product-sku');
    _unitFocus = FocusNode(debugLabel: 'product-unit');
    _categoryFocus = FocusNode(debugLabel: 'product-category');
    _priceFocus = FocusNode(debugLabel: 'product-price');
    _costFocus = FocusNode(debugLabel: 'product-cost');
    _quantityFocus = FocusNode(debugLabel: 'product-quantity');
    _thresholdFocus = FocusNode(debugLabel: 'product-threshold');
    _wholesalePriceFocus = FocusNode(debugLabel: 'product-wholesale-price');
    _wholesaleMinQtyFocus = FocusNode(debugLabel: 'product-wholesale-min');
    _vatFocus = FocusNode(debugLabel: 'product-vat');
    _descriptionFocus = FocusNode(debugLabel: 'product-description');
    _expiryDateFocus = FocusNode(debugLabel: 'product-expiry');
    // One visible secondary-barcode input from the start: the section must
    // never look absent just because no extra code has been scanned yet.
    _newExtraField();
    _replacePrefilledOnNextScan =
        !_isEdit && (widget.barcode ?? '').trim().isNotEmpty;
    _categoryId = p?.categoryId;
    _unit = p?.unit ?? 'piece';
    _imagePath = p?.imagePath;

    // Phase 17 — live profit / markup: a price or cost keystroke repaints
    // the profit / markup row only (no dialog-wide rebuild needed elsewhere).
    _price.addListener(_onPriceOrCostChanged);
    _cost.addListener(_onPriceOrCostChanged);

    // Global wedge capture while the form is open: a scan must land in
    // the barcode field even while another field holds focus. The
    // `allowWhileEditing` opt-in lets this handler start a burst with an
    // EditableText focused; the run passes through the focused field
    // (typing is never consumed) and the gateway restores its snapshot
    // at Enter before the scan is dispatched here. Registered last —
    // above any screen handler, which the not-current-route gate already
    // blocks while this dialog is up. Unregistered on dispose.
    _scanHandler = BarcodeScanHandler(
      context: context,
      name: 'product-form',
      allowWhileEditing: true,
      onScan: _handleScan,
    );
    BarcodeScannerGateway.instance.register(_scanHandler);

    // Ensure category options are available for the dropdown.
    Future.microtask(
      () => ref.read(categoriesProvider.notifier).load(status: 'active'),
    );
    // Load variants + selling units for edit mode (on demand — no N+1 on list).
    // Defensive: missing stubs / offline must not crash the dialog.
    if (_isEdit) {
      final pid = widget.product!.id;
      Future.microtask(() async {
        try {
          await ref
              .read(variantsProvider.notifier)
              .load(pid, includeArchived: true);
        } catch (_) {
          // leave variants empty — section shows empty state
        }
        try {
          await ref
              .read(sellingUnitsProvider.notifier)
              .load(pid, includeArchived: true);
        } catch (_) {
          // leave selling units empty
        }
        try {
          await ref
              .read(purchaseUnitsProvider.notifier)
              .load(pid, includeArchived: true);
        } catch (_) {
          // leave purchase units empty
        }
        try {
          await ref.read(productBarcodesProvider.notifier).load(pid);
          if (!mounted) return;
          final state = ref.read(productBarcodesProvider);
          // Only a successful load adopts the server set. A failure keeps
          // `_barcodesLoaded` false, so the submit path omits `barcodes`
          // entirely instead of clearing codes the form never displayed.
          if (state.error == null) {
            setState(() {
              _setExtraBarcodeValues(
                state.items.where((c) => c != _barcode.text.trim()),
              );
              _barcodesLoaded = true;
            });
          }
        } catch (_) {
          // leave the additional set unsaved
        }
      });
    }
  }

  /// Strip the fractional zeros of a backend decimal for display.
  ///
  /// Only touches what sits AFTER the decimal point: `240.000` → `240`,
  /// `10.10` → `10.1`, and a plain integer is returned untouched. The
  /// earlier `\.?0+$` pattern also matched the trailing zeros of `100`
  /// and showed `1` — which would then have been saved as a real stock
  /// set once quantity became persistable.
  static String _trimDecimal(String value) {
    if (!value.contains('.')) return value;
    final trimmed = value.replaceFirst(RegExp(r'0+$'), '');
    if (!trimmed.endsWith('.')) return trimmed;
    return trimmed.substring(0, trimmed.length - 1);
  }

  /// Rebuild so the profit / markup row tracks the live field values.
  void _onPriceOrCostChanged() {
    if (!mounted) return;
    setState(() {});
  }

  /// One completed wedge burst. The gateway restored the focused field's
  /// pre-run text before dispatching, so the burst touched nothing else and
  /// the form is never submitted — the user reviews and saves explicitly.
  ///
  /// Routing follows the multi-barcode rule: the FIRST code fills an empty
  /// main field, every further unique code becomes a secondary barcode, a
  /// repeat of a registered code changes nothing, and an existing main
  /// barcode is never replaced by a scan taken while another field has the
  /// caret.
  ///
  /// The one exception is the barcode input itself: when the caret is in
  /// that field, the burst was typed into it and the gateway rolled the
  /// field back to its pre-run snapshot — the scan is what the operator
  /// means for this field, so it replaces what was typed there instead of
  /// opening a secondary input (a mistyped code is corrected, never
  /// duplicated). A draft that is already too long to be a barcode is NOT
  /// overwritten: the value validation is about to refuse must stay
  /// visible, so the scan is registered as a secondary code instead.
  void _handleScan(String code) {
    if (!mounted) return;
    final value = code.trim();
    if (value.isEmpty) return;
    scanDiag('scan-receive', {
      'target': 'add-product',
      'corr': lastScanCorr,
      'len': code.length,
    });
    if (value.length > 50) {
      final loc = ref.read(localeProvider).flutterLocale.languageCode;
      setState(() => _barcodeError = AppStrings.t('barcode_invalid', loc));
      return;
    }
    setState(() {
      if (_replacePrefilledOnNextScan) {
        // D: contract: a scan into the POS-prefilled form replaces the
        // code it was opened with, so a mis-scan is corrected, not added.
        _replacePrefilledOnNextScan = false;
        _barcode.value = TextEditingValue(
          text: value,
          selection: TextSelection.collapsed(offset: value.length),
        );
      } else if (_barcodeFocus.hasFocus &&
          _barcode.text.trim().length <= 50) {
        // Scan delivered while the caret is in the barcode input: the code
        // belongs to that field, replacing what was typed in it (50 is the
        // same column limit `_validate` enforces on every barcode).
        _barcode.value = TextEditingValue(
          text: value,
          selection: TextSelection.collapsed(offset: value.length),
        );
      } else {
        _registerBarcode(value);
      }
      _barcodeError = null;
    });
  }

  /// The complete secondary set the form currently shows, trimmed and in
  /// display order. Empty inputs are drafts, not codes.
  List<String> get _extraBarcodeValues => <String>[
    for (final field in _extraFields)
      if (field.controller.text.trim().isNotEmpty)
        field.controller.text.trim(),
  ];

  _SecondaryBarcodeField _newExtraField([String text = '']) {
    final field = _SecondaryBarcodeField(id: ++_extraSeq, text: text);
    _extraFields.add(field);
    return field;
  }

  /// Adopt a secondary set (edit load): one visible input per code, and one
  /// empty input when the product has none, so the section is always
  /// usable.
  void _setExtraBarcodeValues(Iterable<String> codes) {
    _retiredExtraFields.addAll(_extraFields);
    _extraFields.clear();
    for (final code in codes) {
      final value = code.trim();
      if (value.isNotEmpty) _newExtraField(value);
    }
    if (_extraFields.isEmpty) _newExtraField();
  }

  /// `+ Add Barcode`: a new empty input of its own, focused for typing.
  void _addExtraField() {
    final field = _newExtraField();
    setState(() => _barcodeError = null);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) field.focusNode.requestFocus();
    });
  }

  void _removeExtraField(_SecondaryBarcodeField field) {
    final index = _extraFields.indexOf(field);
    if (index < 0) return;
    setState(() {
      _extraFields.removeAt(index);
      _retiredExtraFields.add(field);
      // The section always keeps one visible input — a lone heading is what
      // made the feature look missing in the running app.
      if (_extraFields.isEmpty) _newExtraField();
      _barcodeError = null;
    });
    // Focus never drops on the dialog scope after a row disappears: the
    // nearest remaining secondary input takes it (the Remove button that
    // was clicked is gone with the row).
    final target = _extraFields.isEmpty
        ? null
        : _extraFields[index.clamp(0, _extraFields.length - 1)];
    (target?.focusNode ?? _barcodeFocus).requestFocus();
  }

  /// Register [code] as the main barcode (only while that field is still
  /// empty) or fill the first empty secondary input; when every input is
  /// already filled a NEW input is appended. A code that is already present
  /// — the main one included — is ignored: nothing is duplicated, cleared
  /// or overwritten.
  void _registerBarcode(String code) {
    final value = code.trim();
    if (value.isEmpty) return;
    if (value == _barcode.text.trim()) return;
    if (_extraBarcodeValues.contains(value)) return;
    if (_barcode.text.trim().isEmpty) {
      _barcode.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: value.length),
      );
      return;
    }
    for (final field in _extraFields) {
      if (field.controller.text.trim().isEmpty) {
        field.controller.value = TextEditingValue(
          text: value,
          selection: TextSelection.collapsed(offset: value.length),
        );
        return;
      }
    }
    _newExtraField(value);
  }

  List<FocusNode> get _allFocusNodes => <FocusNode>[
    _nameFocus,
    _barcodeFocus,
    _skuFocus,
    _unitFocus,
    _categoryFocus,
    _priceFocus,
    _costFocus,
    _quantityFocus,
    _thresholdFocus,
    _wholesalePriceFocus,
    _wholesaleMinQtyFocus,
    _vatFocus,
    _descriptionFocus,
    _expiryDateFocus,
  ];

  /// Visual order of the inputs — the exact list Up/Down walk. A
  /// conditional field is listed only while it is rendered, so a hidden
  /// field can never become a destination.
  List<FocusNode> _navigationOrder({required bool canSeeCost}) => <FocusNode>[
    _nameFocus,
    _barcodeFocus,
    _skuFocus,
    // Every secondary-barcode input is its own stop, in visual order.
    for (final field in _extraFields) field.focusNode,
    _unitFocus,
    _categoryFocus,
    _priceFocus,
    if (canSeeCost) _costFocus,
    _quantityFocus,
    _thresholdFocus,
    _wholesalePriceFocus,
    _wholesaleMinQtyFocus,
    _vatFocus,
    _descriptionFocus,
    _expiryDateFocus,
  ];

  @override
  void dispose() {
    BarcodeScannerGateway.instance.unregister(_scanHandler);
    _name.dispose();
    _barcode.dispose();
    _sku.dispose();
    _price.dispose();
    _cost.dispose();
    _quantity.dispose();
    _threshold.dispose();
    _wholesalePrice.dispose();
    _wholesaleMinQty.dispose();
    _description.dispose();
    _expiryDate.dispose();
    for (final node in _allFocusNodes) {
      node.dispose();
    }
    for (final field in <_SecondaryBarcodeField>[
      ..._retiredExtraFields,
      ..._extraFields,
    ]) {
      field.dispose();
    }
    super.dispose();
  }

  Map<String, String> _validateFields() {
    final loc = ref.read(localeProvider).flutterLocale.languageCode;
    final errors = <String, String>{};
    if (_name.text.trim().isEmpty) {
      errors['name'] = localizedFieldMessage(
        loc,
        'field_required_named',
        AppStrings.t('name', loc),
      );
    }
    // Barcodes: one role per code, at most 50 characters each (the column
    // width the POS compares against). The list itself is de-duplicated on
    // entry, so only the main/extra overlap needs a guard here.
    final mainBarcode = _barcode.text.trim();
    final extras = _extraBarcodeValues;
    if (mainBarcode.length > 50 ||
        extras.any((code) => code.length > 50) ||
        (mainBarcode.isNotEmpty && extras.contains(mainBarcode)) ||
        extras.toSet().length != extras.length) {
      errors['barcode'] = AppStrings.t('barcode_invalid', loc);
    }
    // Purchase quick-create allows an empty selling price (the invoice line
    // supplies it). Any value that IS entered must still be a valid amount.
    final priceText = _price.text.trim();
    if (!widget.purchaseMode || priceText.isNotEmpty) {
      final price = num.tryParse(priceText);
      if (price == null || price < 0) {
        errors['price'] = localizedFieldMessage(
          loc,
          'field_must_be_non_negative',
          AppStrings.t('price', loc),
        );
      }
    }
    for (final entry in <String, String>{
      'cost': _cost.text.trim(),
      'quantity': _quantity.text.trim(),
      'threshold': _threshold.text.trim(),
    }.entries) {
      final text = entry.value;
      if (text.isEmpty) continue;
      final n = num.tryParse(text);
      if (n == null || n < 0) {
        final label = AppStrings.t(
          entry.key == 'threshold' ? 'low_stock_threshold' : entry.key,
          loc,
        );
        errors[entry.key] = localizedFieldMessage(
          loc,
          'field_must_be_non_negative',
          label,
        );
      }
    }
    // Phase 17 wholesale: both halves travel together — a price with no
    // minimum (or the reverse) would be silently disabled by the backend,
    // so the form says so instead of saving a rule that never fires.
    final wholesalePrice = _wholesalePrice.text.trim();
    final wholesaleMinQty = _wholesaleMinQty.text.trim();
    if (wholesalePrice.isNotEmpty && wholesaleMinQty.isEmpty) {
      errors['wholesale_min_qty'] = localizedFieldMessage(
        loc,
        'field_must_be_positive',
        AppStrings.t('wholesale_min_qty', loc),
      );
    } else if (wholesalePrice.isEmpty && wholesaleMinQty.isNotEmpty) {
      errors['wholesale_price'] = localizedFieldMessage(
        loc,
        'field_must_be_non_negative',
        AppStrings.t('wholesale_price', loc),
      );
    } else {
      if (wholesalePrice.isNotEmpty) {
        final n = num.tryParse(wholesalePrice);
        if (n == null || n < 0) {
          errors['wholesale_price'] = localizedFieldMessage(
            loc,
            'field_must_be_non_negative',
            AppStrings.t('wholesale_price', loc),
          );
        }
      }
      if (wholesaleMinQty.isNotEmpty &&
          !errors.containsKey('wholesale_min_qty')) {
        final n = num.tryParse(wholesaleMinQty);
        if (n == null || n <= 0) {
          errors['wholesale_min_qty'] = localizedFieldMessage(
            loc,
            'field_must_be_positive',
            AppStrings.t('wholesale_min_qty', loc),
          );
        }
      }
    }
    final expiry = _expiryDate.text.trim();
    if (expiry.isNotEmpty && DateTime.tryParse(expiry) == null) {
      errors['expiry'] = localizedFieldMessage(
        loc,
        'field_must_be_valid_date',
        AppStrings.t('expiry_date', loc),
      );
    }
    final path = _imagePath?.trim();
    if (path != null &&
        path.isNotEmpty &&
        !ref.read(productImagePickerProvider).isSupportedPath(path)) {
      errors['image'] = AppStrings.t('unsupported_image', loc);
    }
    return errors;
  }

  Map<String, dynamic> _payload() {
    String? nonEmpty(TextEditingController c) {
      final v = c.text.trim();
      return v.isEmpty ? null : v;
    }

    final image = _imagePath?.trim();
    return {
      'name': _name.text.trim(),
      if (nonEmpty(_barcode) != null) 'barcode': nonEmpty(_barcode),
      // Additional barcodes: the COMPLETE set ([] clears them all). On
      // edit it travels only when the existing set loaded successfully.
      if (!_isEdit || _barcodesLoaded)
        'barcodes': List<String>.of(_extraBarcodeValues),
      if (nonEmpty(_sku) != null) 'sku': nonEmpty(_sku),
      'unit': _unit,
      // Purchase mode omits an untouched price entirely: the API then keeps
      // the catalog's "not configured" value (0) instead of a guessed price.
      if (!widget.purchaseMode || _price.text.trim().isNotEmpty)
        'price': _price.text.trim(),
      if (widget.purchaseMode) 'create_mode': 'purchase',
      'cost': _cost.text.trim().isEmpty ? '0' : _cost.text.trim(),
      // Phase 17 pricing. Sent on create AND edit: null clears the field
      // (wholesale off / TVA 0), a value sets it. Omitting them on edit
      // would silently ignore a "clear wholesale" edit.
      'wholesale_price': nonEmpty(_wholesalePrice),
      'wholesale_min_qty': nonEmpty(_wholesaleMinQty),
      'vat_rate': _vatRate,
      // Stock is not a product field on edit (see the header comment):
      // including it would be dropped by the backend and report a false
      // success. Create still seeds the initial quantity atomically.
      // Purchase mode: an empty quantity is simply not sent (the column
      // defaults to 0). Catalog mode keeps sending the explicit zero.
      if (!_isEdit &&
          (!widget.purchaseMode || _quantity.text.trim().isNotEmpty))
        'quantity': _quantity.text.trim().isEmpty ? '0' : _quantity.text.trim(),
      'low_stock_threshold': _threshold.text.trim().isEmpty
          ? '5'
          : _threshold.text.trim(),
      if (nonEmpty(_description) != null) 'description': nonEmpty(_description),
      if (image != null && image.isNotEmpty) 'image_path': image,
      if (nonEmpty(_expiryDate) != null) 'expiry_date': nonEmpty(_expiryDate),
      if (_categoryId != null) 'category_id': _categoryId,
      // Create mode only: staged children ride along for atomic create.
      if (!_isEdit) ...{
        'variants': [for (final v in _stagedVariants) _variantPayload(v)],
        'selling_units': [
          for (final u in _stagedSellingUnits) _sellingUnitPayload(u),
        ],
        'purchase_units': [
          for (final u in _stagedPurchaseUnits) _purchaseUnitPayload(u),
        ],
      },
    };
  }

  static Map<String, dynamic> _variantPayload(VariantModel v) => {
    'name': v.name,
    if (v.barcode != null && v.barcode!.trim().isNotEmpty) 'barcode': v.barcode,
    if (v.sku != null && v.sku!.trim().isNotEmpty) 'sku': v.sku,
    if (v.price != null) 'price': v.price,
    if (v.cost != null) 'cost': v.cost,
    'quantity': v.quantity,
  };

  static Map<String, dynamic> _sellingUnitPayload(SellingUnitModel u) => {
    'name': u.name,
    'unit_type': u.unitType,
    'multiplier': u.multiplier,
    if (u.barcode != null && u.barcode!.trim().isNotEmpty) 'barcode': u.barcode,
    'selling_price': u.sellingPrice,
    'is_base_unit': u.isBaseUnit,
  };

  static Map<String, dynamic> _purchaseUnitPayload(PurchaseUnitModel u) => {
    'name': u.name,
    'unit_type': u.unitType,
    'multiplier': u.multiplier,
    if (u.barcode != null && u.barcode!.trim().isNotEmpty) 'barcode': u.barcode,
    'is_default': u.isDefault,
  };

  String _stagedId(String prefix) => 'staged-$prefix-${++_stagedSeq}';

  Future<void> _pickImage() async {
    final picker = ref.read(productImagePickerProvider);
    final loc = ref.read(localeProvider).flutterLocale.languageCode;
    final path = await picker.pickImage();
    // Cancel or unsupported → leave current selection unchanged, no error.
    if (path == null) return;
    if (!picker.isSupportedPath(path)) {
      if (mounted) {
        setState(() => _error = AppStrings.t('unsupported_image', loc));
      }
      return;
    }
    if (mounted) {
      setState(() {
        _imagePath = path;
        _error = null;
      });
    }
  }

  void _removeImage() {
    setState(() => _imagePath = null);
  }

  /// Without `inventory_adjust` the quantity is read-only here — send the
  /// user to the audited stock screen instead of pretending the field works.
  void _goToStock() {
    final router = GoRouter.of(context);
    Navigator.pop(context);
    router.go('/stock');
  }

  /// Enter on any single-line field runs the SAME save as the button.
  ///
  /// Deliberately per-field rather than around the whole form: the multiline
  /// description must keep Enter for its own editing, and the dropdowns must
  /// keep Enter for opening/confirming their menu.
  void _submitFromField() => _submit();

  Widget _enterSubmits(Widget field) => CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{
          const SingleActivator(LogicalKeyboardKey.enter): _submitFromField,
          const SingleActivator(LogicalKeyboardKey.numpadEnter):
              _submitFromField,
        },
        child: field,
      );

  Future<void> _submit() async {
    // One save at a time: a second Enter (or Enter plus a click on Save)
    // while a request is in flight must never create a second product.
    if (_saving) return;
    final validationLoc = ref.read(localeProvider).flutterLocale.languageCode;
    final validationErrors = _validateFields();
    if (validationErrors.isNotEmpty) {
      setState(() => _error = validationErrors.values.first);
      handleValidationFailure(
        context,
        validationLoc,
        validationErrors,
        fieldOrder: const [
          'name',
          'barcode',
          'price',
          'cost',
          'quantity',
          'threshold',
          'wholesale_price',
          'wholesale_min_qty',
          'expiry',
          'image',
        ],
        focusNodes: {
          'name': _nameFocus,
          'barcode': _barcodeFocus,
          'price': _priceFocus,
          'cost': _costFocus,
          'quantity': _quantityFocus,
          'threshold': _thresholdFocus,
          'wholesale_price': _wholesalePriceFocus,
          'wholesale_min_qty': _wholesaleMinQtyFocus,
          'expiry': _expiryDateFocus,
        },
      );
      return;
    }
    clearAllFieldErrors();
    setState(() {
      _saving = true;
      _error = null;
    });

    final loc = ref.read(localeProvider).flutterLocale.languageCode;
    final canAdjust = ref.read(hasPermissionProvider('inventory_adjust'));
    final notifier = ref.read(productsProvider.notifier);
    final payload = _payload();
    ProductModel? created;
    String? error;
    if (_isEdit) {
      error = await notifier.updateProduct(widget.product!.id, payload);
    } else {
      (created, error) = await notifier.createProduct(payload);
    }

    if (!mounted) return;
    if (error != null) {
      setState(() {
        _saving = false;
        _error = error;
      });
      AppToast.error(
        context,
        error,
        detail: sanitizeErrorDetail(error),
      );
      return;
    }

    // Edit + moved stock → the audited inventory SET operation. Only now,
    // so a rejected adjustment keeps this dialog open with a visible error
    // instead of closing on a success toast that never landed in stock.
    var stockChanged = false;
    if (_isEdit && canAdjust && _quantityChanged) {
      final stockError = await notifier.setStock(
        widget.product!.id,
        _quantityValue,
        AppStrings.t('product_stock_reason', loc),
      );
      if (!mounted) return;
      if (stockError != null) {
        setState(() {
          _saving = false;
          _error = stockError;
        });
        return;
      }
      stockChanged = true;
    }

    // Auto-generated barcode: the backend mints one when the operator left
    // the field empty. Show it, so the code is on screen (and on the paper
    // label) the moment the product exists instead of being invisible.
    final generatedBarcode = !_isEdit ? (created?.barcode ?? '').trim() : '';
    final barcodeWasTyped =
        widget.barcode != null && widget.barcode!.isNotEmpty;
    final announceBarcode =
        generatedBarcode.isNotEmpty && _barcode.text.trim().isEmpty &&
            !barcodeWasTyped;
    if (announceBarcode) _barcode.text = generatedBarcode;

    // Pop with the created product so a quick-add caller (purchase
    // editor) can select it without re-searching; edits pop null.
    Navigator.pop(context, created);
    final message = AppStrings.t(
      _isEdit
          ? (stockChanged
              ? 'product_and_stock_updated'
              : 'product_updated')
          : 'product_created',
      loc,
    );
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          announceBarcode
              ? '$message · ${AppStrings.t('barcode', loc)}: $generatedBarcode'
              : message,
          key: const Key('product-form-snackbar'),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final canSeeCost = ref.watch(hasPermissionProvider('product_update'));
    final canCreate = ref.watch(hasPermissionProvider('product_create'));
    final canUpdate = ref.watch(hasPermissionProvider('product_update'));
    final canArchive = ref.watch(hasPermissionProvider('product_archive'));
    // Stock can only be saved through the inventory journal, so the
    // quantity field is a real input only for holders of that scope.
    final canAdjustStock = ref.watch(hasPermissionProvider('inventory_adjust'));
    final quantityReadOnly = _isEdit && !canAdjustStock;
    final categories = ref.watch(categoriesProvider).activeItems;
    final variantsState = ref.watch(variantsProvider);
    final sellingUnitsState = ref.watch(sellingUnitsProvider);
    final purchaseUnitsState = ref.watch(purchaseUnitsProvider);
    // TASK 5 XOR — a product may have variants OR selling units, never
    // both (archived rows are history and never block the other kind).
    final hasActiveVariants = _isEdit
        ? variantsState.items.any((v) => !v.isArchived)
        : _stagedVariants.isNotEmpty;
    final hasActiveUnits = _isEdit
        ? sellingUnitsState.items.any((u) => !u.isArchived)
        : _stagedSellingUnits.isNotEmpty;
    final theme = Theme.of(context);

    return AlertDialog(
      key: const Key('product-form-dialog'),
      title: Text(AppStrings.t(_isEdit ? 'edit_product' : 'add_product', loc)),
      content: DialogKeyboardScope(
        onPrimaryAction: _submit,
        primaryEnabled: !_saving,
        // The same Up/Down field order the form already declared.
        order: _navigationOrder(canSeeCost: canSeeCost),
        skip: quantityReadOnly
            ? <FocusNode>{_quantityFocus}
            : const <FocusNode>{},
        child: ResponsiveDialogBody(
        maxWidth: 560,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final narrow = constraints.maxWidth < 480;
            return FormArrowNavigation(
              order: _navigationOrder(canSeeCost: canSeeCost),
              // A read-only field stays clickable and copyable, but Up/Down
              // must not stop on it ("skip non-editable fields").
              skip: quantityReadOnly
                  ? <FocusNode>{_quantityFocus}
                  : const <FocusNode>{},
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (widget.purchaseMode) ...[
                      Container(
                        key: const Key('product-purchase-mode-hint'),
                        width: double.infinity,
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.tertiary.withValues(
                            alpha: 0.12,
                          ),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          AppStrings.t('product_purchase_mode_hint', loc),
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                    _sectionHeader(
                      theme,
                      AppStrings.t('product_information', loc),
                    ),
                    const SizedBox(height: 8),
                    _enterSubmits(
                        TextField(
                        key: const Key('product-name-field'),
                        controller: _name,
                        focusNode: _nameFocus,
                        decoration: validatedInput(
                          'name',
                          InputDecoration(
                            labelText: AppStrings.t('name', loc),
                          ),
                        ),
                        onChanged: (_) => clearFieldError('name'),
                        autofocus: true,
                      
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _submitFromField(),
                    ),
                    ),
                    const SizedBox(height: 12),
                    _fieldRow(
                      narrow: narrow,
                      children: [
                        _enterSubmits(
  TextField(
                            key: const Key('product-barcode-field'),
                            controller: _barcode,
                            focusNode: _barcodeFocus,
                            decoration: validatedInput(
                              'barcode',
                              InputDecoration(
                                labelText: AppStrings.t('main_barcode', loc),
                              ),
                            ),
                            onChanged: (_) => clearFieldError('barcode'),
                          
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) => _submitFromField(),
                        ),
                        ),
                        _enterSubmits(
  TextField(
                            key: const Key('product-sku-field'),
                            controller: _sku,
                            focusNode: _skuFocus,
                            decoration: InputDecoration(
                              labelText: AppStrings.t('sku', loc),
                            ),
                          
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) => _submitFromField(),
                        ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    _additionalBarcodesSection(loc),
                    const SizedBox(height: 12),
                    _fieldRow(
                      narrow: narrow,
                      children: [
                        DropdownButtonFormField<String>(
                          key: const Key('product-unit-field'),
                          isExpanded: true,
                          focusNode: _unitFocus,
                          initialValue: _unit,
                          decoration: InputDecoration(
                            labelText: AppStrings.t('unit', loc),
                          ),
                          items: [
                            for (final u in kProductUnits)
                              DropdownMenuItem(
                                value: u,
                                child: Text(AppStrings.unitLabel(u, loc)),
                              ),
                          ],
                          onChanged: (v) {
                            if (v != null) setState(() => _unit = v);
                          },
                        ),
                        DropdownButtonFormField<String?>(
                          key: const Key('product-category-field'),
                          isExpanded: true,
                          focusNode: _categoryFocus,
                          initialValue: _categoryId,
                          decoration: InputDecoration(
                            labelText: AppStrings.t('category', loc),
                          ),
                          items: [
                            DropdownMenuItem<String?>(
                              value: null,
                              child: Text(AppStrings.t('no_category', loc)),
                            ),
                            for (final c in categories)
                              DropdownMenuItem<String?>(
                                value: c.id,
                                child: Text(c.name),
                              ),
                          ],
                          onChanged: (v) => setState(() => _categoryId = v),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    _sectionHeader(theme, AppStrings.t('pricing', loc)),
                    const SizedBox(height: 8),
                    _fieldRow(
                      narrow: narrow,
                      children: [
                        _enterSubmits(
  TextField(
                            key: const Key('product-price-field'),
                            controller: _price,
                            focusNode: _priceFocus,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                            ),
                            decoration: validatedInput(
                              'price',
                              InputDecoration(
                                labelText: AppStrings.t('price', loc),
                              ),
                            ),
                            onChanged: (_) => clearFieldError('price'),
                          
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) => _submitFromField(),
                        ),
                        ),
                        if (canSeeCost)
                          _enterSubmits(
  TextField(
                              key: const Key('product-cost-field'),
                              controller: _cost,
                              focusNode: _costFocus,
                              keyboardType: const TextInputType.numberWithOptions(
                                decimal: true,
                              ),
                              decoration: validatedInput(
                                'cost',
                                InputDecoration(
                                  labelText: AppStrings.t('cost', loc),
                                ),
                              ),
                              onChanged: (_) => clearFieldError('cost'),
                            
                            textInputAction: TextInputAction.done,
                            onSubmitted: (_) => _submitFromField(),
                          ),
                          )
                        else
                          const SizedBox.shrink(),
                      ],
                    ),
                    if (canSeeCost) ...[
                      const SizedBox(height: 12),
                      _profitMarkupRow(theme, loc),
                    ],
                    const SizedBox(height: 12),
                    _fieldRow(
                      narrow: narrow,
                      children: [
                        _enterSubmits(
  TextField(
                            key: const Key('product-quantity-field'),
                            controller: _quantity,
                            focusNode: _quantityFocus,
                            readOnly: quantityReadOnly,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                            ),
                            decoration: validatedInput(
                              'quantity',
                              InputDecoration(
                                labelText: AppStrings.t('quantity', loc),
                                helperText: quantityReadOnly
                                    ? AppStrings.t('quantity_readonly', loc)
                                    : null,
                              ),
                            ),
                            onChanged: (_) => clearFieldError('quantity'),
                          
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) => _submitFromField(),
                        ),
                        ),
                        _enterSubmits(
  TextField(
                          key: const Key('product-threshold-field'),
                            controller: _threshold,
                            focusNode: _thresholdFocus,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                            ),
                            decoration: validatedInput(
                              'threshold',
                              InputDecoration(
                                labelText:
                                    AppStrings.t('low_stock_threshold', loc),
                              ),
                            ),
                            onChanged: (_) => clearFieldError('threshold'),
                          
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) => _submitFromField(),
                        ),
                        ),
                      ],
                    ),
                    if (quantityReadOnly) ...[
                      const SizedBox(height: 4),
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: TextButton.icon(
                          key: const Key('product-quantity-open-stock'),
                          onPressed: _goToStock,
                          icon: const Icon(
                            Icons.inventory_2_outlined,
                            size: 18,
                          ),
                          label: Text(AppStrings.t('adjust_stock', loc)),
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    _sectionHeader(theme, AppStrings.t('wholesale', loc)),
                    const SizedBox(height: 8),
                    _fieldRow(
                      narrow: narrow,
                      children: [
                        _enterSubmits(
  TextField(
                            key: const Key('product-wholesale-price-field'),
                            controller: _wholesalePrice,
                            focusNode: _wholesalePriceFocus,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                            ),
                            decoration: validatedInput(
                              'wholesale_price',
                              InputDecoration(
                                labelText: AppStrings.t('wholesale_price', loc),
                              ),
                            ),
                            onChanged: (_) => clearFieldError('wholesale_price'),
                          
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) => _submitFromField(),
                        ),
                        ),
                        _enterSubmits(
  TextField(
                            key: const Key('product-wholesale-min-qty-field'),
                            controller: _wholesaleMinQty,
                            focusNode: _wholesaleMinQtyFocus,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                            ),
                            decoration: validatedInput(
                              'wholesale_min_qty',
                              InputDecoration(
                                labelText:
                                    AppStrings.t('wholesale_min_qty', loc),
                              ),
                            ),
                            onChanged: (_) => clearFieldError('wholesale_min_qty'),
                          
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) => _submitFromField(),
                        ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    _fieldRow(
                      narrow: narrow,
                      children: [
                        // Phase 17 TVA — a closed set, never a free-typed
                        // percentage (the API rejects anything outside it).
                        DropdownButtonFormField<int>(
                          key: const Key('product-vat-rate-field'),
                          isExpanded: true,
                          focusNode: _vatFocus,
                          initialValue: _vatRate,
                          decoration: InputDecoration(
                            labelText: AppStrings.t('vat_rate', loc),
                          ),
                          items: [
                            for (final rate in kVatRates)
                              DropdownMenuItem(
                                value: rate,
                                child: Text('$rate %'),
                              ),
                          ],
                          onChanged: (v) {
                            if (v != null) setState(() => _vatRate = v);
                          },
                        ),
                        const SizedBox.shrink(),
                      ],
                    ),
                    const SizedBox(height: 16),
                    _sectionHeader(
                      theme,
                      AppStrings.t('additional_information', loc),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                    key: const Key('product-description-field'),
                      controller: _description,
                      focusNode: _descriptionFocus,
                      maxLines: 2,
                      decoration: InputDecoration(
                        labelText: AppStrings.t('description', loc),
                      ),
                    ),
                    const SizedBox(height: 12),
                    _enterSubmits(
  TextField(
                      key: const Key('product-expiry-field'),
                        controller: _expiryDate,
                        focusNode: _expiryDateFocus,
                        decoration: validatedInput(
                          'expiry',
                          InputDecoration(
                            labelText:
                                '${AppStrings.t('expiry_date', loc)} (YYYY-MM-DD)',
                          ),
                        ),
                        onChanged: (_) => clearFieldError('expiry'),
                      
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _submitFromField(),
                    ),
                    ),
                    const SizedBox(height: 16),
                    _sectionHeader(theme, AppStrings.t('product_image', loc)),
                    const SizedBox(height: 8),
                    _imageSection(loc),
                    // Phase 6 — variants (create stages locally; edit loads via API)
                    const SizedBox(height: 16),
                    _sectionHeader(theme, AppStrings.t('manage_variants', loc)),
                    const SizedBox(height: 8),
                    _variantsSection(
                      loc,
                      state: variantsState,
                      canCreate: canCreate,
                      canUpdate: canUpdate,
                      canArchive: canArchive,
                      lockedByUnits: hasActiveUnits,
                    ),
                    // Phase 6 — selling units
                    const SizedBox(height: 16),
                    _sectionHeader(
                      theme,
                      AppStrings.t('manage_selling_units', loc),
                    ),
                    const SizedBox(height: 8),
                    _sellingUnitsSection(
                      loc,
                      state: sellingUnitsState,
                      canCreate: canCreate,
                      canUpdate: canUpdate,
                      canArchive: canArchive,
                      lockedByVariants: hasActiveVariants,
                    ),
                    // Phase 6 correction — purchase units
                    const SizedBox(height: 16),
                    _sectionHeader(
                      theme,
                      AppStrings.t('manage_purchase_units', loc),
                    ),
                    const SizedBox(height: 8),
                    _purchaseUnitsSection(
                      loc,
                      state: purchaseUnitsState,
                      canCreate: canCreate,
                      canUpdate: canUpdate,
                      canArchive: canArchive,
                    ),
                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        _error!,
                        key: const Key('product-form-error'),
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        ),
      ),
      ),
      actions: [
        TextButton(
          key: const Key('product-form-cancel'),
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: Text(AppStrings.t('cancel', loc)),
        ),
        ElevatedButton(
          key: const Key('product-form-submit'),
          onPressed: _saving ? null : _submit,
          child: Text(AppStrings.t('save', loc)),
        ),
      ],
    );
  }

  /// Phase 17 — live profit / markup for the Pricing section.
  ///
  /// Both figures come from [productFormProfitMarkup] and are DISPLAY
  /// ONLY: profit is `price - cost`, markup is `(price - cost) / cost`
  /// — the percentage the price adds ON TOP of the cost, not the margin
  /// on the selling price (the products table keeps showing true
  /// margin). A zero or unparsable cost yields no percentage — never
  /// divide by zero, the same rule the pack form applies to its
  /// estimated margin.
  Widget _profitMarkupRow(ThemeData theme, String loc) {
    final (profit, markup) = productFormProfitMarkup(_price.text, _cost.text);

    final cs = theme.colorScheme;
    Widget block(String key, String label, String value, {Color? color}) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurface.withValues(alpha: 0.6),
            ),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            key: Key(key),
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
              color: color ?? cs.onSurface,
            ),
          ),
        ],
      );
    }

    final profitColor = profit != null && profit.startsWith('-')
        ? cs.error
        : cs.primary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: cs.outline.withValues(alpha: 0.12)),
      ),
      child: Row(
        children: [
          Expanded(
            child: block(
              'product-form-profit',
              AppStrings.t('profit', loc),
              profit ?? '—',
              color: profitColor,
            ),
          ),
          Container(
            width: 1,
            height: 28,
            color: cs.outline.withValues(alpha: 0.18),
          ),
          Expanded(
            child: block(
              'product-form-markup',
              AppStrings.t('markup', loc),
              markup ?? '—',
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionHeader(ThemeData theme, String text) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          text,
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w700,
            color: theme.colorScheme.primary,
          ),
        ),
        const SizedBox(height: 6),
        Divider(
          height: 1,
          thickness: 1,
          color: theme.colorScheme.outline.withValues(alpha: 0.18),
        ),
      ],
    );
  }

  /// Phase 6 — variants list with add/edit/archive.
  /// Create mode: staged local rows (submitted with the product).
  /// Edit mode: loaded via variantsProvider (includeArchived).
  ///
  /// TASK 5 XOR: a product may have variants OR selling units, never
  /// both — the add button is disabled while any selling unit is
  /// active (backend enforces the same rule on create).
  Widget _variantsSection(
    String loc, {
    required VariantsState state,
    required bool canCreate,
    required bool canUpdate,
    required bool canArchive,
    bool lockedByUnits = false,
  }) {
    final theme = Theme.of(context);
    final items = _isEdit ? state.items : _stagedVariants;
    final pid = _isEdit ? widget.product!.id : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (canCreate)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                TextButton.icon(
                  key: const Key('add-variant-button'),
                  onPressed: lockedByUnits
                      ? null
                      : () async {
                          final result = await showVariantFormDialog(
                            context,
                            productId: pid,
                            staged: !_isEdit,
                          );
                          if (result is Map<String, dynamic>) {
                            if (!mounted) return;
                            setState(() {
                              _stagedVariants.add(
                                VariantModel(
                                  id: _stagedId('var'),
                                  productId: '',
                                  name: '${result['name']}',
                                  barcode: result['barcode'] as String?,
                                  sku: result['sku'] as String?,
                                  price: result['price']?.toString(),
                                  cost: result['cost']?.toString(),
                                  quantity: '${result['quantity'] ?? '0'}',
                                ),
                              );
                            });
                          } else if (result == true && pid != null) {
                            ref
                                .read(variantsProvider.notifier)
                                .load(pid, includeArchived: true);
                          }
                        },
                  icon: const Icon(Icons.add, size: 18),
                  label: Text(AppStrings.t('add_variant', loc)),
                ),
                if (lockedByUnits)
                  Text(
                    AppStrings.t('variants_locked_by_units', loc),
                    key: const Key('variants-locked-hint'),
                    style: theme.textTheme.bodySmall,
                  ),
              ],
            ),
          ),
        if (_isEdit && state.loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: LinearProgressIndicator(),
          )
        else if (items.isEmpty)
          Text(
            AppStrings.t('no_variants', loc),
            key: const Key('variants-empty'),
            style: theme.textTheme.bodySmall,
          )
        else
          for (final v in items)
            Padding(
              key: Key('variant-row-${v.id}'),
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  Expanded(
                    // Bidi: variant name / archived label stay natural;
                    // the grouped price and the barcode are LTR isolates
                    // (they would otherwise swap after an Arabic name —
                    // W7).
                    child: Text(
                      '${v.name}'
                      '${v.price != null ? ' · ${bidiIsolateLtr(formatGrouped(v.price!))}' : ''}'
                      '${v.barcode != null ? ' · ${bidiIsolateLtr(v.barcode!)}' : ''}'
                      '${v.isArchived ? ' · ${AppStrings.t('archived_variant', loc)}' : ''}',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (v.isArchived)
                    Padding(
                      key: Key('variant-archived-badge-${v.id}'),
                      padding: const EdgeInsetsDirectional.only(end: 4),
                      child: Icon(
                        Icons.archive_outlined,
                        size: 16,
                        color: theme.colorScheme.outline,
                      ),
                    ),
                  if (canUpdate && !v.isArchived && _isEdit)
                    IconButton(
                      key: Key('edit-variant-${v.id}'),
                      tooltip: AppStrings.t('edit_variant', loc),
                      icon: const Icon(Icons.edit, size: 18),
                      onPressed: () async {
                        final ok = await showVariantFormDialog(
                          context,
                          productId: pid,
                          variant: v,
                        );
                        if (ok == true && pid != null && mounted) {
                          ref
                              .read(variantsProvider.notifier)
                              .load(pid, includeArchived: true);
                        }
                      },
                    ),
                  if (canArchive && !v.isArchived && _isEdit)
                    IconButton(
                      key: Key('archive-variant-${v.id}'),
                      tooltip: AppStrings.t('archive_variant', loc),
                      icon: const Icon(Icons.archive_outlined, size: 18),
                      onPressed: () async {
                        final err = await ref
                            .read(variantsProvider.notifier)
                            .archive(pid!, v.id);
                        if (!mounted) return;
                        if (err != null) {
                          setState(() => _error = err);
                        } else {
                          _showArchiveSnack(loc, 'variant_archived');
                        }
                      },
                    ),
                  if (canArchive && _isEdit)
                    IconButton(
                      key: Key('delete-variant-${v.id}'),
                      tooltip: AppStrings.t('delete_variant', loc),
                      icon: Icon(
                        Icons.delete_outline,
                        size: 18,
                        color: theme.colorScheme.error,
                      ),
                      onPressed: () => _confirmPermanentDelete(
                        loc,
                        confirmKey: 'confirm-delete-variant',
                        onConfirm: () async {
                          final err = await ref
                              .read(variantsProvider.notifier)
                              .deletePermanently(pid!, v.id);
                          if (!mounted) return;
                          if (err != null) {
                            setState(() => _error = err);
                          } else {
                            _showArchiveSnack(loc, 'variant_deleted');
                          }
                        },
                      ),
                    ),
                  if (!_isEdit && canUpdate)
                    IconButton(
                      key: Key('remove-staged-variant-${v.id}'),
                      tooltip: AppStrings.t('delete', loc),
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: () => setState(
                        () => _stagedVariants.removeWhere((x) => x.id == v.id),
                      ),
                    ),
                ],
              ),
            ),
      ],
    );
  }

  /// Phase 6 — selling units list with add/edit/archive.
  ///
  /// TASK 5 XOR: the add button is disabled while any variant is
  /// active (backend enforces the same rule on create).
  Widget _sellingUnitsSection(
    String loc, {
    required SellingUnitsState state,
    required bool canCreate,
    required bool canUpdate,
    required bool canArchive,
    bool lockedByVariants = false,
  }) {
    final theme = Theme.of(context);
    final items = _isEdit ? state.items : _stagedSellingUnits;
    final pid = _isEdit ? widget.product!.id : null;
    final hasBase = items.any((u) => u.isBaseUnit && !u.isArchived);
    // ONE selling unit per product. Archived rows are history: they never
    // block a replacement, and deleting the active one re-enables Add.
    final hasActiveUnit = items.any((u) => !u.isArchived);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (canCreate)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                TextButton.icon(
                  key: const Key('add-selling-unit-button'),
                  onPressed: (lockedByVariants || hasActiveUnit)
                      ? null
                      : () async {
                          final result = await showSellingUnitFormDialog(
                            context,
                            productId: pid,
                            canCreateBaseUnit: !hasBase,
                            staged: !_isEdit,
                          );
                          if (result is Map<String, dynamic>) {
                            if (!mounted) return;
                            setState(() {
                              _stagedSellingUnits.add(
                                SellingUnitModel(
                                  id: _stagedId('su'),
                                  productId: '',
                                  name: '${result['name']}',
                                  unitType: '${result['unit_type'] ?? 'piece'}',
                                  multiplier: '${result['multiplier'] ?? '1'}',
                                  barcode: result['barcode'] as String?,
                                  sellingPrice: result['selling_price']
                                      ?.toString(),
                                  isBaseUnit:
                                      result['is_base_unit'] as bool? ?? false,
                                ),
                              );
                            });
                          } else if (result == true && pid != null) {
                            ref
                                .read(sellingUnitsProvider.notifier)
                                .load(pid, includeArchived: true);
                          }
                        },
                  icon: const Icon(Icons.add, size: 18),
                  label: Text(AppStrings.t('add_selling_unit', loc)),
                ),
                if (lockedByVariants)
                  Text(
                    AppStrings.t('units_locked_by_variants', loc),
                    key: const Key('selling-units-locked-hint'),
                    style: theme.textTheme.bodySmall,
                  )
                else if (hasActiveUnit)
                  Text(
                    AppStrings.t('selling_unit_limit_hint', loc),
                    key: const Key('selling-units-limit-hint'),
                    style: theme.textTheme.bodySmall,
                  ),
              ],
            ),
          ),
        if (_isEdit && state.loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: LinearProgressIndicator(),
          )
        else if (items.isEmpty)
          Text(
            AppStrings.t('no_selling_units', loc),
            key: const Key('selling-units-empty'),
            style: theme.textTheme.bodySmall,
          )
        else
          for (final u in items)
            Padding(
              key: Key('selling-unit-row-${u.id}'),
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${u.name}'
                      ' · ${AppStrings.unitLabel(u.unitType, loc)}'
                      ' · ×${u.multiplier}'
                      '${u.sellingPrice != null ? ' · ${u.sellingPrice}' : ''}'
                      '${u.isBaseUnit ? ' · ${AppStrings.t('base_unit', loc)}' : ''}'
                      '${u.isArchived ? ' · ${AppStrings.t('archived_unit', loc)}' : ''}',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (u.isArchived)
                    Padding(
                      key: Key('selling-unit-archived-badge-${u.id}'),
                      padding: const EdgeInsetsDirectional.only(end: 4),
                      child: Icon(
                        Icons.archive_outlined,
                        size: 16,
                        color: theme.colorScheme.outline,
                      ),
                    ),
                  if (canUpdate && !u.isArchived && _isEdit)
                    IconButton(
                      key: Key('edit-selling-unit-${u.id}'),
                      tooltip: AppStrings.t('edit_selling_unit', loc),
                      icon: const Icon(Icons.edit, size: 18),
                      onPressed: () async {
                        final ok = await showSellingUnitFormDialog(
                          context,
                          productId: pid,
                          unit: u,
                          canCreateBaseUnit: !hasBase,
                        );
                        if (ok == true && pid != null && mounted) {
                          ref
                              .read(sellingUnitsProvider.notifier)
                              .load(pid, includeArchived: true);
                        }
                      },
                    ),
                  if (canArchive && !u.isArchived && _isEdit)
                    IconButton(
                      key: Key('archive-selling-unit-${u.id}'),
                      tooltip: AppStrings.t('archive_selling_unit', loc),
                      icon: const Icon(Icons.archive_outlined, size: 18),
                      onPressed: () async {
                        final err = await ref
                            .read(sellingUnitsProvider.notifier)
                            .archive(pid!, u.id);
                        if (!mounted) return;
                        if (err != null) {
                          setState(() => _error = err);
                        } else {
                          _showArchiveSnack(loc, 'selling_unit_archived');
                        }
                      },
                    ),
                  if (canArchive && _isEdit)
                    IconButton(
                      key: Key('delete-selling-unit-${u.id}'),
                      tooltip: AppStrings.t('delete_selling_unit', loc),
                      icon: Icon(
                        Icons.delete_outline,
                        size: 18,
                        color: theme.colorScheme.error,
                      ),
                      onPressed: () => _confirmPermanentDelete(
                        loc,
                        confirmKey: 'confirm-delete-selling-unit',
                        onConfirm: () async {
                          final err = await ref
                              .read(sellingUnitsProvider.notifier)
                              .deletePermanently(pid!, u.id);
                          if (!mounted) return;
                          if (err != null) {
                            setState(() => _error = err);
                          } else {
                            _showArchiveSnack(loc, 'selling_unit_deleted');
                          }
                        },
                      ),
                    ),
                  if (!_isEdit && canUpdate)
                    IconButton(
                      key: Key('remove-staged-selling-unit-${u.id}'),
                      tooltip: AppStrings.t('delete', loc),
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: () => setState(
                        () => _stagedSellingUnits.removeWhere(
                          (x) => x.id == u.id,
                        ),
                      ),
                    ),
                ],
              ),
            ),
      ],
    );
  }

  /// Phase 6 correction — purchase units list with add/edit/archive.
  Widget _purchaseUnitsSection(
    String loc, {
    required PurchaseUnitsState state,
    required bool canCreate,
    required bool canUpdate,
    required bool canArchive,
  }) {
    final theme = Theme.of(context);
    final items = _isEdit ? state.items : _stagedPurchaseUnits;
    final pid = _isEdit ? widget.product!.id : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (canCreate)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              key: const Key('add-purchase-unit-button'),
              onPressed: () async {
                final result = await showPurchaseUnitFormDialog(
                  context,
                  productId: pid,
                  staged: !_isEdit,
                );
                if (result is Map<String, dynamic>) {
                  if (!mounted) return;
                  setState(() {
                    _stagedPurchaseUnits.add(
                      PurchaseUnitModel(
                        id: _stagedId('pu'),
                        productId: '',
                        name: '${result['name']}',
                        unitType: '${result['unit_type'] ?? 'piece'}',
                        multiplier: '${result['multiplier'] ?? '1'}',
                        barcode: result['barcode'] as String?,
                        isDefault: result['is_default'] as bool? ?? false,
                      ),
                    );
                  });
                } else if (result == true && pid != null) {
                  ref
                      .read(purchaseUnitsProvider.notifier)
                      .load(pid, includeArchived: true);
                }
              },
              icon: const Icon(Icons.add, size: 18),
              label: Text(AppStrings.t('add_purchase_unit', loc)),
            ),
          ),
        if (_isEdit && state.loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: LinearProgressIndicator(),
          )
        else if (items.isEmpty)
          Text(
            AppStrings.t('no_purchase_units', loc),
            key: const Key('purchase-units-empty'),
            style: theme.textTheme.bodySmall,
          )
        else
          for (final u in items)
            Padding(
              key: Key('purchase-unit-row-${u.id}'),
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${u.name}'
                      ' · ${AppStrings.unitLabel(u.unitType, loc)}'
                      ' · ×${u.multiplier}'
                      '${u.fullPackages != null && u.fullPackages != '0' ? ' · ${AppStrings.t('full_packages', loc)}: ${u.fullPackages}' : ''}'
                      '${u.isDefault ? ' · ${AppStrings.t('is_default_purchase_unit', loc)}' : ''}'
                      '${u.isArchived ? ' · ${AppStrings.t('archived_purchase_unit', loc)}' : ''}',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (u.isArchived)
                    Padding(
                      key: Key('purchase-unit-archived-badge-${u.id}'),
                      padding: const EdgeInsetsDirectional.only(end: 4),
                      child: Icon(
                        Icons.archive_outlined,
                        size: 16,
                        color: theme.colorScheme.outline,
                      ),
                    ),
                  if (canUpdate && !u.isArchived && _isEdit)
                    IconButton(
                      key: Key('edit-purchase-unit-${u.id}'),
                      tooltip: AppStrings.t('edit_purchase_unit', loc),
                      icon: const Icon(Icons.edit, size: 18),
                      onPressed: () async {
                        final ok = await showPurchaseUnitFormDialog(
                          context,
                          productId: pid,
                          unit: u,
                        );
                        if (ok == true && pid != null && mounted) {
                          ref
                              .read(purchaseUnitsProvider.notifier)
                              .load(pid, includeArchived: true);
                        }
                      },
                    ),
                  if (canArchive && !u.isArchived && _isEdit)
                    IconButton(
                      key: Key('archive-purchase-unit-${u.id}'),
                      tooltip: AppStrings.t('archive_purchase_unit', loc),
                      icon: const Icon(Icons.archive_outlined, size: 18),
                      onPressed: () async {
                        final err = await ref
                            .read(purchaseUnitsProvider.notifier)
                            .archive(pid!, u.id);
                        if (!mounted) return;
                        if (err != null) {
                          setState(() => _error = err);
                        } else {
                          _showArchiveSnack(loc, 'purchase_unit_archived');
                        }
                      },
                    ),
                  if (canArchive && _isEdit)
                    IconButton(
                      key: Key('delete-purchase-unit-${u.id}'),
                      tooltip: AppStrings.t('delete_purchase_unit', loc),
                      icon: Icon(
                        Icons.delete_outline,
                        size: 18,
                        color: theme.colorScheme.error,
                      ),
                      onPressed: () => _confirmPermanentDelete(
                        loc,
                        confirmKey: 'confirm-delete-purchase-unit',
                        onConfirm: () async {
                          final err = await ref
                              .read(purchaseUnitsProvider.notifier)
                              .deletePermanently(pid!, u.id);
                          if (!mounted) return;
                          if (err != null) {
                            setState(() => _error = err);
                          } else {
                            _showArchiveSnack(loc, 'purchase_unit_deleted');
                          }
                        },
                      ),
                    ),
                  if (!_isEdit && canUpdate)
                    IconButton(
                      key: Key('remove-staged-purchase-unit-${u.id}'),
                      tooltip: AppStrings.t('delete', loc),
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: () => setState(
                        () => _stagedPurchaseUnits.removeWhere(
                          (x) => x.id == u.id,
                        ),
                      ),
                    ),
                ],
              ),
            ),
      ],
    );
  }

  void _showArchiveSnack(String loc, String messageKey) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(AppStrings.t(messageKey, loc))));
  }

  /// Confirmation gate for permanent (hard) deletion — the record is
  /// physically removed only when the backend confirms nothing from
  /// sales/purchases/invoices/inventory references it (otherwise the
  /// provider returns a localized "in use — archive instead" message).
  Future<void> _confirmPermanentDelete(
    String loc, {
    required String confirmKey,
    required Future<void> Function() onConfirm,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(AppStrings.t('delete_permanently_confirm_title', loc)),
        content: Text(
          AppStrings.t('delete_permanently_confirm_message', loc),
          key: const Key('permanent-delete-confirm-message'),
        ),
        actions: [
          TextButton(
            key: const Key('permanent-delete-cancel'),
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(AppStrings.t('cancel', loc)),
          ),
          TextButton(
            key: Key(confirmKey),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              AppStrings.t('delete_permanently', loc),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await onConfirm();
    }
  }

  /// Two-column field row on wide dialogs; stacks vertically when narrow.
  Widget _fieldRow({required bool narrow, required List<Widget> children}) {
    if (narrow) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0) const SizedBox(height: 12),
            children[i],
          ],
        ],
      );
    }
    return Row(
      children: [
        for (var i = 0; i < children.length; i++) ...[
          if (i > 0) const SizedBox(width: 12),
          Expanded(child: children[i]),
        ],
      ],
    );
  }

  /// Additional (secondary) barcodes: ONE always-visible input per code,
  /// each with its own Remove action, plus a `+ Add Barcode` action. The
  /// main barcode above is never listed or modified here — it keeps its own
  /// field and label.
  ///
  /// The section is rendered even with no secondary code yet (one empty
  /// input), so it can be seen and used without opening another dialog. The
  /// inputs are part of Up/Down navigation — see [_navigationOrder].
  Widget _additionalBarcodesSection(String loc) {
    final theme = Theme.of(context);
    final label = AppStrings.t('secondary_barcode', loc);
    return Column(
      key: const Key('product-additional-barcodes'),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          AppStrings.t('additional_barcodes', loc),
          style: theme.textTheme.labelLarge?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 6),
        for (var i = 0; i < _extraFields.length; i++)
          Padding(
            key: Key('product-barcode-row-${_extraFields[i].id}'),
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: TextField(
                    key: Key(
                      'product-extra-barcode-field-${_extraFields[i].id}',
                    ),
                    controller: _extraFields[i].controller,
                    focusNode: _extraFields[i].focusNode,
                    decoration: InputDecoration(
                      labelText: '$label ${i + 1}',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  key: Key('product-barcode-remove-${_extraFields[i].id}'),
                  tooltip: AppStrings.t('remove_barcode', loc),
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: () => _removeExtraField(_extraFields[i]),
                ),
              ],
            ),
          ),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            key: const Key('product-add-barcode-button'),
            onPressed: _addExtraField,
            icon: const Icon(Icons.add, size: 18),
            label: Text(AppStrings.t('add_barcode', loc)),
          ),
        ),
        if (_barcodeError != null) ...[
          const SizedBox(height: 4),
          Text(
            _barcodeError!,
            key: const Key('product-barcode-error'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
        ],
      ],
    );
  }

  Widget _imageSection(String loc) {
    final hasImage = _imagePath != null && _imagePath!.trim().isNotEmpty;
    final path = _imagePath?.trim() ?? '';
    final validFile = hasImage && File(path).existsSync();

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Preview
        Container(
          key: const Key('product-image-preview'),
          width: 100,
          height: 100,
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: Theme.of(context).colorScheme.outlineVariant,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: validFile
              ? Image.file(
                  File(path),
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) =>
                      _imagePlaceholder(loc, invalid: true),
                )
              : _imagePlaceholder(loc, invalid: hasImage && !validFile),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                hasImage
                    ? path.split(RegExp(r'[\\/]')).last
                    : AppStrings.t('no_image', loc),
                key: const Key('product-image-name'),
                style: Theme.of(context).textTheme.bodySmall,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ElevatedButton.icon(
                    key: const Key('product-image-choose'),
                    onPressed: _pickImage,
                    icon: const Icon(Icons.image_outlined, size: 18),
                    label: Text(
                      hasImage
                          ? AppStrings.t('change_image', loc)
                          : AppStrings.t('choose_image', loc),
                    ),
                  ),
                  if (hasImage)
                    OutlinedButton.icon(
                      key: const Key('product-image-remove'),
                      onPressed: _removeImage,
                      icon: const Icon(Icons.close, size: 18),
                      label: Text(AppStrings.t('remove_image', loc)),
                    ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _imagePlaceholder(String loc, {bool invalid = false}) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            invalid ? Icons.broken_image_outlined : Icons.image_outlined,
            size: 28,
            color: Theme.of(context).colorScheme.outline,
          ),
          const SizedBox(height: 4),
          Text(
            invalid
                ? AppStrings.t('unsupported_image', loc)
                : AppStrings.t('no_image', loc),
            key: const Key('product-image-placeholder'),
            style: Theme.of(context).textTheme.labelSmall,
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }
}
