// Purchase detail — expected resale benefit visibility.
//
// Contract covered:
// - total expected benefit + expected benefit % render from the server
//   fields, with an explicit "not realized profit" title/note;
// - unavailable benefit (no selling price) shows the unavailable message,
//   never a fake 0;
// - legacy payloads without the benefit keys hide the block entirely;
// - returns add a SEPARATE remaining-stock benefit block (returned units
//   excluded), never replacing the original figure;
// - ar / fr / en layouts render without overflow.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/permission_helpers.dart';
import 'package:supermarket_pos/features/purchases/purchase_detail_dialog.dart';
import 'package:supermarket_pos/features/purchases/purchase_models.dart';
import 'package:supermarket_pos/features/purchases/purchases_providers.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/main.dart' show appLocalizationsDelegates;

import '../helpers/settings_fake_adapter.dart';

Map<String, dynamic> _detailJson({
  bool withBenefit = true,
  bool withReturns = false,
  bool unavailable = false,
}) =>
    {
      'id': 'p-1',
      'invoice_number': 'PUR-20261211-101500-123-abc',
      'status': 'received',
      'supplier_id': 's-1',
      'supplier_name': 'SARL Alimentation',
      'subtotal': '1000.000',
      'discount': '100.000',
      'total': '900.000',
      'paid': '400.000',
      'registers_payable': true,
      'purchase_date': '2026-12-11T10:15:00Z',
      'version': 3,
      'lines': [
        {
          'id': 'l-1',
          'product_id': 'prod-1',
          'product_name': 'Sugar 1kg',
          'product_unit': 'piece',
          'quantity': '10.000',
          'unit_cost': '100.000',
          'line_total': '1000.000',
          'original_line_total': '1000.000',
          'returned_quantity': withReturns ? '3.000' : '0.000',
          'remaining_returnable_quantity': withReturns ? '7.000' : '10.000',
          'returned_line_amount': withReturns ? '300.000' : '0.000',
          'net_line_total': withReturns ? '700.000' : '1000.000',
        },
      ],
      if (withBenefit) ...{
        'expected_benefit_total': unavailable ? null : '600.000',
        'expected_benefit_cost': unavailable ? null : '900.000',
        'expected_benefit_percent': unavailable ? null : '66.67',
        'expected_benefit_gross_margin_percent': unavailable ? null : '40.00',
        'expected_benefit_eligible_lines': unavailable ? 0 : 1,
        'expected_benefit_excluded_lines': unavailable ? 1 : 0,
        'remaining_expected_benefit_total': unavailable ? null : '420.000',
        'remaining_expected_benefit_cost': unavailable ? null : '630.000',
        'remaining_expected_benefit_percent': unavailable ? null : '66.67',
        'remaining_expected_benefit_gross_margin_percent':
            unavailable ? null : '40.00',
        'remaining_expected_benefit_eligible_lines': unavailable ? 0 : 1,
        'remaining_expected_benefit_excluded_lines': unavailable ? 1 : 0,
      },
      if (withReturns) ...{
        'returned_total': '300.000',
        'net_total': '700.000',
        'original_quantity_total': '10.000',
        'returned_quantity_total': '3.000',
        'remaining_quantity_total': '7.000',
        'applied_payable_reduction': '300.000',
        'unapplied_return_amount': '0.000',
        'net_remaining': '400.000',
        'returns': [
          {
            'id': 'r-1',
            'return_number': 'PRET-1',
            'purchase_id': 'p-1',
            'invoice_number': 'PUR-20261211-101500-123-abc',
            'subtotal': '300.000',
            'total': '300.000',
            'payable_reduction': '300.000',
            'unapplied_amount': '0.000',
            'return_date': '2026-12-11T12:00:00Z',
            'lines': [],
          },
        ],
      },
    };

class _FixedLocale extends LocaleNotifier {
  _FixedLocale(AppLocale appLocale) {
    state = LocaleState(locale: appLocale);
  }
}

class _FixedDetail extends PurchaseDetailNotifier {
  _FixedDetail(super.dio, super.id);
}

