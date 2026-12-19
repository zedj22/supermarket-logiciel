// Reports → Sales Receipts tab widget tests.
//
// Harness: Riverpod overrides + mock Dio. Covers list rendering, profit
// visibility for an authorized report viewer, search query wiring,
// opening the receipt detail dialog, loading/empty/error states.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/features/auth/auth_models.dart';
import 'package:supermarket_pos/core/numeric_text.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/reports/receipts_tab.dart';
import 'package:supermarket_pos/network/api_client.dart';

class MockDio extends Mock implements Dio {}

Map<String, dynamic> _row(String id) => <String, dynamic>{
      'sale_id': id,
      'invoice_number': 'INV-$id',
      'sale_date': '2026-12-19T10:15:00Z',
      'status': 'completed',
      'customer_name': 'Customer $id',
      'customer_phone': '0555000111',
      'user_name': 'Admin',
      'payment_method': 'cash',
      'payment_status': 'paid',
      'product_count': 2,
      'total_quantity': '3.000',
      'subtotal': '200.000',
      'discounts': '0.000',
      'total': '200.000',
      'paid': '200.000',
      'change': '0.000',
      'debt': '0.000',
      'has_returns': true,
      'returns_count': 1,
      'returns_total': '50.000',
      'cogs': '120.000',
      'returns_cost': '0.000',
      'net_revenue': '150.000',
      'gross_profit': '30.000',
      'margin_pct': '25.00',
      'profit_available': true,
      'profit_partial': false,
    };

