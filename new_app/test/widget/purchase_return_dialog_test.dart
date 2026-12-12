// Partial purchase-return dialog: totals, validation, payload, confirmation.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/purchases/purchase_models.dart';
import 'package:supermarket_pos/features/purchases/purchase_return_dialog.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/network/api_client.dart';

class MockDio extends Mock implements Dio {}

PurchaseModel _purchase() => PurchaseModel.fromJson({
  'id': 'purchase-1',
  'invoice_number': 'PUR-1',
  'status': 'received',
  'supplier_id': 'supplier-1',
  'supplier_name': 'Supplier',
  'subtotal': '1000.000',
  'discount': '0',
  'total': '1000.000',
  'paid': '400.000',
  'net_total': '1000.000',
  'lines': [
    {
      'id': 'line-1',
      'product_id': 'product-1',
      'product_name': 'Rice',
      'product_unit': 'piece',
      'quantity': '10.000',
      'unit_cost': '100.000',
      'line_total': '1000.000',
      'returned_quantity': '0',
      'remaining_returnable_quantity': '10.000',
    },
  ],
});

MockDio _dio({void Function(Map<String, dynamic>)? onPost}) {
  final dio = MockDio();
  when(() => dio.interceptors).thenReturn(Interceptors());
  when(() => dio.options).thenReturn(BaseOptions());
  Response<dynamic> listResponse(String path) => Response(
    requestOptions: RequestOptions(path: path),
    statusCode: 200,
    data: {'items': <dynamic>[], 'total': 0, 'pages': 1},
  );
  when(
    () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
  ).thenAnswer(
    (invocation) async => listResponse(
      invocation.positionalArguments.first as String,
    ),
  );
  when(() => dio.get(any())).thenAnswer(
    (invocation) async => listResponse(
      invocation.positionalArguments.first as String,
    ),
  );
  when(() => dio.post(any(), data: any(named: 'data'))).thenAnswer((
    invocation,
  ) async {
    final data = invocation.namedArguments[#data];
    onPost?.call(Map<String, dynamic>.from(data as Map));
    return Response(
      requestOptions: RequestOptions(
        path: invocation.positionalArguments.first as String,
      ),
      statusCode: 201,
      data: {
        'id': 'return-1',
        'return_number': 'PRET-1',
        'purchase_id': 'purchase-1',
        'invoice_number': 'PUR-1',
        'subtotal': '200.000',
        'total': '200.000',
        'return_date': '2026-12-11T10:00:00Z',
        'lines': <dynamic>[],
      },
    );
  });
  return dio;
}

void main() {
  testWidgets('sends the entered quantity and total after confirmation',
      (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Map<String, dynamic>? payload;
    final dio = _dio(onPost: (data) => payload = data);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
          localeProvider.overrideWith((_) => LocaleNotifier()),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                key: const Key('open-return'),
                onPressed: () => showPurchaseReturnDialog(
                  context,
                  purchase: _purchase(),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open-return')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('purchase-return-qty-0')),
      '2',
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Text>(find.byKey(const Key('purchase-return-total')))
          .data,
      '200',
    );
    await tester.tap(find.byKey(const Key('purchase-return-submit')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('purchase-return-confirm-dialog')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('purchase-return-confirm-submit')));
    await tester.pumpAndSettle();

    expect(payload, isNotNull);
    expect(payload!['lines'], [
      {'purchase_line_id': 'line-1', 'quantity': '2.000'},
    ]);
  });

  testWidgets('rejects a quantity above the remaining returnable amount',
      (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var posted = false;
    final dio = _dio(onPost: (_) => posted = true);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
          localeProvider.overrideWith((_) => LocaleNotifier()),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                key: const Key('open-return'),
                onPressed: () => showPurchaseReturnDialog(
                  context,
                  purchase: _purchase(),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open-return')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('purchase-return-qty-0')),
      '11',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('purchase-return-submit')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('purchase-return-error')), findsOneWidget);
    expect(
      find.byKey(const Key('purchase-return-confirm-dialog')),
      findsNothing,
    );
    expect(posted, isFalse);
  });
}