Future<void> _pump(
  WidgetTester tester, {
  required Map<String, dynamic> json,
  AppLocale locale = AppLocale.en,
  Size size = const Size(1280, 900),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final dio = fakeDio(
    FakeJsonAdapter((options) async => (statusCode: 200, body: json)),
  );
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        localeProvider.overrideWith((ref) => _FixedLocale(locale)),
        purchaseDetailProvider('p-1').overrideWith(
          (ref) => _FixedDetail(dio, 'p-1'),
        ),
        hasPermissionProvider.overrideWith((ref, scope) => true),
      ],
      child: MaterialApp(
        locale: Locale(locale.name),
        supportedLocales: const [Locale('ar'), Locale('fr'), Locale('en')],
        localizationsDelegates: appLocalizationsDelegates,
        home: const Scaffold(
          body: Center(child: PurchaseDetailDialog(purchaseId: 'p-1')),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
}

String _valueText(WidgetTester tester, String key) {
  final finder = find.byKey(Key('$key-value'));
  expect(finder, findsOneWidget, reason: 'missing $key-value');
  return tester.widget<Text>(finder).data ?? '';
}

void main() {
  for (final locale in AppLocale.values) {
    testWidgets('expected benefit visible in ${locale.name}', (tester) async {
      await _pump(
        tester,
        json: _detailJson(),
        locale: locale,
        size: const Size(1280, 900),
      );
      expect(
        find.byKey(const Key('purchase-detail-expected-benefit-summary')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('purchase-detail-expected-benefit-title')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('purchase-detail-expected-benefit-note')),
        findsOneWidget,
      );
      expect(
        _valueText(tester, 'purchase-detail-expected-benefit-total')
            .replaceAll(' ', ''),
        formatMoney('600.000').replaceAll(' ', ''),
      );
      expect(
        _valueText(tester, 'purchase-detail-expected-benefit-percent'),
        contains('66.67%'),
      );
      final note = tester.widget<Text>(
        find.byKey(const Key('purchase-detail-expected-benefit-note')),
      );
      expect(
        note.data,
        AppStrings.t('expected_benefit_note', locale.name),
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('unavailable benefit shows unavailable message, no zero', (
    tester,
  ) async {
    await _pump(tester, json: _detailJson(unavailable: true));
    expect(
      find.byKey(const Key('purchase-detail-expected-benefit-unavailable')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('purchase-detail-expected-benefit-total')),
      findsNothing,
    );
    final text = tester
        .widget<Text>(
          find.byKey(const Key('purchase-detail-expected-benefit-unavailable')),
        )
        .data!;
    expect(text, contains(AppStrings.t('expected_benefit_unavailable', 'en')));
  });

  testWidgets('legacy payload without benefit keys hides the block', (
    tester,
  ) async {
    await _pump(tester, json: _detailJson(withBenefit: false));
    expect(
      find.byKey(const Key('purchase-detail-expected-benefit-summary')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('purchase-detail-expected-benefit-note')),
      findsNothing,
    );
  });

  testWidgets('returns show remaining-stock benefit separately', (
    tester,
  ) async {
    await _pump(tester, json: _detailJson(withReturns: true));
    expect(
      find.byKey(const Key('purchase-detail-expected-benefit-summary')),
      findsOneWidget,
    );
    expect(
      find.byKey(
        const Key('purchase-detail-remaining-expected-benefit-summary'),
      ),
      findsOneWidget,
    );
    expect(
      _valueText(tester, 'purchase-detail-expected-benefit-total')
          .replaceAll(' ', ''),
      formatMoney('600.000').replaceAll(' ', ''),
    );
    expect(
      _valueText(tester, 'purchase-detail-remaining-expected-benefit-total')
          .replaceAll(' ', ''),
      formatMoney('420.000').replaceAll(' ', ''),
    );
    expect(
      _valueText(tester, 'purchase-detail-remaining-expected-benefit-percent'),
      contains('66.67%'),
    );
    final note = tester.widget<Text>(
      find.byKey(
        const Key('purchase-detail-remaining-expected-benefit-note'),
      ),
    );
    expect(
      note.data,
      AppStrings.t('remaining_expected_benefit_note', 'en'),
    );
  });

  testWidgets('Arabic narrow layout with benefit and returns has no overflow', (
    tester,
  ) async {
    await _pump(
      tester,
      json: _detailJson(withReturns: true),
      locale: AppLocale.ar,
      size: const Size(760, 700),
    );
    expect(
      find.byKey(
        const Key('purchase-detail-remaining-expected-benefit-summary'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