Map<String, dynamic> _detail() => <String, dynamic>{
      'sale_id': 'a',
      'invoice_number': 'INV-a',
      'sale_date': '2026-12-19T10:15:00Z',
      'status': 'completed',
      'payment_method': 'cash',
      'payment_status': 'paid',
      'customer_name': 'Customer a',
      'customer_phone': '0555000111',
      'cashier_name': 'Admin',
      'lines': <Map<String, dynamic>>[
        {
          'id': 'l1',
          'product_id': 'p1',
          'kind': 'product',
          'product_name': 'Widget',
          'product_sku': 'SKU-1',
          'product_barcode': 'BAR-1',
          'product_unit': 'piece',
          'quantity': '2.000',
          'base_quantity': '2.000',
          'unit_price': '100.000',
          'unit_cost': '60.000',
          'line_discount': '0.000',
          'line_total': '200.000',
          'invoice_discount_share': '0.000',
          'returned_quantity': '0.000',
          'returned_amount': '0.000',
          'returned_cost': '0.000',
          'net_line_total': '200.000',
          'line_cost': '120.000',
          'line_gross_profit': '80.000',
          'line_margin_pct': '66.66',
        },
      ],
      'payments': <Map<String, dynamic>>[],
      'returns': <Map<String, dynamic>>[],
      'totals': <String, dynamic>{
        'subtotal': '200.000',
        'discount': '0.000',
        'discounts_total': '0.000',
        'total': '200.000',
        'paid': '200.000',
        'change': '0.000',
        'debt': '0.000',
        'payment_status': 'paid',
        'returns_count': 0,
        'returns_total': '0.000',
        'returns_cost': '0.000',
        'cogs': '120.000',
        'cogs_net': '120.000',
        'net_revenue': '200.000',
        'gross_profit': '80.000',
        'margin_pct': '66.66',
        'profit_available': true,
        'profit_partial': false,
      },
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    registerFallbackValue(<String, dynamic>{});
  });

  Response<dynamic> ok(String path, Object? data) => Response<dynamic>(
        requestOptions: RequestOptions(path: path),
        data: data,
        statusCode: 200,
      );

  Widget harness(MockDio dio, {List<String> scopes = const ['report_financial']}) {
    return ProviderScope(
      key: UniqueKey(),
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
        currentUserProvider.overrideWithValue(
          AuthUser(
            id: 'u1',
            fullName: 'Admin',
            isActive: true,
            roles: const ['admin'],
            permissions: scopes,
          ),
        ),
      ],
      child: const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 1000,
            height: 700,
            child: ReceiptsTab(),
          ),
        ),
      ),
    );
  }

  void stubDio(
    MockDio dio, {
    required Map<String, dynamic> listPage,
    Map<String, dynamic>? detail,
    Object? error,
    List<Map<String, dynamic>>? seenParams,
  }) {
    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(BaseOptions());
    when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
        .thenAnswer((invocation) async {
      final path = invocation.positionalArguments.first as String;
      if (seenParams != null) {
        seenParams.add(Map<String, dynamic>.from(
          invocation.namedArguments[#queryParameters] as Map,
        ));
      }
      if (error != null) throw error;
      if (path.contains('/receipts/')) {
        return ok(path, detail ?? _detail());
      }
      return ok(path, listPage);
    });
  }

  testWidgets('renders receipt rows, profit, and opens detail dialog',
      (tester) async {
    final dio = MockDio();
    stubDio(
      dio,
      listPage: <String, dynamic>{
        'date_from': '2026-12-19',
        'date_to': '2026-12-19',
        'status': 'all',
        'items': [_row('a'), _row('b')],
        'total': 2,
        'page': 1,
        'page_size': 50,
        'pages': 1,
      },
    );
    await tester.pumpWidget(harness(dio));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('receipts-list')), findsOneWidget);
    expect(find.byKey(const Key('receipt-row-a')), findsOneWidget);
    expect(find.byKey(const Key('receipt-row-b')), findsOneWidget);
    expect(find.text(bidiIsolateLtr('INV-a')), findsOneWidget);
    expect(find.byKey(const Key('receipt-row-profit-a')), findsOneWidget);
    expect(find.byKey(const Key('receipts-end')), findsOneWidget);

    await tester.tap(find.byKey(const Key('receipt-row-a')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('receipt-detail-dialog')), findsOneWidget);
    expect(find.byKey(const Key('receipt-detail-line-0')), findsOneWidget);
    expect(find.byKey(const Key('receipt-print')), findsOneWidget);

    // The financial/profit sections sit below the fold in the dialog ListView.
    await tester.drag(
      find.byKey(const Key('receipt-detail-body')),
      const Offset(0, -700),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('receipt-profit-section')), findsOneWidget);
    expect(find.byKey(const Key('receipt-profit-gross')), findsOneWidget);

    await tester.tap(find.byKey(const Key('receipt-detail-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('receipt-detail-dialog')), findsNothing);
  });

  testWidgets('search field sends debounced q with date range',
      (tester) async {
    final dio = MockDio();
    final seen = <Map<String, dynamic>>[];
    stubDio(
      dio,
      listPage: <String, dynamic>{
        'date_from': '2026-12-19',
        'date_to': '2026-12-19',
        'status': 'all',
        'items': <dynamic>[],
        'total': 0,
        'page': 1,
        'page_size': 50,
        'pages': 0,
      },
      seenParams: seen,
    );
    await tester.pumpWidget(harness(dio));
    await tester.pumpAndSettle();
    expect(seen, hasLength(1));

    await tester.enterText(find.byKey(const Key('receipts-search')), 'widget');
    await tester.pump(const Duration(milliseconds: 50));
    expect(seen, hasLength(1), reason: 'debounced');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(seen.last['q'], 'widget');
    expect(seen.last['date_from'], isNotNull);
    expect(find.byKey(const Key('receipts-empty')), findsOneWidget);
  });

  testWidgets('shows empty and error states', (tester) async {
    final dio = MockDio();
    stubDio(
      dio,
      listPage: <String, dynamic>{
        'date_from': '2026-12-19',
        'date_to': '2026-12-19',
        'status': 'all',
        'items': <dynamic>[],
        'total': 0,
        'page': 1,
        'page_size': 50,
        'pages': 0,
      },
    );
    await tester.pumpWidget(harness(dio));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('receipts-empty')), findsOneWidget);

    final errorDio = MockDio();
    stubDio(
      errorDio,
      listPage: const <String, dynamic>{},
      error: DioException(
        requestOptions: RequestOptions(path: '/api/v1/reports/receipts'),
        type: DioExceptionType.badResponse,
        response: Response<dynamic>(
          requestOptions: RequestOptions(path: '/api/v1/reports/receipts'),
          statusCode: 403,
          data: <String, dynamic>{
            'error': <String, dynamic>{
              'code': 'FORBIDDEN',
              'message': 'denied',
            },
          },
        ),
      ),
    );
    await tester.pumpWidget(harness(errorDio));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('receipts-error')), findsOneWidget);
    expect(find.byKey(const Key('receipts-retry')), findsOneWidget);
  });

  testWidgets('profit section stays hidden without report_financial scope',
      (tester) async {
    final dio = MockDio();
    stubDio(
      dio,
      listPage: <String, dynamic>{
        'date_from': '2026-12-19',
        'date_to': '2026-12-19',
        'status': 'all',
        'items': [_row('a')],
        'total': 1,
        'page': 1,
        'page_size': 50,
        'pages': 1,
      },
    );
    await tester.pumpWidget(harness(dio, scopes: const []));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('receipt-row-profit-a')), findsNothing);

    await tester.tap(find.byKey(const Key('receipt-row-a')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('receipt-profit-section')), findsNothing);
  });
}
