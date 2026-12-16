/// Purchase document models (Phase 11).
///
/// Money and quantity fields are decimal STRINGS (never doubles).
/// Exact 3-decimal helpers are re-exported from the Phase 9 client
/// models — same semantics.
///
/// Document semantics (decision record GATE 4/5):
/// - line.quantity = document units (packages when purchase_unit_id is
///   set, otherwise base units)
/// - line.unit_cost = cost per document unit
/// - line_total = quantity × unit_cost
/// - subtotal = Σ line_total, total = subtotal − discount, paid settled
///   at receipt. Flutter NEVER computes PMP — totals here are display
///   arithmetic only; all valuation comes from the server.
library;

import '../clients/customer_models.dart' show milliToMoney, moneyToMilli;

export '../clients/customer_models.dart'
    show formatMoney, formatMoneyPlain, moneyToMilli, milliToMoney;

/// Backend `purchase_status` values (Phase 11 lifecycle).
abstract final class PurchaseStatusValue {
  static const String draft = 'draft';
  static const String received = 'received';
  static const String cancelled = 'cancelled';
}

/// One purchase line with historical snapshots (GATE 15).
class PurchaseLineModel {
  final String id;
  final String productId;
  final String? variantId;
  final String productName;
  final String? productSku;
  final String? productBarcode;
  final String productUnit;
  final String? purchaseUnitId;
  final String? purchaseUnitName;

  /// Document-unit multiplier (`null` for loose/base lines).
  final String? unitMultiplier;
  final String quantity;
  final String unitCost;
  final String? baseQtyEquivalent;
  final String lineTotal;

  /// Base catalog selling price recorded with this line (null = the
  /// operator did not touch the catalog price). Display only.
  final String? sellingPrice;

  /// Server-stored per-line stock switch. False = the line is on the
  /// invoice (and in its total) but posted nothing to inventory.
  final bool affectsInventory;

  /// Partial-return tracking (detail endpoint). All values are summed
  /// across every CONFIRMED return document, never just the latest one.
  final String returnedQuantity;
  final String remainingReturnableQuantity;

  /// `returnedQuantity × unitCost` — the value deducted by returns.
  final String returnedLineAmount;

  /// `lineTotal - returnedLineAmount` — the net line value.
  final String netLineTotal;

  /// The stored original line total (never rewritten by returns).
  final String originalLineTotal;

  /// Base-unit selling price used by the server's expected-benefit
  /// calculation (line snapshot or effective catalog price).
  final String? expectedSellingPrice;

  /// Server-computed expected benefit for the ORIGINAL quantity of this
  /// line (after its share of the invoice discount). Null = line excluded
  /// (no usable selling price).
  final String? expectedBenefit;

  /// Server-computed expected benefit for the REMAINING quantity after
  /// confirmed returns (returns statement only).
  final String? remainingExpectedBenefit;

  const PurchaseLineModel({
    required this.id,
    required this.productId,
    this.variantId,
    required this.productName,
    this.productSku,
    this.productBarcode,
    required this.productUnit,
    this.purchaseUnitId,
    this.purchaseUnitName,
    this.unitMultiplier,
    required this.quantity,
    required this.unitCost,
    this.baseQtyEquivalent,
    required this.lineTotal,
    this.sellingPrice,
    this.affectsInventory = true,
    this.returnedQuantity = '0',
    this.remainingReturnableQuantity = '0',
    this.returnedLineAmount = '0',
    this.netLineTotal = '0',
    this.originalLineTotal = '0',
    this.expectedSellingPrice,
    this.expectedBenefit,
    this.remainingExpectedBenefit,
  });

