// Purchase model + expected benefit field parsing and formatting.
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/features/purchases/purchase_models.dart';

Map<String, dynamic> _json({bool legacy = false}) => {
      'id': 'p-1',
      'invoice_number': 'PUR-1',
      'status': 'received',
      'subtotal': '1000.000',
      'discount': '100.000',
      'total': '900.000',
      'paid': '400.000',
      if (!legacy) 'version': 7,
      'lines': [
        {
          'id': 'l-1',
          'product_id': 'prod-1',
          'product_name': 'Sugar',
          'product_unit': 'piece',
          'quantity': '10.000',
          'unit_cost': '100.000',
          'line_total': '1000.000',
          if (!legacy) 'expected_selling_price': '150.000',
          if (!legacy) 'expected_benefit': '600.000',
          if (!legacy) 'remaining_expected_benefit': '420.000',
        },
      ],
      if (!legacy) ...{
        'expected_benefit_total': '600.000',
        'expected_benefit_cost': '900.000',
        'expected_benefit_percent': '66.67',
        'expected_benefit_gross_margin_percent': '40.00',
        'expected_benefit_eligible_lines': 1,
        'expected_benefit_excluded_lines': 0,
        'remaining_expected_benefit_total': '420.000',
        'remaining_expected_benefit_cost': '630.000',
        'remaining_expected_benefit_percent': '66.67',
        'remaining_expected_benefit_gross_margin_percent': '40.00',
        'remaining_expected_benefit_eligible_lines': 1,
        'remaining_expected_benefit_excluded_lines': 0,
      },
    };

void main() {
  test('parses expected benefit fields and version', () {
    final model = PurchaseModel.fromJson(_json());
    expect(model.version, 7);
    expect(model.expectedBenefitKnown, isTrue);
    expect(model.hasExpectedBenefit, isTrue);
    expect(model.expectedBenefitTotal, '600.000');
    expect(model.expectedBenefitPercent, '66.67');
    expect(model.expectedBenefitGrossMarginPercent, '40.00');
    expect(model.expectedBenefitEligibleLines, 1);
    expect(model.expectedBenefitExcludedLines, 0);
    expect(model.remainingExpectedBenefitKnown, isTrue);
    expect(model.hasRemainingExpectedBenefit, isTrue);
    expect(model.remainingExpectedBenefitTotal, '420.000');
    final line = model.lines.single;
    expect(line.expectedSellingPrice, '150.000');
    expect(line.expectedBenefit, '600.000');
    expect(line.remainingExpectedBenefit, '420.000');
  });

  test('legacy payloads without benefit keys hide the block', () {
    final model = PurchaseModel.fromJson(_json(legacy: true));
    expect(model.expectedBenefitKnown, isFalse);
    expect(model.remainingExpectedBenefitKnown, isFalse);
    expect(model.hasExpectedBenefit, isFalse);
    expect(model.version, 1);
    expect(model.lines.single.expectedBenefit, isNull);
  });

  test('unavailable benefit keeps known flag and null total', () {
    final json = _json();
    json['expected_benefit_total'] = null;
    json['expected_benefit_percent'] = null;
    json['expected_benefit_excluded_lines'] = 2;
    final model = PurchaseModel.fromJson(json);
    expect(model.expectedBenefitKnown, isTrue);
    expect(model.hasExpectedBenefit, isFalse);
    expect(model.expectedBenefitExcludedLines, 2);
  });

  test('formatBenefitPercent formats two decimals and never invents 0%', () {
    expect(formatBenefitPercent('66.67'), '66.67%');
    expect(formatBenefitPercent('-20'), '-20.00%');
    expect(formatBenefitPercent(null), '—');
    expect(formatBenefitPercent(''), '—');
    expect(formatBenefitPercent('not-a-number'), '—');
  });
}
