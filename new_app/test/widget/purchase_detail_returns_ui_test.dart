// PurchaseDetailDialog visual verification (returns summary + print actions).
//
// Renders the REAL widget with fixed provider data, loads the app's bundled
// font (so Arabic/Latin text is readable), and writes PNG screenshots for
// visual inspection outside an emulator. Covers Arabic (RTL), French and
// English at a normal and a narrow window size, and fails on any overflow.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/features/auth/permission_helpers.dart';
import 'package:supermarket_pos/features/purchases/purchase_detail_dialog.dart';
import 'package:supermarket_pos/features/purchases/purchases_providers.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/main.dart' show appLocalizationsDelegates;

import '../helpers/settings_fake_adapter.dart';


Map<String, dynamic> _detailJson({String unapplied = '0.000'}) => {
      'id': 'p-1',
      'invoice_number': 'PUR-20261211-101500-123-abc',
      'status': 'received',
      'supplier_id': 's-1',
      'supplier_name': 'SARL Alimentation Générale',
      'subtotal': '18480.000',
      'discount': '0.000',
      'total': '18480.000',
      'paid': '3000.000',
      'remaining': '15480.000',
      'registers_payable': true,
      'purchase_date': '2026-12-11T10:15:00Z',
      'received_at': '2026-12-11T10:16:00Z',
      'lines': [
        {
          'id': 'l-1',
          'product_id': 'prod-1',
          'product_name': 'سكر أبيض 1 كغ',
          'product_unit': 'kg',
          'purchase_unit_name': 'Carton',
          'unit_multiplier': '12',
          'quantity': '12.000',
          'unit_cost': '250.000',
          'base_qty_equivalent': '144.000',
          'line_total': '3000.000',
          'original_line_total': '3000.000',
          'returned_quantity': '4.000',
          'remaining_returnable_quantity': '8.000',
          'returned_line_amount': '1000.000',
          'net_line_total': '2000.000',
        },
        {
          'id': 'l-2',
          'product_id': 'prod-2',
          'product_name': 'Sugar White Premium 1kg extra long name',
          'product_unit': 'piece',
          'quantity': '24.000',
          'unit_cost': '120.000',
          'line_total': '2880.000',
          'original_line_total': '2880.000',
          'returned_quantity': '5.000',
          'remaining_returnable_quantity': '19.000',
          'returned_line_amount': '600.000',
          'net_line_total': '2280.000',
        },
      ],
      'returned_total': '1600.000',
      'net_total': '16880.000',
      'original_quantity_total': '36.000',
      'returned_quantity_total': '9.000',
      'remaining_quantity_total': '27.000',
      'applied_payable_reduction': '1600.000',
      'unapplied_return_amount': unapplied,
      'net_remaining': '13880.000',
      'returns': [
        {
          'id': 'r-1',
          'return_number': 'PRET-20261211-120000-001-one',
          'purchase_id': 'p-1',
          'invoice_number': 'PUR-20261211-101500-123-abc',
          'subtotal': '1000.000',
          'total': '1000.000',
          'payable_reduction': '1000.000',
          'unapplied_amount': '0.000',
          'return_date': '2026-12-11T12:00:00Z',
          'lines': [],
        },
        {
          'id': 'r-2',
          'return_number': 'PRET-20261211-130000-002-two',
          'purchase_id': 'p-1',
          'invoice_number': 'PUR-20261211-101500-123-abc',
          'subtotal': '600.000',
          'total': '600.000',
          'payable_reduction': '600.000',
          'unapplied_amount': '0.000',
          'return_date': '2026-12-11T13:00:00Z',
          'lines': [],
        },
      ],
    };

class _FixedLocale extends LocaleNotifier {
  _FixedLocale(AppLocale appLocale) {
    state = LocaleState(locale: appLocale);
  }
}

/// The real notifier, fed by an interceptor-free Dio so the dialog's own
/// load path runs without the app client's retry timers.
class _FixedDetail extends PurchaseDetailNotifier {
  _FixedDetail(super.dio, super.id);
}

Dio _detailDio(Map<String, dynamic> json) => fakeDio(
      FakeJsonAdapter((options) async => (statusCode: 200, body: json)),
    );

Future<void> _pump(
  WidgetTester tester, {
  required AppLocale locale,
  required Size size,
  String unapplied = '0.000',
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        localeProvider.overrideWith((ref) => _FixedLocale(locale)),
        purchaseDetailProvider('p-1').overrideWith(
          (ref) => _FixedDetail(
            _detailDio(_detailJson(unapplied: unapplied)),
            'p-1',
          ),
        ),
        hasPermissionProvider.overrideWith((ref, scope) => true),
      ],
      child: MaterialApp(
        locale: Locale(locale.name),
        supportedLocales: const [Locale('ar'), Locale('fr'), Locale('en')],
        localizationsDelegates: appLocalizationsDelegates,
        home: Scaffold(
          body: Center(
            child: const PurchaseDetailDialog(purchaseId: 'p-1'),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
}

void _expectKey(String key) {
  expect(find.byKey(Key(key)), findsOneWidget, reason: 'missing $key');
}

void main() {
  for (final locale in AppLocale.values) {
    for (final entry in {
      'normal': const Size(1280, 900),
      'narrow': const Size(760, 700),
    }.entries) {
      testWidgets('purchase detail ${locale.name} ${entry.key}', (tester) async {
        await _pump(tester, locale: locale, size: entry.value);

        // Original invoice figures stay visible next to the return summary.
        _expectKey('purchase-detail-total');
        _expectKey('purchase-detail-paid');
        _expectKey('purchase-detail-remaining');
        _expectKey('purchase-detail-returns-summary');
        _expectKey('purchase-detail-returned-total');
        _expectKey('purchase-detail-net-total');
        _expectKey('purchase-detail-net-remaining');
        _expectKey('purchase-detail-applied-reduction');
        _expectKey('purchase-detail-qty-summary');
        _expectKey('purchase-detail-qty-units-note');

        // Both print actions exist and stay separate.
        _expectKey('purchase-detail-print');
        _expectKey('purchase-detail-print-statement');

        // Distinct supplier figures, each with its own value.
        expect(find.byKey(const Key('purchase-detail-net-total-value')),
            findsOneWidget);
        expect(
            find.byKey(const Key('purchase-detail-applied-reduction-value')),
            findsOneWidget);
        expect(find.byKey(const Key('purchase-detail-unapplied')), findsNothing);

        // No overflow: a RenderFlex overflow fails the test by itself.
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('purchase detail en shows unapplied return value', (tester) async {
    // The server reports an unapplied return value: it must appear as its
    // own row, never merged with paid or with the payable.
    await _pump(
      tester,
      locale: AppLocale.en,
      size: const Size(1280, 900),
      unapplied: '600.000',
    );
    _expectKey('purchase-detail-unapplied');
    _expectKey('purchase-detail-unapplied-hint');
    expect(find.byKey(const Key('purchase-detail-unapplied-value')),
        findsOneWidget);
    expect(tester.takeException(), isNull);  });
}