  factory PurchaseLineModel.fromJson(Map<String, dynamic> json) {
    return PurchaseLineModel(
      id: json['id'] as String,
      productId: json['product_id'] as String,
      variantId: json['variant_id'] as String?,
      productName: json['product_name'] as String? ?? '',
      productSku: json['product_sku'] as String?,
      productBarcode: json['product_barcode'] as String?,
      productUnit: json['product_unit'] as String? ?? 'piece',
      purchaseUnitId: json['purchase_unit_id'] as String?,
      purchaseUnitName: json['purchase_unit_name'] as String?,
      unitMultiplier: json['unit_multiplier']?.toString(),
      quantity: '${json['quantity'] ?? 0}',
      unitCost: '${json['unit_cost'] ?? 0}',
      baseQtyEquivalent: json['base_qty_equivalent']?.toString(),
      lineTotal: '${json['line_total'] ?? 0}',
      sellingPrice: json['selling_price']?.toString(),
      // Absent on older servers/payloads: those lines always affected stock.
      affectsInventory: json['affects_inventory'] as bool? ?? true,
      returnedQuantity: '${json['returned_quantity'] ?? 0}',
      remainingReturnableQuantity:
          '${json['remaining_returnable_quantity'] ?? 0}',
      returnedLineAmount: '${json['returned_line_amount'] ?? 0}',
      netLineTotal: '${json['net_line_total'] ?? json['line_total'] ?? 0}',
      originalLineTotal:
          '${json['original_line_total'] ?? json['line_total'] ?? 0}',
      expectedSellingPrice: json['expected_selling_price']?.toString(),
      expectedBenefit: json['expected_benefit']?.toString(),
      remainingExpectedBenefit:
          json['remaining_expected_benefit']?.toString(),
    );
  }
}

/// One line of a partial purchase-return document.
class PurchaseReturnLineModel {
  final String id;
  final String purchaseLineId;
  final String productId;
  final String? variantId;
  final String productName;
  final String? productSku;
  final String productUnit;
  final String? purchaseUnitName;
  final String? unitMultiplier;
  final String quantity;
  final String quantityBase;
  final String unitCost;
  final String lineTotal;
  final bool affectsInventory;

  const PurchaseReturnLineModel({
    required this.id,
    required this.purchaseLineId,
    required this.productId,
    this.variantId,
    required this.productName,
    this.productSku,
    required this.productUnit,
    this.purchaseUnitName,
    this.unitMultiplier,
    required this.quantity,
    required this.quantityBase,
    required this.unitCost,
    required this.lineTotal,
    this.affectsInventory = true,
  });

  factory PurchaseReturnLineModel.fromJson(Map<String, dynamic> json) {
    return PurchaseReturnLineModel(
      id: '${json['id'] ?? ''}',
      purchaseLineId: '${json['purchase_line_id'] ?? ''}',
      productId: '${json['product_id'] ?? ''}',
      variantId: json['variant_id'] as String?,
      productName: '${json['product_name'] ?? ''}',
      productSku: json['product_sku'] as String?,
      productUnit: '${json['product_unit'] ?? 'piece'}',
      purchaseUnitName: json['purchase_unit_name'] as String?,
      unitMultiplier: json['unit_multiplier']?.toString(),
      quantity: '${json['quantity'] ?? 0}',
      quantityBase: '${json['quantity_base'] ?? 0}',
      unitCost: '${json['unit_cost'] ?? 0}',
      lineTotal: '${json['line_total'] ?? 0}',
      affectsInventory: json['affects_inventory'] as bool? ?? true,
    );
  }
}

/// One append-only partial return against a purchase.
class PurchaseReturnModel {
  final String id;
  final String returnNumber;
  final String purchaseId;
  final String invoiceNumber;
  final String? supplierId;
  final String? supplierName;
  final String? reason;
  final String subtotal;
  final String total;
  final String payableReduction;
  final String unappliedAmount;
  final String? note;
  final DateTime? returnDate;
  final List<PurchaseReturnLineModel> lines;

  const PurchaseReturnModel({
    required this.id,
    required this.returnNumber,
    required this.purchaseId,
    required this.invoiceNumber,
    this.supplierId,
    this.supplierName,
    this.reason,
    required this.subtotal,
    required this.total,
    this.payableReduction = '0',
    this.unappliedAmount = '0',
    this.note,
    this.returnDate,
    this.lines = const [],
  });

