// Purchase line editor dialog (Phase 11).
//
// Owns one draft line: product selection (searchable picker), optional
// variant, optional purchase-unit dropdown (multiplier shown — whole
// packages only), quantity and unit cost with a computed display line
// total. Integer milli math only — NO PMP math ever happens here; the
// server is authoritative for all valuation.
//
// Per-line "Total cost" mode: when the checkbox is on, the amount typed
// in the cost field is the TOTAL cost of the whole entered quantity and
// the per-document-unit cost is derived (total ÷ qty, half-up). The
// staged line always stores the canonical per-unit cost — the checkbox
// is transient UI state only, never persisted or sent to the server.
//
// Keyboard-first: Enter in quantity/cost submits the line when valid.
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/numeric_text.dart';
import '../../core/dialog_keyboard.dart';
import '../../core/strings.dart';
import '../../core/validation/form_validation.dart';
import '../../l10n/locale_provider.dart';
import '../auth/auth_provider.dart';
import '../products/models.dart';
import '../products/product_form_dialog.dart';
import 'purchase_history_dialog.dart';
import 'purchase_models.dart';
import 'purchase_pickers.dart';
import '../../core/responsive/responsive.dart';

/// Returns the staged line, or null when the dialog was dismissed.
Future<DraftLine?> showPurchaseLineDialog(
  BuildContext context, {
  DraftLine? initial,
}) {
  return showDialog<DraftLine>(
    context: context,
    builder: (_) => PurchaseLineDialog(initial: initial),
  );
}

class PurchaseLineDialog extends ConsumerStatefulWidget {
  final DraftLine? initial;

  const PurchaseLineDialog({super.key, this.initial});

  @override
  ConsumerState<PurchaseLineDialog> createState() => _PurchaseLineDialogState();
}

