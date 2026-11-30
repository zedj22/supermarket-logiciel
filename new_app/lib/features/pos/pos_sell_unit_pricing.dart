// Choosing WHICH selling unit prices a line automatically (Method 2).
//
// Rule — deterministic and data-driven, never a guess from names, labels or
// display language:
//
//  * only ACTIVE units that carry their own configured price
//    (`selling_price`) are candidates — an unpriced unit says nothing
//    about the price;
//  * a priced BASE selling unit ("1 KG = 80") is an explicit per-BASE-unit
//    price and always wins: it is the configuration the cashier means, and
//    it covers weight/length products (5.8 KG = 5 × 80 + 0.8 × 100);
//  * otherwise the eligible custom unit that SAVES the most per bundle
//    wins (ties go to the larger bundle, so two identical configurations
//    can never flip between scans) — the multi-bundle case;
//  * every candidate must be strictly cheaper than `multiplier ×` regular
//    price: a "bundle" that costs the same or more is not a discount and
//    is ignored;
//  * no candidate → null, and the caller keeps plain regular pricing (or,
//    in manual mode, the existing picker).
import '../../core/quantity_expression.dart';
import '../../core/sell_unit_pricing.dart';
import '../products/models.dart';

/// The automatic tier/bundle plan for [units] priced against [unitPrice],
/// or null when the product has no usable priced selling unit.
AutoSellUnitPricing? resolveAutoSellUnit(
  List<SellingUnitModel> units, {
  required String unitPrice,
}) {
  final base = posScaled(unitPrice);
  if (base == null || base <= 0) return null;

  // A priced BASE unit is the explicit per-base-unit price.
  for (final unit in units) {
    if (unit.isArchived || !unit.isBaseUnit) continue;
    final price = unit.sellingPrice;
    if (price == null) continue;
    final basePlan = AutoSellUnitPricing(
      bundleQuantity: unit.multiplier,
      bundlePrice: price,
      unitPrice: unitPrice,
    );
    if (autoSellUnitIsDiscounted(basePlan)) return basePlan;
  }

  AutoSellUnitPricing? best;
  var bestSaving = 0;
  var bestBundle = 0;

  for (final unit in units) {
    if (unit.isArchived || unit.isBaseUnit) continue;
    final price = unit.sellingPrice;
    if (price == null) continue;
    final plan = AutoSellUnitPricing(
      bundleQuantity: unit.multiplier,
      bundlePrice: price,
      unitPrice: unitPrice,
    );
    if (!autoSellUnitIsDiscounted(plan)) continue;
    final bundleQty = posScaled(unit.multiplier);
    final bundlePrice = posScaled(price);
    if (bundleQty == null || bundlePrice == null) continue;
    // Saving in ×1e6 money units (scaled price × scaled quantity); only
    // its ORDER matters here, so the scale is irrelevant.
    final saving = (bundleQty * base) - (bundlePrice * kPosQtyScale);
    if (saving > bestSaving ||
        (saving == bestSaving && bundleQty > bestBundle)) {
      best = plan;
      bestSaving = saving;
      bestBundle = bundleQty;
    }
  }
  return best;
}