  factory PurchaseReturnModel.fromJson(Map<String, dynamic> json) {
    return PurchaseReturnModel(
      id: '${json['id'] ?? ''}',
      returnNumber: '${json['return_number'] ?? ''}',
      purchaseId: '${json['purchase_id'] ?? ''}',
      invoiceNumber: '${json['invoice_number'] ?? ''}',
      supplierId: json['supplier_id'] as String?,
      supplierName: json['supplier_name'] as String?,
      reason: json['reason'] as String?,
      subtotal: '${json['subtotal'] ?? 0}',
      total: '${json['total'] ?? 0}',
      payableReduction: '${json['payable_reduction'] ?? 0}',
      unappliedAmount: '${json['unapplied_amount'] ?? 0}',
      note: json['note'] as String?,
      returnDate: DateTime.tryParse('${json['return_date'] ?? ''}'),
      lines: (json['lines'] as List<dynamic>? ?? const [])
          .map(
            (e) => PurchaseReturnLineModel.fromJson(e as Map<String, dynamic>),
          )
          .toList(),
    );
  }
}

/// Purchase header as returned by the API.
class PurchaseModel {
  final String id;
  final String invoiceNumber;

  /// `draft` | `received` | `cancelled`.
  final String status;

  /// Supplier link — null/empty means "no supplier" (optional supplier).
  final String? supplierId;
  final String? supplierName;
  final String? userId;
  final String subtotal;
  final String discount;
  final String total;
  final String paid;

  /// TRUE = the unpaid remainder is (or will be) booked as a supplier
  /// payable at receipt (the historical behaviour).
  final bool registersPayable;
  final String? note;
  final String? deviceId;
  final String? clientRequestId;
  final DateTime? purchaseDate;
  final DateTime? receivedAt;
  final DateTime? cancelledAt;
  final DateTime? createdAt;
  final DateTime? updatedAt;
  final List<PurchaseLineModel> lines;

  /// Partial-return tracking (detail endpoint). Every value aggregates
  /// ALL confirmed return documents.
  final String returnedTotal;
  final String netTotal;

  /// Quantity totals in document units (what the lines store).
  final String originalQuantityTotal;
  final String returnedQuantityTotal;
  final String remainingQuantityTotal;

  /// Money taken off the supplier payable by the confirmed returns.
  final String appliedPayableReduction;

  /// Return value with no payable left to reduce. This model has no
  /// supplier credit or cash refund, so it is shown as its own figure.
  final String unappliedReturnAmount;

  /// `max(total - paid - appliedPayableReduction, 0)` — what is still owed
  /// to the supplier AFTER returns. Never the same as `paid`.
  final String netRemaining;
  final List<PurchaseReturnModel> returns;
  final bool idempotentReplay;

  /// Optimistic-concurrency version (incremented by every server-side
  /// draft update / receipt). Sent back as `expected_version` on edit.
  final int version;

  /// True when the payload carries the server-computed benefit block
  /// (older payloads omit the keys entirely; the UI then hides the block
  /// instead of claiming the benefit is unavailable).
  final bool expectedBenefitKnown;
  final bool remainingExpectedBenefitKnown;
  final String? expectedBenefitTotal;
  final String? expectedBenefitCost;
  final String? expectedBenefitPercent;
  final String? expectedBenefitGrossMarginPercent;
  final int expectedBenefitEligibleLines;
  final int expectedBenefitExcludedLines;
  final String? remainingExpectedBenefitTotal;
  final String? remainingExpectedBenefitCost;
  final String? remainingExpectedBenefitPercent;
  final String? remainingExpectedBenefitGrossMarginPercent;
  final int remainingExpectedBenefitEligibleLines;
  final int remainingExpectedBenefitExcludedLines;

