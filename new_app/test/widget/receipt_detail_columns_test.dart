// POS receipt detail — structured Product | Qty | Unit Price | Total table.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/features/auth/auth_models.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/pos/sale_detail_dialog.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/main.dart';
import 'package:supermarket_pos/network/api_client.dart';

class MockDio extends Mock implements Dio {}

class FakeCredentialStorage extends SecureCredentialStorage {
  @override
  Future<bool> hasToken() async => true;

  @override
  Future<String?> readToken() async => 'tok';

  @override
  Future<void> saveToken(String token) async {}

  @override
  Future<void> saveUserId(String userId) async {}

  @override
  Future<void> saveUserName(String name) async {}

  @override
  Future<void> saveUserRoles(List<String> roles) async {}

  @override
  Future<void> saveUserPermissions(List<String> permissions) async {}

  @override
  Future<List<String>> readUserRoles() async => const ['cashier'];

  @override
  Future<List<String>> readUserPermissions() async => const [];

  @override
  Future<void> clearAll() async {}
}

const _scopes = <String>[
  'pos_sale',
  'pos_void',
  'pos_return',
  'pos_discount',
  'product_view',
  'customer_view',
];

AuthUser _user() => const AuthUser(
      id: '00000000-0000-0000-0000-0000000000b1',
      fullName: 'Cashier',
      isActive: true,
      roles: ['cashier'],
      permissions: _scopes,
    );

Map<String, dynamic> _detail({List<Map<String, dynamic>>? lines}) =>
    <String, dynamic>{
      'id': 'sale-1',
      'invoice_number': 'INV-0042',
      'client_request_id': null,
      'customer_id': null,
      'status': 'completed',
      'subtotal': '1250.00',
      'discount': '50.00',
      'total': '1200.00',
      'paid': '1500.00',
      'change': '300.00',
      'debt': '0',
      'payment_method': 'cash',
      'device_id': 'dev-1',
      'note': null,
      'sale_date': '2026-09-24T10:00:00',
      'lines': lines ??
          <Map<String, dynamic>>[
            {
              'id': 'l1',
              'product_id': 'p1',
              'product_name': 'Aroma1',
              'product_unit': 'piece',
              'unit_price': '250.00',
              'unit_cost': '100.00',
              'quantity': '2',
              'line_discount': '0',
              'line_total': '500.00',
            },
            {
              'id': 'l2',
              'product_id': 'p2',
              'product_name': 'Dek',
              'product_unit': 'piece',
              'unit_price': '750.00',
              'unit_cost': '400.00',
              'quantity': '1',
              'line_discount': '0',
              'line_total': '750.00',
            },
          ],
      'payments': [
        {'id': 'pay-1', 'method': 'cash', 'amount': '1500.00'},
      ],
      'idempotent_replay': false,
    };

MockDio _mockDio(Map<String, dynamic> detail) {
  final dio = MockDio();
  when(() => dio.interceptors).thenReturn(Interceptors());
  when(() => dio.options).thenReturn(BaseOptions());
  when(() => dio.get(any())).thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String;
    return Response<dynamic>(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: path.startsWith('/api/v1/sales/') ? detail : <String, dynamic>{},
    );
  });
  return dio;
}