class _PurchaseLineDialogState extends ConsumerState<PurchaseLineDialog>
    with FormValidationMixin<PurchaseLineDialog> {
  ProductModel? _product;
  List<VariantModel> _variants = const [];
  List<PurchaseUnitModel> _units = const [];
  bool _loadingChoices = false;

  String? _variantId;
  String? _unitId;

  /// When true the amount typed in the cost field is the TOTAL cost of
  /// the whole entered quantity; the per-unit cost used everywhere
  /// downstream is derived from it (never persisted as a flag — the
  /// staged/saved line always stores the canonical per-unit cost).
  bool _totalCostMode = false;

  late final TextEditingController _qty;
  late final TextEditingController _cost;

  /// Base catalog selling price the operator wants applied when this
  /// invoice is received. Empty = leave the catalog price untouched.
  late final TextEditingController _sellPrice;

  /// Latest received purchase + current catalog price for the selected
  /// product (null until loaded, or when the lookup failed).
  PurchaseProductIntel? _intel;
  bool _intelLoading = false;

  /// True when the intelligence lookup FAILED (network, 404 on an older
  /// server, parse error). The card stays on screen and says so — hiding it
  /// also hid the history button and left both fields silently empty.
  bool _intelError = false;
  int _intelRequestId = 0;

  /// Text the last auto-suggestion put in the cost field. It lets a unit
  /// change recompute the suggestion only while the operator has not typed
  /// over it — a value they entered is never replaced behind their back.
  String? _suggestedCostText;

  /// Same tracking for the selling price: an auto-filled catalog price is
  /// refreshed when the variant changes, a price the operator typed is not.
  String? _suggestedPriceText;

  final bool _saving = false;
  String? _error;

  bool get _isEdit => widget.initial != null;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    _qty = TextEditingController(text: initial?.quantity ?? '');
    _cost = TextEditingController(text: initial?.unitCost ?? '');
    _sellPrice = TextEditingController(text: initial?.sellingPrice ?? '');
    if (initial != null) {
      // Prefill from the stored draft line: only ids/names are needed.
      _product = ProductModel(id: initial.productId, name: initial.productName);
      _variantId = initial.variantId;
      _unitId = initial.purchaseUnitId;
      _loadChoices(
        initial.productId,
        initialVariantId: initial.variantId,
        initialUnitId: initial.purchaseUnitId,
      );
      // Editing an existing line: load the intelligence for CONTEXT only —
      // the stored quantity/cost/price must never be replaced.
      _loadIntel(
        initial.productId,
        applySuggestions: false,
        variantId: initial.variantId,
        baseOnly: initial.variantId == null,
      );
    }
  }

  @override
  void dispose() {
    _qty.dispose();
    _cost.dispose();
    _sellPrice.dispose();
    super.dispose();
  }

  /// Loads the latest received purchase + current catalog price.
  ///
  /// [applySuggestions] is true only when the PRODUCT CHANGED: then the
  /// cost and selling-price fields are replaced by this product's own
  /// values (or emptied when it has none) so the previous product's
  /// numbers can never be carried over. A stale response is discarded by
  /// [_intelRequestId].
  /// Loads the latest received purchase + current catalog price.
  ///
  /// [applySuggestions] replaces the cost field with this target's own
  /// suggestion. [variantId] scopes the lookup to one variant
  /// (`baseOnly` covers the no-variant case) because variants have their
  /// own stock and price — mixing them would suggest another article's
  /// cost. A stale response is discarded by [_intelRequestId].
  Future<void> _loadIntel(
    String productId, {
    required bool applySuggestions,
    String? variantId,
    bool baseOnly = false,
  }) async {
    final requestId = ++_intelRequestId;
    setState(() {
      _intelLoading = true;
      _intel = null;
      _intelError = false;
    });
    final dio = ref.read(apiClientProvider).dio;
    final scopedBaseOnly = baseOnly && variantId == null;
    try {
      final response = await dio.get(
        '/api/v1/purchases/history',
        queryParameters: {
          'product_id': productId,
          'variant_id': ?variantId,
          if (scopedBaseOnly) 'base_only': true,
          'page': 1,
          'page_size': 5,
        },
      );
      if (!mounted || requestId != _intelRequestId) return;
      final intel = PurchaseProductIntel.fromJson(
        response.data as Map<String, dynamic>? ?? const {},
      );
      setState(() {
        _intel = intel;
        _intelLoading = false;
        _intelError = false;
        if (applySuggestions) {
          final suggestion = _suggestionForUnit(_selectedUnit?.multiplier);
          _cost.text = suggestion ?? '';
          _suggestedCostText = suggestion;
          _error = null;
        }
        // The catalog price is offered for a field the operator has not
        // filled in yet (or that still holds a PREVIOUS suggestion, e.g.
        // after a variant switch); a value typed by the operator, or the
        // one stored on a draft line, is never overwritten here.
        final priceUntouched =
            _sellPrice.text.trim().isEmpty ||
            _sellPrice.text.trim() == _suggestedPriceText;
        if (applySuggestions || priceUntouched) {
          final price = intel.currentSellingPrice;
          final text = price == null ? '' : formatMoneyPlain(price);
          _sellPrice.text = text;
          _suggestedPriceText = text;
        }
      });
    } catch (_) {
      if (!mounted || requestId != _intelRequestId) return;
      // The lookup is advisory: a failure never blocks the purchase, but it
      // must stay VISIBLE. Hiding the whole card on a failed request is what
      // made the dialog look like it had no intelligence at all — no latest
      // purchase, no current price, no history button, and both fields empty.
      setState(() {
        _intel = null;
        _intelLoading = false;
        _intelError = true;
        if (applySuggestions) {
          // Never keep the PREVIOUS product's numbers for one whose
          // intelligence could not be read.
          _cost.clear();
          _suggestedCostText = null;
          _sellPrice.clear();
        }
      });
    }
  }

  /// Re-runs the intelligence lookup for the current product/variant — the
  /// recovery path offered by the card's error state.
  Future<void> _retryIntel() async {
    final product = _product;
    if (product == null) return;
    await _loadIntel(
      product.id,
      applySuggestions: _cost.text.trim().isEmpty,
      variantId: _variantId,
      baseOnly: _variantId == null,
    );
  }

  Future<void> _openHistory() async {
    final product = _product;
    if (product == null) return;
    await showPurchaseHistoryDialog(
      context,
      productId: product.id,
      productName: product.name,
      variantId: _variantId,
      variantName: _selectedVariant?.name,
    );
  }

  Future<void> _loadChoices(
    String productId, {
    String? initialVariantId,
    String? initialUnitId,
  }) async {
    setState(() {
      _loadingChoices = true;
      _variants = const [];
      _units = const [];
    });
    final dio = ref.read(apiClientProvider).dio;
    try {
      final results = await Future.wait([
        dio.get(
          '/api/v1/products/$productId/variants',
          queryParameters: {'page_size': 50},
        ),
        dio.get(
          '/api/v1/products/$productId/purchase-units',
          queryParameters: {'include_archived': false},
        ),
      ]);
      if (!mounted) return;
      final variantData = results[0].data as Map<String, dynamic>? ?? const {};
      final unitData = results[1].data as Map<String, dynamic>? ?? const {};
      setState(() {
        _variants = (variantData['items'] as List<dynamic>? ?? const [])
            .map((e) => VariantModel.fromJson(e as Map<String, dynamic>))
            .where((v) => !v.isArchived)
            .toList();
        _units = (unitData['items'] as List<dynamic>? ?? const [])
            .map((e) => PurchaseUnitModel.fromJson(e as Map<String, dynamic>))
            .where((u) => !u.isArchived)
            .toList();
        _loadingChoices = false;
        if (initialVariantId != null &&
            !_variants.any((v) => v.id == initialVariantId)) {
          _variantId = null;
        }
        if (initialUnitId != null &&
            !_units.any((u) => u.id == initialUnitId)) {
          _unitId = null;
        }
      });
    } on DioException catch (_) {
      if (!mounted) return;
      setState(() {
        _loadingChoices = false;
        _variants = const [];
        _units = const [];
      });
    }
  }

  Future<void> _pickProduct() async {
    final product = await showPurchaseProductPicker(context);
    if (product == null || !mounted) return;
    _selectProduct(product);
    await _loadChoices(product.id);
    // No variant is selected yet, so compare with base-product purchases.
    await _loadIntel(product.id, applySuggestions: true, baseOnly: true);
  }

  /// Switches the dialog to [product] and drops every value that belonged
  /// to the previous one (cost, selling price, variant, unit, intel).
  ///
  /// [clearTypedValues] is false for the quick-add sub-flow: that creates a
  /// BRAND-NEW product for the line being typed (no picker choice, no
  /// existing product's history), so the operator's quantity/cost are kept.
  void _selectProduct(ProductModel product, {bool clearTypedValues = true}) {
    clearAllFieldErrors();
    setState(() {
      _product = product;
      _variantId = null;
      _unitId = null;
      _error = null;
      _intel = null;
      _intelError = false;
      _suggestedCostText = null;
      _suggestedPriceText = null;
      if (clearTypedValues) {
        _cost.clear();
        _sellPrice.clear();
      }
    });
  }

  /// Quick-add: open the full product form, then select the freshly
  /// created product and reload its variant/unit choices without
  /// re-opening the picker. Quantity/cost fields are untouched. A
  /// cancelled form keeps the current product selection.
  Future<void> _quickAddProduct() async {
    final created = await showProductFormDialog(context);
    if (created == null || !mounted) return;
    _selectProduct(created, clearTypedValues: false);
    await _loadChoices(created.id);
    await _loadIntel(created.id, applySuggestions: false, baseOnly: true);
  }

  /// Cost suggestion for the CURRENT document unit.
  ///
  /// The stored history is per document unit, so it is first normalised to
  /// the product's BASE unit (`base_unit_cost`) and only then re-expressed
  /// in the selected package. A Box ×24 at 2 400 therefore suggests 100 for
  /// a piece line, and 2 400 for a Box line. Returns null when there is no
  /// comparable history or the multiplier cannot be parsed — the field is
  /// then left empty rather than showing a misleading figure.
  String? _suggestionForUnit(String? multiplier) {
    final latest = _intel?.latest;
    if (latest == null) return null;
    final baseMilli = moneyToMilli(
      latest.baseUnitEquivalent ?? latest.unitCost,
    );
    if (baseMilli == null) return null;
    var unitMilli = 1000;
    if (multiplier != null && multiplier.trim().isNotEmpty) {
      final parsed = moneyToMilli(multiplier);
      if (parsed == null || parsed <= 0) return null;
      unitMilli = parsed;
    }
    final value = unitMilli == 1000
        ? baseMilli
        : (baseMilli * unitMilli + 500) ~/ 1000;
    return formatMoneyPlain(milliToMoney(value));
  }

  /// Unit change: an untouched auto-suggested cost is recomputed for the
  /// new unit (a per-piece suggestion must never be silently reinterpreted
  /// as a per-box cost). Text the operator typed is left alone.
  void _onUnitChanged(String? value) {
    clearFieldError('qty');
    setState(() {
      _unitId = value;
      _error = null;
      final wasSuggestion =
          _suggestedCostText != null && _cost.text.trim() == _suggestedCostText;
      if (wasSuggestion) {
        final next = _suggestionForUnit(_selectedUnit?.multiplier);
        _cost.text = next ?? '';
        _suggestedCostText = next;
      }
    });
  }

  /// Variant change: variants hold their own stock and price, so the
  /// intelligence is reloaded scoped to the new variant.
  Future<void> _onVariantChanged(String? value) async {
    setState(() {
      _variantId = value;
      _error = null;
    });
    final product = _product;
    if (product == null) return;
    final typedByOperator =
        _suggestedCostText == null || _cost.text.trim() != _suggestedCostText;
    await _loadIntel(
      product.id,
      applySuggestions: !typedByOperator,
      variantId: value,
      baseOnly: value == null,
    );
  }

  PurchaseUnitModel? get _selectedUnit {
    if (_unitId == null) return null;
    for (final u in _units) {
      if (u.id == _unitId) return u;
    }
    return null;
  }

  VariantModel? get _selectedVariant {
    if (_variantId == null) return null;
    for (final v in _variants) {
      if (v.id == _variantId) return v;
    }
    return null;
  }

  Map<String, String> _validateFields(String loc) {
    final errors = <String, String>{};
    if (_product == null) {
      errors['product'] = AppStrings.t('field_required', loc);
    }
    final qtyText = _qty.text.trim();
    if (qtyText.isEmpty || (qtyToMilli(qtyText) ?? 0) <= 0) {
      errors['qty'] = AppStrings.t('invalid_qty', loc);
    } else if (_selectedUnit != null && !isWholeQty(qtyText)) {
      errors['qty'] = AppStrings.t('purchase_line_invalid', loc);
    }
    final costText = _cost.text.trim();
    if (costText.isEmpty || moneyToMilli(costText) == null) {
      errors['cost'] = AppStrings.t('invalid_amount', loc);
    }
    // The selling price is OPTIONAL (empty = do not touch the catalog), but
    // a value the operator did type must be a valid non-negative amount.
    final priceText = _sellPrice.text.trim();
    if (priceText.isNotEmpty && moneyToMilli(priceText) == null) {
      errors['sell_price'] = AppStrings.t('invalid_amount', loc);
    }
    return errors;
  }

  void _submit(String loc) {
    final errors = _validateFields(loc);
    if (errors.isNotEmpty) {
      setState(() => _error = errors.values.first);
      handleValidationFailure(context, loc, errors);
      return;
    }
    clearAllFieldErrors();
    final product = _product!;
    final variant = _selectedVariant;
    final unit = _selectedUnit;
    // Canonical stored cost is ALWAYS per document unit. In total-cost
    // mode the typed amount is divided by the quantity here — _validate
    // already guarantees qty > 0 and a parsable cost, so the derivation
    // cannot fail or divide by zero.
    var unitCost = _cost.text.trim();
    if (_totalCostMode) {
      final derived = effectiveUnitCostMilli(
        quantity: _qty.text.trim(),
        cost: unitCost,
        totalCostMode: true,
      );
      if (derived == null) {
        setState(() => _error = AppStrings.t('invalid_amount', loc));
        return;
      }
      unitCost = milliToMoney(derived);
    }
    Navigator.pop(
      context,
      DraftLine(
        productId: product.id,
        productName: product.name,
        variantId: variant?.id,
        variantName: variant?.name,
        purchaseUnitId: unit?.id,
        purchaseUnitName: unit?.name,
        multiplier: unit?.multiplier,
        quantity: _qty.text.trim(),
        unitCost: unitCost,
        sellingPrice: _sellPrice.text.trim().isEmpty
            ? null
            : _sellPrice.text.trim(),
      ),
    );
  }

  String _formatDate(DateTime? value) {
    if (value == null) return '—';
    final local = value.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(local.day)}/${two(local.month)}/${local.year}';
  }

  /// Section A — what the operator needs to decide this purchase: the
  /// latest received cost, who supplied it and when, and the price the
  /// product currently sells at. Section C lives here too: the read-only
  /// history button sits with the information it expands.
  Widget _buildIntelCard(String loc, ThemeData theme) {
    final latest = _intel?.latest;
    final price = _intel?.currentSellingPrice;
    final currency = AppStrings.t('currency', loc);
    final baseUnit = AppStrings.unitLabel(_product?.unit, loc);
    return Container(
      key: const Key('purchase-line-intel'),
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.fromLTRB(10, 8, 8, 4),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(
          alpha: 0.55,
        ),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: theme.dividerColor),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_intelLoading)
            const SizedBox(
              height: 28,
              child: Center(
                child: SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else if (_intelError)
            // The lookup failed (older server, network, permissions). Say so
            // and offer a retry instead of making the card vanish: the
            // operator must still see WHY nothing was suggested.
            Row(
              children: [
                Icon(Icons.info_outline, size: 16, color: theme.hintColor),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    AppStrings.t('purchase_intel_unavailable', loc),
                    key: const Key('purchase-line-intel-error'),
                    style: theme.textTheme.bodySmall,
                  ),
                ),
                TextButton(
                  key: const Key('purchase-line-intel-retry'),
                  onPressed: _saving ? null : _retryIntel,
                  child: Text(AppStrings.t('retry', loc)),
                ),
              ],
            )
          else
            Wrap(
              spacing: 18,
              runSpacing: 6,
              children: [
                _InfoBit(
                  label: AppStrings.t('last_purchase_cost', loc),
                  value: latest == null
                      ? AppStrings.t('no_previous_purchase', loc)
                      : _lastCostText(latest, loc),
                  testKey: 'purchase-line-last-cost',
                ),
                if (latest != null)
                  _InfoBit(
                    label: AppStrings.t('last_purchase_supplier', loc),
                    value:
                        latest.supplierName ?? AppStrings.t('no_supplier', loc),
                    testKey: 'purchase-line-last-supplier',
                  ),
                if (latest != null)
                  _InfoBit(
                    label: AppStrings.t('purchase_date', loc),
                    value: _formatDate(latest.purchaseDate),
                    testKey: 'purchase-line-last-date',
                  ),
                if (latest != null)
                  _InfoBit(
                    label: AppStrings.t('invoice_number', loc),
                    value: latest.invoiceNumber.isEmpty
                        ? '—'
                        : latest.invoiceNumber,
                    testKey: 'purchase-line-last-invoice',
                  ),
                if (latest != null)
                  _InfoBit(
                    // The unit the cost was ACTUALLY paid in, never the
                    // one currently selected in the dropdown.
                    label: AppStrings.t('purchase_unit', loc),
                    value: _lastPurchaseUnitText(latest, baseUnit, loc),
                    testKey: 'purchase-line-last-unit',
                  ),
                _InfoBit(
                  label: AppStrings.t('current_selling_price', loc),
                  value: price == null
                      ? AppStrings.t('no_selling_price_configured', loc)
                      : '${formatMoney(price)} $currency',
                  testKey: 'purchase-line-current-price',
                ),
              ],
            ),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: TextButton.icon(
              key: const Key('purchase-line-history'),
              onPressed: _saving ? null : _openHistory,
              icon: const Icon(Icons.history, size: 18),
              label: Text(AppStrings.t('purchase_history', loc)),
            ),
          ),
        ],
      ),
    );
  }

  /// Original document unit of the latest purchase, e.g. `Box ×12`, or the
  /// product's base unit when it was bought loose.
  String _lastPurchaseUnitText(
    PurchaseHistoryEntry latest,
    String baseUnit,
    String loc,
  ) {
    final name = latest.purchaseUnitName;
    if (name == null || name.isEmpty) return baseUnit;
    final label = AppStrings.unitLabel(name, loc);
    final m = latest.unitMultiplier;
    return m == null || m == '1' ? label : '$label ×$m';
  }

  /// Live profitability of the line, in the product's BASE unit.
  ///
  /// [baseCostMilli] is the typed cost re-expressed per base unit, and the
  /// selling-price field holds the BASE catalog price — so a package cost is
  /// never subtracted from a per-piece price. Margin is GROSS (other
  /// expenses are not part of the purchase cost model):
  ///
  ///   profit = selling − cost
  ///   margin = (selling − cost) / selling × 100
  ///
  /// A missing/zero/invalid selling price yields an explicit unavailable
  /// state instead of a division by zero, and a below-cost price shows a
  /// clearly marked negative profit.
  Widget _buildProfit(String loc, ThemeData theme, int? baseCostMilli) {
    final currency = AppStrings.t('currency', loc);
    final baseUnit = AppStrings.unitLabel(_product?.unit, loc);
    final suffix = baseUnit.isEmpty ? '' : ' / $baseUnit';
    final sell = moneyToMilli(_sellPrice.text.trim());
    final available = baseCostMilli != null && sell != null && sell > 0;
    final Widget content;
    if (!available) {
      content = Text(
        AppStrings.t('profit_unavailable', loc),
        key: const Key('purchase-line-profit-unavailable'),
        style: theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
      );
    } else {
      final profit = sell - baseCostMilli;
      final negative = profit < 0;
      final percent = profit * 100.0 / sell;
      final color = negative
          ? theme.colorScheme.error
          : theme.colorScheme.primary;
      content = Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: _InfoBit(
              label: AppStrings.t('purchase_line_profit', loc),
              value: bidiIsolateLtr(
                '${negative ? '−' : '+'}${formatMoney(milliToMoney(profit.abs()))} '
                '$currency$suffix',
              ),
              testKey: 'purchase-line-profit',
              valueColor: color,
            ),
          ),
          Expanded(
            child: _InfoBit(
              label: AppStrings.t('purchase_line_margin', loc),
              value: bidiIsolateLtr('${percent.toStringAsFixed(1)}%'),
              testKey: 'purchase-line-margin',
              valueColor: color,
            ),
          ),
        ],
      );
    }
    return Container(
      key: const Key('purchase-line-profit-section'),
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(
          alpha: 0.35,
        ),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: theme.dividerColor),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          content,
          const SizedBox(height: 2),
          Text(
            AppStrings.t('gross_margin_note', loc),
            style: theme.textTheme.labelSmall?.copyWith(color: theme.hintColor),
          ),
        ],
      ),
    );
  }

  /// Latest cost WITH its document unit, plus the base-unit equivalent when
  /// the last purchase was packaged — a Box ×24 price must never read like
  /// a per-piece price.
  String _lastCostText(PurchaseHistoryEntry latest, String loc) {
    final currency = AppStrings.t('currency', loc);
    final amount = formatMoney(latest.unitCost);
    if (!latest.isPackageLine) return '$amount $currency';
    final unit = latest.purchaseUnitName;
    final unitLabel = unit == null || unit.isEmpty
        ? ''
        : ' / ${AppStrings.unitLabel(unit, loc)}';
    final base = formatMoney(latest.baseUnitEquivalent ?? latest.unitCost);
    final baseUnit = AppStrings.unitLabel(_product?.unit, loc);
    return '$amount $currency$unitLabel  ≈ $base $currency / $baseUnit';
  }

  /// Section B — how the typed cost compares with the last received one.
  ///
  /// Both sides are compared in the product's BASE unit, so a purchase made
  /// in cartons and one made in pieces remain comparable (a direct per-unit
  /// comparison would be off by the multiplier). The previous amount is
  /// always labelled with that base unit, and the original document figure
  /// stays visible when the last purchase was packaged.
  ///
  /// Outside total-cost mode only (where the typed amount is the whole line
  /// total, not a unit cost). Nothing here blocks saving: a price rise is
  /// information, not an error.
  Widget? _buildCostComparison(String loc, ThemeData theme) {
    final latest = _intel?.latest;
    if (latest == null) return null;
    if (_totalCostMode) return null;
    final prev = moneyToMilli(latest.baseUnitEquivalent ?? latest.unitCost);
    final next = baseUnitCostMilli(
      moneyToMilli(_cost.text.trim()),
      _selectedUnit?.multiplier,
    );
    if (prev == null || next == null || prev <= 0) return null;
    final diff = next - prev;
    final same = diff == 0;
    final up = diff > 0;
    final currency = AppStrings.t('currency', loc);
    final baseUnit = AppStrings.unitLabel(_product?.unit, loc);
    final baseUnitSuffix = baseUnit.isEmpty ? '' : ' / $baseUnit';
    final showUnit = latest.isPackageLine || _selectedUnit != null;
    final percent = diff.abs() * 100.0 / prev;
    // Each amount/delta is its OWN LTR isolate: inside an RTL sentence a
    // bare `+15 DA` would otherwise migrate the sign to the other end.
    final delta = same
        ? ''
        : ' ${bidiIsolateLtr('${up ? '+' : '−'}${formatMoney(milliToMoney(diff.abs()))} '
          '$currency')}';
    final pct = same
        ? ''
        : ' ${bidiIsolateLtr('(${up ? '+' : '−'}${percent.toStringAsFixed(1)}%)')}';
    final color = up ? theme.colorScheme.error : theme.hintColor;
    // The original document figure stays visible when the last purchase was
    // packaged, so the converted comparison is never the only number shown.
    final original = latest.isPackageLine && latest.purchaseUnitName != null
        ? ' (${bidiIsolateLtr('${formatMoney(latest.unitCost)} $currency / '
          '${AppStrings.unitLabel(latest.purchaseUnitName, loc)}')})'
        : '';
    return Padding(
      key: const Key('purchase-line-cost-comparison'),
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            same
                ? Icons.drag_handle
                : (up ? Icons.trending_up : Icons.trending_down),
            size: 16,
            color: color,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '${AppStrings.t('previous_purchase', loc)}: '
              '${bidiIsolateLtr('${formatMoney(milliToMoney(prev))} $currency'
              '${showUnit ? baseUnitSuffix : ''}')}'
              '$original'
              ' → '
              '${bidiIsolateLtr('${formatMoney(milliToMoney(next))} $currency'
              '${showUnit ? baseUnitSuffix : ''}')}'
              '$delta$pct'
              '${up ? '\n${AppStrings.t('purchase_cost_increase', loc)}' : ''}',
              style: theme.textTheme.bodySmall?.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final theme = Theme.of(context);

    // Live preview — pure milli arithmetic over the raw field text, so it
    // updates on every keystroke and never mutates anything: the derived
    // per-unit cost, the base-quantity equivalent, and the line total
    // that would be persisted if the line were saved right now.
    final qtyText = _qty.text.trim();
    final costText = _cost.text.trim();
    final multiplier = _selectedUnit?.multiplier;
    final qtyMilli = qtyToMilli(qtyText);
    final unitCostMilli = effectiveUnitCostMilli(
      quantity: qtyText,
      cost: costText,
      totalCostMode: _totalCostMode,
    );
    final baseQtyMilli = baseQtyEquivalentMilli(qtyText, multiplier);
    final baseCostMilli = baseUnitCostMilli(unitCostMilli, multiplier);
    final multiplierMilli = multiplier == null
        ? null
        : moneyToMilli(multiplier);
    final showsBaseUnits = multiplierMilli != null && multiplierMilli != 1000;

    // The body must FIT the window: the pinned header + intelligence card +
    // profit need a real height, and a fixed 520 would overflow a 600/720
    // tall window once the dialog's title and actions are added. The last
    // 32px cover the Material insets the shared breakpoint does not model.
    final bodyHeight = math.min(
      520.0,
      math.max(
        240.0,
        MediaQuery.sizeOf(context).height - AppBreakpoints.dialogChrome - 32,
      ),
    );

    return AlertDialog(
      key: const Key('purchase-line-dialog'),
      title: Text(
        AppStrings.t(_isEdit ? 'edit_line' : 'add_line', loc),
        key: const Key('purchase-line-title'),
      ),
      content: DialogKeyboardScope(
        onPrimaryAction: () => _submit(loc),
        primaryEnabled: !_saving,
        // Its cost / price / quantity fields already submit natively.
        fieldsSubmitNatively: true,
        child: ResponsiveDialogBody(
        maxWidth: 560,
        preferredHeight: bodyHeight,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    _product?.name ?? AppStrings.t('select_product', loc),
                    key: const Key('purchase-line-product'),
                    style: theme.textTheme.titleMedium,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                OutlinedButton.icon(
                  key: const Key('purchase-line-pick-product'),
                  onPressed: _saving ? null : _pickProduct,
                  icon: const Icon(Icons.search, size: 18),
                  label: Text(
                    AppStrings.t(
                      _product == null ? 'select' : 'change_product',
                      loc,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  key: const Key('purchase-line-quick-add-product'),
                  onPressed: _saving ? null : _quickAddProduct,
                  icon: const Icon(Icons.add, size: 18),
                  label: Text(AppStrings.t('add_product', loc)),
                ),
              ],
            ),
            // Only the product header is pinned. A tall intelligence card
            // or a failed lookup must never push the "change product"
            // control out of the window; everything else scrolls inside the
            // height-clamped dialog.
            Expanded(
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Rendered for EVERY selected product: while loading, on
                    // failure (with a retry) and when the product has no history.
                    // The read-only history button lives here and must never
                    // disappear with a failed lookup.
                    if (_product != null) ...[
                      _buildIntelCard(loc, theme),
                      _buildProfit(loc, theme, baseCostMilli),
                    ],
                    if (_loadingChoices)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 12),
                        child: Center(child: LinearProgressIndicator()),
                      ),
                    if (_product != null && !_loadingChoices) ...[
                      if (_variants.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        DropdownButtonFormField<String?>(
                          key: const Key('purchase-line-variant'),
                          isExpanded: true,
                          initialValue: _variantId,
                          decoration: InputDecoration(
                            labelText: AppStrings.t('variant', loc),
                            isDense: true,
                          ),
                          items: [
                            DropdownMenuItem<String?>(
                              value: null,
                              child: Text(AppStrings.t('line_no_variant', loc)),
                            ),
                            ..._variants.map(
                              (v) => DropdownMenuItem<String?>(
                                value: v.id,
                                child: Text(v.name),
                              ),
                            ),
                          ],
                          onChanged: _saving ? null : _onVariantChanged,
                        ),
                      ],
                      if (_units.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        DropdownButtonFormField<String?>(
                          key: const Key('purchase-line-unit'),
                          isExpanded: true,
                          initialValue: _unitId,
                          decoration: InputDecoration(
                            labelText: AppStrings.t('purchase_unit', loc),
                            helperText: AppStrings.t(
                              'purchase_units_hint',
                              loc,
                            ),
                            isDense: true,
                          ),
                          items: [
                            DropdownMenuItem<String?>(
                              value: null,
                              child: Text(AppStrings.t('base_unit', loc)),
                            ),
                            ..._units.map(
                              (u) => DropdownMenuItem<String?>(
                                value: u.id,
                                child: Text('${u.name} ×${u.multiplier}'),
                              ),
                            ),
                          ],
                          onChanged: _saving ? null : _onUnitChanged,
                        ),
                      ],
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              key: const Key('purchase-line-qty'),
                              controller: _qty,
                              enabled: !_saving,
                              autofocus: !_isEdit,
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                    decimal: true,
                                  ),
                              inputFormatters: [
                                FilteringTextInputFormatter.allow(
                                  RegExp(r'[0-9.]'),
                                ),
                                LengthLimitingTextInputFormatter(15),
                              ],
                              decoration: validatedInput(
                                'qty',
                                InputDecoration(
                                  labelText: AppStrings.t('quantity', loc),
                                  isDense: true,
                                ),
                              ),
                              onSubmitted: (_) => _submit(loc),
                              onChanged: (_) {
                                clearFieldError('qty');
                                setState(() => _error = null);
                              },
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: TextField(
                              key: const Key('purchase-line-cost'),
                              controller: _cost,
                              enabled: !_saving,
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                    decimal: true,
                                  ),
                              inputFormatters: [
                                FilteringTextInputFormatter.allow(
                                  RegExp(r'[0-9.]'),
                                ),
                                LengthLimitingTextInputFormatter(15),
                              ],
                              decoration: InputDecoration(
                                labelText: AppStrings.t(
                                  _totalCostMode
                                      ? 'purchase_total_cost'
                                      : 'unit_cost',
                                  loc,
                                ),
                                helperText: _totalCostMode
                                    ? AppStrings.t(
                                        'purchase_total_cost_hint',
                                        loc,
                                      )
                                    : null,
                                isDense: true,
                              ),
                              onSubmitted: (_) => _submit(loc),
                              onChanged: (_) => setState(() => _error = null),
                            ),
                          ),
                        ],
                      ),
                      CheckboxListTile(
                        key: const Key('purchase-line-total-cost-toggle'),
                        value: _totalCostMode,
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        controlAffinity: ListTileControlAffinity.leading,
                        title: Text(AppStrings.t('purchase_total_cost', loc)),
                        onChanged: _saving
                            ? null
                            : (value) => setState(() {
                                _totalCostMode = value ?? false;
                                _error = null;
                              }),
                      ),
                      // Section B (continued) — the BASE catalog selling price.
                      // Advisory + optional: the purchase totals below never use it,
                      // and leaving it untouched keeps the current catalog price.
                      TextField(
                        key: const Key('purchase-line-selling-price'),
                        controller: _sellPrice,
                        enabled: !_saving,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        inputFormatters: [
                          FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
                          LengthLimitingTextInputFormatter(15),
                        ],
                        decoration: validatedInput(
                          'sell_price',
                          InputDecoration(
                            labelText: AppStrings.t('selling_price', loc),
                            helperText: AppStrings.t('selling_price_hint', loc),
                            helperMaxLines: 2,
                            isDense: true,
                          ),
                        ),
                        onSubmitted: (_) => _submit(loc),
                        onChanged: (_) {
                          clearFieldError('sell_price');
                          setState(() => _error = null);
                        },
                      ),
                      ?_buildCostComparison(loc, theme),
                    ],
                    if (unitCostMilli != null &&
                        qtyMilli != null &&
                        qtyMilli > 0 &&
                        baseQtyMilli != null &&
                        baseCostMilli != null) ...[
                      const SizedBox(height: 12),
                      // Bidi: Arabic segment labels stay natural RTL; each money
                      // amount + currency suffix is ONE LTR isolate so grouped
                      // digits (`1 000 DA`, `2 000 DA`) never reverse. Wrapping
                      // the whole sentence in a forced-LTR paragraph would still
                      // reorder the groups (bidi rule W7) — see numeric_text.dart.
                      Text(
                        [
                          if (showsBaseUnits)
                            '${AppStrings.t('purchase_preview_total_qty', loc)}: '
                                '${bidiIsolateLtr(formatMoney(milliToMoney(baseQtyMilli)))} '
                                '${AppStrings.unitLabel(_product?.unit, loc)}',
                          '${AppStrings.t('unit_cost', loc)}: '
                              '${bidiIsolateLtr('${formatMoney(milliToMoney(baseCostMilli))} '
                              '${AppStrings.t('currency', loc)}')}',
                          '${AppStrings.t('line_total', loc)}: '
                              '${bidiIsolateLtr('${formatMoney(milliToMoney((qtyMilli * unitCostMilli + 500) ~/ 1000))} ${AppStrings.t('currency', loc)}')}',
                        ].join(' · '),
                        key: const Key('purchase-line-total'),
                        style: theme.textTheme.titleMedium,
                      ),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        _error!,
                        key: const Key('purchase-line-error'),
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      ),
      actions: [
        TextButton(
          key: const Key('purchase-line-cancel'),
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: Text(AppStrings.t('cancel', loc)),
        ),
        ElevatedButton(
          key: const Key('purchase-line-submit'),
          onPressed: _saving ? null : () => _submit(loc),
          child: Text(AppStrings.t('save', loc)),
        ),
      ],
    );
  }
}

/// One label/value pair inside the product-intelligence card.
class _InfoBit extends StatelessWidget {
  final String label;
  final String value;
  final String testKey;

  /// Optional emphasis (a negative profit is drawn in the error colour).
  final Color? valueColor;

  const _InfoBit({
    required this.label,
    required this.value,
    required this.testKey,
    this.valueColor,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      key: Key(testKey),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: theme.textTheme.labelSmall?.copyWith(color: theme.hintColor),
        ),
        Text(
          value,
          style: theme.textTheme.bodyMedium?.copyWith(
            fontWeight: FontWeight.w600,
            color: valueColor,
          ),
        ),
      ],
    );
  }
}