  const PurchaseModel({
    required this.id,
    required this.invoiceNumber,
    required this.status,
    this.supplierId,
    this.supplierName,
    this.userId,
    required this.subtotal,
    required this.discount,
    required this.total,
    required this.paid,
    this.registersPayable = true,
    this.note,
    this.deviceId,
    this.clientRequestId,
    this.purchaseDate,
    this.receivedAt,
    this.cancelledAt,
    this.createdAt,
    this.updatedAt,
    this.lines = const [],
    this.returnedTotal = '0',
    this.netTotal = '0',
    this.originalQuantityTotal = '0',
    this.returnedQuantityTotal = '0',
    this.remainingQuantityTotal = '0',
    this.appliedPayableReduction = '0',
    this.unappliedReturnAmount = '0',
    this.netRemaining = '0',
    this.returns = const [],
    this.idempotentReplay = false,
    this.version = 1,
    this.expectedBenefitKnown = false,
    this.remainingExpectedBenefitKnown = false,
    this.expectedBenefitTotal,
    this.expectedBenefitCost,
    this.expectedBenefitPercent,
    this.expectedBenefitGrossMarginPercent,
    this.expectedBenefitEligibleLines = 0,
    this.expectedBenefitExcludedLines = 0,
    this.remainingExpectedBenefitTotal,
    this.remainingExpectedBenefitCost,
    this.remainingExpectedBenefitPercent,
    this.remainingExpectedBenefitGrossMarginPercent,
    this.remainingExpectedBenefitEligibleLines = 0,
    this.remainingExpectedBenefitExcludedLines = 0,
  });

  factory PurchaseModel.fromJson(Map<String, dynamic> json) {
    // Normalize: legacy payloads used '' for "no supplier" (the field
    // used to be non-nullable) — both null and '' mean "no supplier".
    final rawSupplierId = json['supplier_id'] as String?;
    final supplierId =
        rawSupplierId == null || rawSupplierId.isEmpty ? null : rawSupplierId;
    return PurchaseModel(
      id: json['id'] as String,
      invoiceNumber: json['invoice_number'] as String? ?? '',
      status: json['status'] as String? ?? PurchaseStatusValue.draft,
      supplierId: supplierId,
      supplierName: json['supplier_name'] as String?,
      userId: json['user_id'] as String?,
      subtotal: '${json['subtotal'] ?? 0}',
      discount: '${json['discount'] ?? 0}',
      total: '${json['total'] ?? 0}',
      paid: '${json['paid'] ?? 0}',
      // Absent on older servers/payloads: those documents always booked
      // their payable, which is exactly what TRUE means here.
      registersPayable: json['registers_payable'] as bool? ?? true,
      note: json['note'] as String?,
      deviceId: json['device_id'] as String?,
      clientRequestId: json['client_request_id'] as String?,
      purchaseDate: DateTime.tryParse('${json['purchase_date'] ?? ''}'),
      receivedAt: DateTime.tryParse('${json['received_at'] ?? ''}'),
      cancelledAt: DateTime.tryParse('${json['cancelled_at'] ?? ''}'),
      createdAt: DateTime.tryParse('${json['created_at'] ?? ''}'),
      updatedAt: DateTime.tryParse('${json['updated_at'] ?? ''}'),
      lines: (json['lines'] as List<dynamic>? ?? const [])
          .map((e) => PurchaseLineModel.fromJson(e as Map<String, dynamic>))
          .toList(),
      returnedTotal: '${json['returned_total'] ?? 0}',
      netTotal: '${json['net_total'] ?? json['total'] ?? 0}',
      originalQuantityTotal: '${json['original_quantity_total'] ?? 0}',
      returnedQuantityTotal: '${json['returned_quantity_total'] ?? 0}',
      remainingQuantityTotal: '${json['remaining_quantity_total'] ?? 0}',
      appliedPayableReduction:
          '${json['applied_payable_reduction'] ?? 0}',
      unappliedReturnAmount: '${json['unapplied_return_amount'] ?? 0}',
      // Older payloads carry no net_remaining: fall back to the original
      // unpaid amount, which is exactly what they meant before returns.
      netRemaining: '${json['net_remaining'] ?? json['remaining'] ?? 0}',
      returns: (json['returns'] as List<dynamic>? ?? const [])
          .map((e) => PurchaseReturnModel.fromJson(e as Map<String, dynamic>))
          .toList(),
      idempotentReplay: json['idempotent_replay'] as bool? ?? false,
      version: json['version'] as int? ?? 1,
      expectedBenefitKnown: json.containsKey('expected_benefit_total'),
      remainingExpectedBenefitKnown: json.containsKey(
        'remaining_expected_benefit_total',
      ),
      expectedBenefitTotal: json['expected_benefit_total']?.toString(),
      expectedBenefitCost: json['expected_benefit_cost']?.toString(),
      expectedBenefitPercent: json['expected_benefit_percent']?.toString(),
      expectedBenefitGrossMarginPercent:
          json['expected_benefit_gross_margin_percent']?.toString(),
      expectedBenefitEligibleLines:
          json['expected_benefit_eligible_lines'] as int? ?? 0,
      expectedBenefitExcludedLines:
          json['expected_benefit_excluded_lines'] as int? ?? 0,
      remainingExpectedBenefitTotal:
          json['remaining_expected_benefit_total']?.toString(),
      remainingExpectedBenefitCost:
          json['remaining_expected_benefit_cost']?.toString(),
      remainingExpectedBenefitPercent:
          json['remaining_expected_benefit_percent']?.toString(),
      remainingExpectedBenefitGrossMarginPercent:
          json['remaining_expected_benefit_gross_margin_percent']?.toString(),
      remainingExpectedBenefitEligibleLines:
          json['remaining_expected_benefit_eligible_lines'] as int? ?? 0,
      remainingExpectedBenefitExcludedLines:
          json['remaining_expected_benefit_excluded_lines'] as int? ?? 0,
    );
  }