Future<void> _pumpDetail(
  WidgetTester tester, {
  required Map<String, dynamic> detail,
  AppLocale locale = AppLocale.en,
}) async {
  tester.view.physicalSize = const Size(1100, 900);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: _mockDio(detail))),
        credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
        currentUserProvider.overrideWithValue(_user()),
        localeProvider.overrideWith((ref) => LocaleNotifier()..setLocale(locale)),
      ],
      child: MaterialApp(
        locale: Locale(locale.name),
        supportedLocales: appSupportedLocales,
        localizationsDelegates: appLocalizationsDelegates,
        home: const Scaffold(
          body: SaleDetailDialog(saleId: 'sale-1', invoiceNumber: 'INV-0042'),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  await tester.pumpAndSettle();
}

String _textOf(WidgetTester tester, Key key) =>
    tester.widget<Text>(find.byKey(key)).data ?? '';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Receipt detail table (English)', () {
    testWidgets('shows the four distinct column headers', (tester) async {
      await _pumpDetail(tester, detail: _detail());

      expect(find.byKey(const Key('sale-detail-lines-table')), findsOneWidget);
      expect(_textOf(tester, const Key('sale-detail-col-product')), 'Product');
      expect(_textOf(tester, const Key('sale-detail-col-qty')), 'Quantity');
      expect(_textOf(tester, const Key('sale-detail-col-unit-price')),
          'Unit price');
      expect(_textOf(tester, const Key('sale-detail-col-total')), 'Total');
    });

    testWidgets('each value sits in its own column cell', (tester) async {
      await _pumpDetail(tester, detail: _detail());

      expect(_textOf(tester, const Key('sale-detail-line-name-0')), 'Aroma1');
      expect(_textOf(tester, const Key('sale-detail-line-qty-0')), '2 Piece');
      expect(_textOf(tester, const Key('sale-detail-line-unit-price-0')),
          '250.00 DA');
      expect(
          _textOf(tester, const Key('sale-detail-line-total-0')), '500.00');

      expect(_textOf(tester, const Key('sale-detail-line-name-1')), 'Dek');
      expect(_textOf(tester, const Key('sale-detail-line-qty-1')), '1 Piece');
      expect(_textOf(tester, const Key('sale-detail-line-unit-price-1')),
          '750.00 DA');
      expect(
          _textOf(tester, const Key('sale-detail-line-total-1')), '750.00');
      expect(tester.takeException(), isNull);
    });

    testWidgets('supports long product names and large numeric values',
        (tester) async {
      final longName =
          'Very long product name that must stay readable in the product column without clipping or overlapping 123 ABC';
      await _pumpDetail(
        tester,
        detail: _detail(lines: [
          {
            'id': 'l1',
            'product_id': 'p1',
            'product_name': longName,
            'product_unit': 'piece',
            'unit_price': '123456789.55',
            'unit_cost': '1',
            'quantity': '123456',
            'line_discount': '0',
            'line_total': '15241434435328.30',
          },
        ]),
      );

      expect(find.text(longName), findsOneWidget);
      expect(_textOf(tester, const Key('sale-detail-line-qty-0')), '123456 Piece');
      expect(_textOf(tester, const Key('sale-detail-line-unit-price-0')),
          '123 456 789.55 DA');
      expect(_textOf(tester, const Key('sale-detail-line-total-0')),
          '15 241 434 435 328.30');
      expect(tester.takeException(), isNull);
    });

    testWidgets('financial summary and actions are available', (tester) async {
      await _pumpDetail(tester, detail: _detail());

      expect(_textOf(tester, const Key('sale-detail-subtotal')), '1 250.00');
      expect(_textOf(tester, const Key('sale-detail-discount')), '50.00');
      expect(_textOf(tester, const Key('sale-detail-total')), '1 200.00');
      expect(_textOf(tester, const Key('sale-detail-paid')), '1 500.00');
      expect(_textOf(tester, const Key('sale-detail-change')), '300.00');
      expect(_textOf(tester, const Key('sale-detail-payment')), contains('cash'));
      expect(find.byKey(const Key('sale-print')), findsOneWidget);
      expect(find.byKey(const Key('sale-reprint')), findsOneWidget);
      expect(find.byKey(const Key('sale-copy-invoice')), findsOneWidget);
      expect(find.byKey(const Key('sale-detail-close')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Receipt detail localization', () {
    testWidgets('French headers and values', (tester) async {
      await _pumpDetail(tester, detail: _detail(), locale: AppLocale.fr);

      expect(_textOf(tester, const Key('sale-detail-col-product')), 'Produit');
      expect(_textOf(tester, const Key('sale-detail-col-qty')), 'Quantité');
      expect(_textOf(tester, const Key('sale-detail-col-unit-price')),
          "Prix de l'unité");
      expect(_textOf(tester, const Key('sale-detail-col-total')), 'Total');
      expect(_textOf(tester, const Key('sale-detail-line-qty-0')), '2 Pièce');
      expect(tester.takeException(), isNull);
    });

    testWidgets('Arabic RTL headers, values and LTR numeric direction',
        (tester) async {
      await _pumpDetail(tester, detail: _detail(), locale: AppLocale.ar);

      expect(_textOf(tester, const Key('sale-detail-col-product')), 'المنتج');
      expect(_textOf(tester, const Key('sale-detail-col-qty')), 'الكمية');
      expect(_textOf(tester, const Key('sale-detail-col-unit-price')),
          'سعر الوحدة');
      expect(_textOf(tester, const Key('sale-detail-col-total')), 'المجموع');

      final unitPrice =
          tester.widget<Text>(find.byKey(const Key('sale-detail-line-unit-price-0')));
      final total =
          tester.widget<Text>(find.byKey(const Key('sale-detail-line-total-0')));
      // Amounts stay forced LTR so grouping / decimals / currency never reverse.
      expect(unitPrice.textDirection, TextDirection.ltr);
      expect(total.textDirection, TextDirection.ltr);
      expect(unitPrice.data, '250.00 DA');
      expect(total.data, '500.00');
      // The dialog itself renders in RTL.
      final ctx = tester.element(find.byKey(const Key('sale-detail-lines-table')));
      expect(Directionality.of(ctx), TextDirection.rtl);
      expect(tester.takeException(), isNull);
    });
  });
}
