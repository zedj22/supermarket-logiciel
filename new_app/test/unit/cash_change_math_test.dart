// Cash Change Calculator — the pure calculation behind the dialog.
//
// The dialog is a read-only utility: it subtracts the completed receipt's
// total from what the customer handed over. These tests pin the arithmetic
// (exact thousandths, never floating point), the three outcomes (change /
// exact / remaining) and the validation of empty, malformed and negative
// input — no widget, no cart, no backend.
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/features/pos/cash_change_dialog.dart';

void main() {
  group('receipt 300', () {
    test('received 500 returns 200 change', () {
      final outcome = computeCashChange(
        receiptTotal: '300.00',
        received: '500',
      );

      expect(outcome.status, CashChangeStatus.change);
      expect(outcome.differenceMilli, 200000);
      expect(cashChangeMoney(outcome.differenceMilli), '200.00');
    });

    test('received 300 is an exact payment — zero change', () {
      final outcome = computeCashChange(
        receiptTotal: '300.00',
        received: '300',
      );

      expect(outcome.status, CashChangeStatus.exact);
      expect(outcome.differenceMilli, 0);
      expect(cashChangeMoney(outcome.differenceMilli), '0.00');
    });

    test('received 200 leaves 100 remaining — never a negative change', () {
      final outcome = computeCashChange(
        receiptTotal: '300.00',
        received: '200',
      );

      expect(outcome.status, CashChangeStatus.remaining);
      expect(outcome.hasChange, isFalse);
      expect(outcome.differenceMilli, 100000);
      expect(cashChangeMoney(outcome.differenceMilli), '100.00');
    });

    test('editing the received amount recomputes from the same total', () {
      const total = '300.00';
      final amounts = <String, int>{
        '350': 50000,
        '500': 200000,
        '300': 0,
        '250': 50000,
      };
      for (final entry in amounts.entries) {
        final outcome = computeCashChange(
          receiptTotal: total,
          received: entry.key,
        );
        expect(outcome.receiptTotalMilli, 300000);
        expect(outcome.differenceMilli, entry.value, reason: entry.key);
      }
    });
  });

  group('rounding and grouping', () {
    test('decimals are exact thousandths (no floating-point drift)', () {
      final outcome = computeCashChange(
        receiptTotal: '0.10',
        received: '0.30',
      );

      expect(outcome.status, CashChangeStatus.change);
      expect(outcome.differenceMilli, 200);
      expect(cashChangeMoney(outcome.differenceMilli), '0.20');
    });

    test('grouped display spaces in the typed amount are accepted', () {
      final outcome = computeCashChange(
        receiptTotal: '1 070.00',
        received: '2 000',
      );

      expect(outcome.status, CashChangeStatus.change);
      expect(cashChangeMoney(outcome.differenceMilli), '930.00');
    });

    test('large amounts keep their thousands grouping', () {
      final outcome = computeCashChange(
        receiptTotal: '12 000.00',
        received: '100000',
      );

      expect(cashChangeMoney(outcome.differenceMilli), '88 000.00');
    });
  });

  group('validation', () {
    test('empty input calculates nothing', () {
      for (final empty in <String>['', '   ']) {
        final outcome = computeCashChange(
          receiptTotal: '300.00',
          received: empty,
        );
        expect(outcome.status, CashChangeStatus.empty, reason: empty);
        expect(outcome.differenceMilli, 0);
        expect(outcome.receiptTotalMilli, 300000);
      }
    });

    test('malformed input is rejected, not rounded', () {
      for (final bad in <String>['abc', '1.2.3', '12..5', '1e3']) {
        final outcome = computeCashChange(
          receiptTotal: '300.00',
          received: bad,
        );
        expect(outcome.status, CashChangeStatus.invalid, reason: bad);
        expect(outcome.differenceMilli, 0);
      }
    });

    test('a negative amount is invalid — it can never look like a return', () {
      for (final negative in <String>['-20', '-300', '- 5']) {
        final outcome = computeCashChange(
          receiptTotal: '300.00',
          received: negative,
        );
        expect(outcome.status, CashChangeStatus.invalid, reason: negative);
        expect(outcome.hasChange, isFalse);
      }
    });

    test('a discount-heavy receipt uses the FINAL total it was given', () {
      // Whatever discounts / VAT the completed sale reported are already
      // inside this figure — the calculator never re-derives it.
      final outcome = computeCashChange(
        receiptTotal: '890.00',
        received: '1000',
      );

      expect(outcome.receiptTotalMilli, 890000);
      expect(cashChangeMoney(outcome.differenceMilli), '110.00');
    });
  });
}