  bool get hasExpectedBenefit => expectedBenefitTotal != null;
  bool get hasRemainingExpectedBenefit => remainingExpectedBenefitTotal != null;

  bool get hasReturns => returns.isNotEmpty;

  bool get hasUnappliedReturn =>
      (moneyToMilli(unappliedReturnAmount) ?? 0) != 0;

  bool get isDraft => status == PurchaseStatusValue.draft;
  bool get isReceived => status == PurchaseStatusValue.received;
  bool get isCancelled => status == PurchaseStatusValue.cancelled;

  /// Display-only outstanding amount (`total - paid`, clamped at 0).
  /// Document arithmetic — the server is authoritative on receive.
  int get unpaidMilli {
    final t = moneyToMilli(total) ?? 0;
    final p = moneyToMilli(paid) ?? 0;
    return t > p ? t - p : 0;
  }

  String get unpaid => milliToMoney(unpaidMilli);

  /// Display-only overpayment (`paid - total`, clamped at 0).
  ///
  /// Informational only: the excess settles this invoice up to its total
  /// and is never posted as a supplier advance, credit or payment.
  int get overpaymentMilli {
    final t = moneyToMilli(total) ?? 0;
    final p = moneyToMilli(paid) ?? 0;
    return p > t ? p - t : 0;
  }

  String get overpayment => milliToMoney(overpaymentMilli);
}

/// Display-only percentage from a server decimal string (`50.00` → `50.00%`).
/// Missing/non-numeric values show an em dash — never an invented 0%.
String formatBenefitPercent(String? raw) {
  if (raw == null || raw.trim().isEmpty) return '—';
  final value = double.tryParse(raw.trim());
  if (value == null) return '—';
  return '${value.toStringAsFixed(2)}%';
}

/// Local draft line staged inside the purchase editor dialog.
///
/// Quantity/cost stay as raw text until submit; money math uses the
/// exact milli helpers only (display totals, never PMP).
class DraftLine {
  final String productId;
  final String productName;
  final String? variantId;
  final String? variantName;
  final String? purchaseUnitId;
  final String? purchaseUnitName;

  /// Multiplier of the selected purchase unit (`null` = base units).
  final String? multiplier;
  final String quantity;
  final String unitCost;

  /// Base catalog selling price the operator wants for this product once
  /// the invoice is RECEIVED. Null/empty = leave the catalog untouched.
  /// Never part of the purchase totals.
  final String? sellingPrice;

  /// Whether this line's quantity reaches inventory at receipt. False =
  /// financial-only (invoice totals + history, no stock movement, no PMP).
  /// Defaults to true so every existing flow keeps its behaviour.
  final bool affectsInventory;

