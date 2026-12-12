// Return-adjusted purchase invoice (client model) — calculation coverage.
//
// Contract:
// - the detail payload is parsed without recomputing anything: returned and
//   remaining values are SERVER facts summed over every confirmed return;
// - older payloads without the new fields fall back to the original values
//   (no return deducted twice, no invented adjustment);
// - every new label exists in ar / fr / en and is really localized.
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/purchases/purchase_models.dart';

Map<String, dynamic> _detail({
  List<Map<String, dynamic>> returns = const [],
  Map<String, dynamic> lineOverrides = const {},
  Map<String, dynamic> headerOverrides = const {},
}) {
  return <String, dynamic>{
    'id': 'p1',
    'invoice_number': 'PUR-1',
    'status': 'received',
    'supplier_id': 's1',
    'supplier_name': 'Supplier',
    'subtotal': '1000.000',
    'discount': '0.000',
    'total': '1000.000',
    'paid': '400.000',
    'remaining': '600.000',
    'purchase_date': '2026-12-11T10:00:00Z',
    'lines': [
      <String, dynamic>{
        'id': 'l1',
        'product_id': 'prod1',
        'product_name': 'Sugar',
        'product_unit': 'piece',
        'quantity': '10.000',
        'unit_cost': '100.000',
        'line_total': '1000.000',
        'original_line_total': '1000.000',
        'returned_quantity': '3.000',
        'remaining_returnable_quantity': '7.000',
        'returned_line_amount': '300.000',
        'net_line_total': '700.000',
        ...lineOverrides,
      },
    ],
    'returned_total': '300.000',
    'net_total': '700.000',
    'original_quantity_total': '10.000',
    'returned_quantity_total': '3.000',
    'remaining_quantity_total': '7.000',
    'applied_payable_reduction': '300.000',
    'unapplied_return_amount': '0.000',
    'net_remaining': '300.000',
    'returns': returns,
    ...headerOverrides,
  };
}

Map<String, dynamic> _returnDoc(String number, String total) => {
      'id': number,
      'return_number': number,
      'purchase_id': 'p1',
      'invoice_number': 'PUR-1',
      'subtotal': total,
      'total': total,
      'payable_reduction': total,
      'unapplied_amount': '0.000',
      'return_date': '2026-12-11T11:00:00Z',
      'lines': const [],
    };

void main() {
  group('PurchaseLineModel return values', () {
    test('parses original, returned and net values untouched', () {
      final model = PurchaseModel.fromJson(_detail());
      final line = model.lines.single;
      expect(line.quantity, '10.000');
      expect(line.unitCost, '100.000');
      expect(line.originalLineTotal, '1000.000');
      expect(line.returnedQuantity, '3.000');
      expect(line.remainingReturnableQuantity, '7.000');
      expect(line.returnedLineAmount, '300.000');
      expect(line.netLineTotal, '700.000');
    });

    test('a line with no return keeps its original total as the net total',
        () {
      final model = PurchaseModel.fromJson(
        _detail(
          lineOverrides: const {
            'returned_quantity': '0.000',
            'remaining_returnable_quantity': '10.000',
            'returned_line_amount': '0.000',
            'net_line_total': '1000.000',
          },
          headerOverrides: const {
            'returned_total': '0.000',
            'net_total': '1000.000',
            'returns': <Map<String, dynamic>>[],
          },
        ),
      );
      expect(model.hasReturns, isFalse);
      expect(model.lines.single.returnedLineAmount, '0.000');
      expect(model.lines.single.netLineTotal, '1000.000');
    });

    test('older payload without the new line fields falls back to line_total',
        () {
      final line = PurchaseLineModel.fromJson({
        'id': 'l1',
        'product_id': 'prod1',
        'product_name': 'Sugar',
        'product_unit': 'piece',
        'quantity': '2',
        'unit_cost': '50',
        'line_total': '100',
      });
      expect(line.originalLineTotal, '100');
      expect(line.netLineTotal, '100');
      expect(line.returnedLineAmount, '0');
      expect(line.returnedQuantity, '0');
    });
  });

  group('PurchaseModel supplier money stays separated', () {
    test('net purchase value, paid and payable are three distinct figures',
        () {
      final model = PurchaseModel.fromJson(_detail());
      expect(model.total, '1000.000');
      expect(model.returnedTotal, '300.000');
      expect(model.netTotal, '700.000');
      expect(model.paid, '400.000');
      expect(model.netRemaining, '300.000');
      expect(model.appliedPayableReduction, '300.000');
      expect(model.unappliedReturnAmount, '0.000');
      expect(model.hasUnappliedReturn, isFalse);
    });

    test('unapplied return value is surfaced, never treated as paid', () {
      final model = PurchaseModel.fromJson(
        _detail(
          headerOverrides: const {
            'applied_payable_reduction': '0.000',
            'unapplied_return_amount': '300.000',
            'net_remaining': '600.000',
          },
        ),
      );
      expect(model.hasUnappliedReturn, isTrue);
      expect(model.unappliedReturnAmount, '300.000');
      expect(model.paid, '400.000');
      expect(model.netRemaining, '600.000');
    });

    test('quantity totals are read from the payload', () {
      final model = PurchaseModel.fromJson(_detail());
      expect(model.originalQuantityTotal, '10.000');
      expect(model.returnedQuantityTotal, '3.000');
      expect(model.remainingQuantityTotal, '7.000');
    });

    test('older payload without net_remaining falls back to remaining', () {
      final json = _detail()
        ..remove('net_remaining')
        ..remove('applied_payable_reduction')
        ..remove('unapplied_return_amount');
      final model = PurchaseModel.fromJson(json);
      expect(model.netRemaining, '600.000');
      expect(model.appliedPayableReduction, '0');
      expect(model.unappliedReturnAmount, '0');
    });
  });

  group('multiple confirmed return documents', () {
    test('every return document is parsed and their totals add up', () {
      final model = PurchaseModel.fromJson(
        _detail(
          returns: [_returnDoc('PRET-1', '200.000'), _returnDoc('PRET-2', '100.000')],
          headerOverrides: const {'returned_total': '300.000'},
        ),
      );
      expect(model.returns.length, 2);
      final sum = model.returns
          .map((r) => moneyToMilli(r.total) ?? 0)
          .reduce((a, b) => a + b);
      expect(sum, moneyToMilli(model.returnedTotal));
    });
  });

  group('localization', () {
    const keys = [
      'purchase_return_summary',
      'purchase_original_total',
      'purchase_net_remaining',
      'purchase_original_line_total',
      'purchase_returned_line_amount',
      'purchase_net_line_total',
      'purchase_original_qty',
      'purchase_returned_qty_total',
      'purchase_remaining_qty_total',
      'purchase_return_documents',
      'purchase_print_statement',
      'purchase_statement_note',
    ];

    test('every new key resolves in ar, fr and en', () {
      for (final key in keys) {
        final values = [
          for (final loc in ['ar', 'fr', 'en']) AppStrings.t(key, loc),
        ];
        for (final value in values) {
          expect(value, isNotEmpty, reason: '$key must be translated');
          expect(value, isNot(key), reason: '$key fell back to the raw key');
        }
        expect(values.toSet().length, 3, reason: '$key must differ per locale');
      }
    });
  });
}