  const DraftLine({
    required this.productId,
    required this.productName,
    this.variantId,
    this.variantName,
    this.purchaseUnitId,
    this.purchaseUnitName,
    this.multiplier,
    required this.quantity,
    required this.unitCost,
    this.sellingPrice,
    this.affectsInventory = true,
  });

  DraftLine copyWith({
    String? productId,
    String? productName,
    String? variantId,
    String? variantName,
    String? purchaseUnitId,
    String? purchaseUnitName,
    String? multiplier,
    String? quantity,
    String? unitCost,
    String? sellingPrice,
    bool? affectsInventory,
    bool clearSellingPrice = false,
    bool clearVariant = false,
    bool clearPurchaseUnit = false,
  }) {
    return DraftLine(
      productId: productId ?? this.productId,
      productName: productName ?? this.productName,
      variantId: clearVariant ? null : (variantId ?? this.variantId),
      variantName: clearVariant ? null : (variantName ?? this.variantName),
      purchaseUnitId:
          clearPurchaseUnit ? null : (purchaseUnitId ?? this.purchaseUnitId),
      purchaseUnitName:
          clearPurchaseUnit ? null : (purchaseUnitName ?? this.purchaseUnitName),
      multiplier: clearPurchaseUnit ? null : (multiplier ?? this.multiplier),
      quantity: quantity ?? this.quantity,
      unitCost: unitCost ?? this.unitCost,
      sellingPrice:
          clearSellingPrice ? null : (sellingPrice ?? this.sellingPrice),
      affectsInventory: affectsInventory ?? this.affectsInventory,
    );
  }

  /// Display-only line total: (qty×1000 × cost×1000) / 1000 in
  /// thousandths — integer math, rounded half-up, no floats.
  int get lineTotalMilli {
    final q = qtyToMilli(quantity);
    final c = moneyToMilli(unitCost);
    if (q == null || c == null) return 0;
    final raw = q * c; // 10^-6 units
    return (raw + 500) ~/ 1000; // back to 10^-3, half-up
  }

  String get lineTotal => milliToMoney(lineTotalMilli);

  String? get labelForDisplay {
    final parts = <String>[productName];
    if (variantName != null && variantName!.isNotEmpty) {
      parts.add(variantName!);
    }
    if (purchaseUnitName != null && purchaseUnitName!.isNotEmpty) {
      parts.add(purchaseUnitName!);
    }
    return parts.join(' · ');
  }

  Map<String, dynamic> toPayload() {
    final price = sellingPrice?.trim() ?? '';
    return {
      'product_id': productId,
      if (variantId != null) 'variant_id': variantId,
      if (purchaseUnitId != null) 'purchase_unit_id': purchaseUnitId,
      'quantity': quantity.trim(),
      'unit_cost': unitCost.trim(),
      // Only sent when the operator actually entered a price: the server
      // rewrites the BASE catalog price on receipt and leaves it alone
      // otherwise. It never participates in the purchase valuation.
      if (price.isNotEmpty) 'selling_price': price,
      // Sent only when the line is EXCLUDED from stock, so every existing
      // payload stays byte-identical and the server's default (true)
      // applies. The backend enforces the value at posting time.
      if (!affectsInventory) 'affects_inventory': false,
    };
  }
}

/// Effective cost per DOCUMENT unit in thousandths.
///
/// Total-cost mode off: the entered cost IS the per-document-unit cost
/// (existing behavior, returned unchanged). On: the entered cost is the
/// TOTAL for the entered [quantity], so the per-unit cost is derived —
/// total ÷ qty, integer half-up to thousandths. Returns null when the
/// cost is unparsable, or when the derivation would divide by a
/// missing/non-positive quantity (division by zero never happens).
int? effectiveUnitCostMilli({
  required String quantity,
  required String cost,
  required bool totalCostMode,
}) {
  final c = moneyToMilli(cost);
  if (c == null) return null;
  if (!totalCostMode) return c;
  final q = qtyToMilli(quantity);
  if (q == null || q <= 0) return null;
  return (c * 1000 + q ~/ 2) ~/ q;
}

/// Document quantity expressed in BASE units: qty × multiplier,
/// integer half-up to thousandths. A null/empty multiplier means the
/// line already is in base units, so the quantity passes through
/// unchanged. Null when the quantity (or a provided multiplier) is
/// unparsable or non-positive.
int? baseQtyEquivalentMilli(String quantity, String? multiplier) {
  final q = qtyToMilli(quantity);
  if (q == null) return null;
  if (multiplier == null || multiplier.trim().isEmpty) return q;
  final m = moneyToMilli(multiplier);
  if (m == null || m <= 0) return null;
  return (q * m + 500) ~/ 1000;
}

/// BASE-unit cost from a per-DOCUMENT-unit cost: cost ÷ multiplier,
/// integer half-up to thousandths — the same convention the server
/// uses in `base_unit_cost_from_package`. A null/empty multiplier means
/// the line already is in base units, so the cost passes through.
int? baseUnitCostMilli(int? unitCostMilli, String? multiplier) {
  if (unitCostMilli == null) return null;
  if (multiplier == null || multiplier.trim().isEmpty) return unitCostMilli;
  final m = moneyToMilli(multiplier);
  if (m == null || m <= 0) return null;
  return (unitCostMilli * 1000 + m ~/ 2) ~/ m;
}

final RegExp _qtyPattern = RegExp(r'^(\d+)(?:\.(\d{1,3}))?$');

/// Quantity in thousandths (same shape as moneyToMilli, separate regex
/// so callers stay explicit about units). Null for empty, negative, or
/// more-than-3-decimal input — the backend is authoritative.
int? qtyToMilli(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return null;
  final match = _qtyPattern.firstMatch(value);
  if (match == null) return null;
  final whole = int.tryParse(match.group(1)!);
  if (whole == null) return null;
  final fraction = (match.group(2) ?? '').padRight(3, '0');
  final frac = int.tryParse(fraction);
  if (frac == null) return null;
  return whole * 1000 + frac;
}

/// True when [raw] is a whole number (no fractional part) — required
/// for purchase-unit (package) lines.
bool isWholeQty(String raw) {
  final milli = qtyToMilli(raw.trim());
  return milli != null && milli % 1000 == 0;
}

/// One RECEIVED purchase line of a product (read-only history row).
///
/// Values are the historical snapshots the server stored on the document:
/// the supplier name and invoice number stay as they were at purchase
/// time, even if the supplier has since been archived.
class PurchaseHistoryEntry {
  final String lineId;
  final String purchaseId;
  final String invoiceNumber;
  final String status;
  final String productUnit;
  final String? supplierId;
  final String? supplierName;
  final bool supplierArchived;
  final String? variantId;
  final String? purchaseUnitName;
  final String? unitMultiplier;
  final String? baseQtyEquivalent;

  /// Decimal strings — never doubles.
  final String quantity;
  final String unitCost;
  final String lineTotal;

  /// [unitCost] expressed in the product's BASE unit (document cost ÷
  /// multiplier, computed by the server). This is the only figure
  /// comparable with a purchase entered in a different package: a Box ×24
  /// at 2 400 has a base cost of 100. Falls back to [unitCost] for lines
  /// that already are in base units, or predate base-quantity tracking.
  final String? baseUnitCost;

  /// Base catalog selling price recorded with the line, if any.
  final String? sellingPrice;

  /// Whether that line actually reached inventory at receipt. False =
  /// recorded financially only; the history shows it so an operator can
  /// tell two identical invoices with different stock effects apart.
  final bool affectsInventory;
  final DateTime? purchaseDate;
  final DateTime? receivedAt;

  const PurchaseHistoryEntry({
    required this.lineId,
    required this.purchaseId,
    required this.invoiceNumber,
    required this.status,
    required this.productUnit,
    this.supplierId,
    this.supplierName,
    this.supplierArchived = false,
    this.variantId,
    this.purchaseUnitName,
    this.unitMultiplier,
    this.baseQtyEquivalent,
    required this.quantity,
    required this.unitCost,
    required this.lineTotal,
    this.baseUnitCost,
    this.sellingPrice,
    this.affectsInventory = true,
    this.purchaseDate,
    this.receivedAt,
  });

  factory PurchaseHistoryEntry.fromJson(Map<String, dynamic> json) {
    return PurchaseHistoryEntry(
      lineId: '${json['line_id'] ?? ''}',
      purchaseId: '${json['purchase_id'] ?? ''}',
      invoiceNumber: '${json['invoice_number'] ?? ''}',
      status: '${json['status'] ?? ''}',
      productUnit: '${json['product_unit'] ?? ''}',
      supplierId: json['supplier_id'] as String?,
      supplierName: json['supplier_name'] as String?,
      supplierArchived: json['supplier_archived'] as bool? ?? false,
      variantId: json['variant_id'] as String?,
      purchaseUnitName: json['purchase_unit_name'] as String?,
      unitMultiplier: json['unit_multiplier']?.toString(),
      baseQtyEquivalent: json['base_qty_equivalent']?.toString(),
      quantity: '${json['quantity'] ?? 0}',
      unitCost: '${json['unit_cost'] ?? 0}',
      lineTotal: '${json['line_total'] ?? 0}',
      baseUnitCost: json['base_unit_cost']?.toString(),
      sellingPrice: json['selling_price']?.toString(),
      // Rows that predate the column affected stock: absent means true.
      affectsInventory: json['affects_inventory'] as bool? ?? true,
      purchaseDate: DateTime.tryParse('${json['purchase_date'] ?? ''}'),
      receivedAt: DateTime.tryParse('${json['received_at'] ?? ''}'),
    );
  }

  /// Document quantity with its purchase unit, e.g. `3 × Box`.
  String get quantityLabel {
    final unit = purchaseUnitName;
    if (unit == null || unit.isEmpty) return quantity;
    return '$quantity × $unit';
  }

  /// True when this line was bought in a package (Box/…), so its
  /// ``unitCost`` is per package and cannot be compared directly with a
  /// base-unit cost.
  bool get isPackageLine {
    final raw = unitMultiplier;
    if (raw == null) return false;
    final milli = moneyToMilli(raw);
    return milli != null && milli != 1000;
  }

  /// Cost per BASE unit, preferring the server value.
  String? get baseUnitEquivalent => baseUnitCost ?? unitCost;
}

/// Purchase intelligence for ONE product as served by
/// `GET /api/v1/purchases/history`.
class PurchaseProductIntel {
  final String productId;
  final String productUnit;

  /// Base catalog price right now; null when the catalog has none (a 0
  /// price means "not configured" and is normalised to null here).
  final String? currentSellingPrice;

  /// Newest received purchase line — the cost suggestion.
  final PurchaseHistoryEntry? latest;
  final List<PurchaseHistoryEntry> items;
  final int total;
  final int page;
  final int pageSize;
  final int pages;

  const PurchaseProductIntel({
    required this.productId,
    required this.productUnit,
    this.currentSellingPrice,
    this.latest,
    this.items = const [],
    this.total = 0,
    this.page = 1,
    this.pageSize = 20,
    this.pages = 1,
  });

  factory PurchaseProductIntel.fromJson(Map<String, dynamic> json) {
    final rawPrice = json['current_selling_price']?.toString();
    final price = (rawPrice == null || moneyToMilli(rawPrice) == 0)
        ? null
        : rawPrice;
    final latest = json['latest'];
    return PurchaseProductIntel(
      productId: '${json['product_id'] ?? ''}',
      productUnit: '${json['product_unit'] ?? ''}',
      currentSellingPrice: price,
      latest: latest is Map<String, dynamic>
          ? PurchaseHistoryEntry.fromJson(latest)
          : null,
      items: (json['items'] as List<dynamic>? ?? const [])
          .map((e) => PurchaseHistoryEntry.fromJson(e as Map<String, dynamic>))
          .toList(),
      total: json['total'] as int? ?? 0,
      page: json['page'] as int? ?? 1,
      pageSize: json['page_size'] as int? ?? 20,
      pages: json['pages'] as int? ?? 1,
    );
  }
}
