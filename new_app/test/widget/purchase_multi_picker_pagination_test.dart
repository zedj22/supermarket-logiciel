// Purchase product picker: server pagination + select-all-matching.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/purchases/purchase_multi_picker.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/network/api_client.dart';

class MockDio extends Mock implements Dio {}

Map<String, dynamic> _product(int index) => {
  'id': 'p$index',
  'name': 'Product ${index.toString().padLeft(3, '0')}',
  'barcode': null,
  'sku': null,
  'unit': 'piece',
  'price': '150.000',
  'cost': '100.000',
  'avg_cost': '100.000',
  'quantity': '5.000',
  'low_stock_threshold': '5',
  'allow_negative_stock': false,
  'vat_rate': 0,
  'is_archived': false,
};

final _all = List.generate(120, _product);

MockDio _dio() {
  final dio = MockDio();
  when(() => dio.interceptors).thenReturn(Interceptors());
  when(() => dio.options).thenReturn(BaseOptions());
  when(
    () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
  ).thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String;
    final params =
        (invocation.namedArguments[#queryParameters] as Map?) ?? const {};
    Response<dynamic> ok(Object? data) => Response(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: data,
    );
    if (path.contains('/categories')) {
      return ok({'items': <dynamic>[], 'total': 0, 'pages': 1});
    }
    if (path.contains('/select-all')) {
      final q = (params['search'] as String?)?.toLowerCase() ?? '';
      final items = _all
          .where((p) => (p['name'] as String).toLowerCase().contains(q))
          .toList();
      return ok({'items': items, 'total': items.length, 'pages': 1});
    }
    if (path.contains('/products/search')) {
      final q = (params['q'] as String?)?.toLowerCase() ?? '';
      final matches = _all
          .where((p) => (p['name'] as String).toLowerCase().contains(q))
          .toList();
      final limit = params['limit'] as int? ?? 50;
      return ok({
        'items': matches.take(limit).toList(),
        'total': matches.length,
      });
    }
    final page = params['page'] as int? ?? 1;
    final size = params['page_size'] as int? ?? 50;
    final start = (page - 1) * size;
    final items = _all.skip(start).take(size).toList();
    return ok({
      'items': items,
      'total': _all.length,
      'page': page,
      'pages': (_all.length / size).ceil(),
    });
  });
  when(() => dio.get(any())).thenAnswer(
    (invocation) async => Response(
      requestOptions: RequestOptions(
        path: invocation.positionalArguments.first as String,
      ),
      statusCode: 200,
      data: {'items': <dynamic>[], 'total': 0, 'pages': 1},
    ),
  );
  // Eligible pages + select-all travel in a POST body.
  when(() => dio.post(any(), data: any(named: 'data'))).thenAnswer((
    invocation,
  ) async {
    final path = invocation.positionalArguments.first as String;
    final body = Map<String, dynamic>.from(
      (invocation.namedArguments[#data] as Map?) ?? const {},
    );
    Response<dynamic> ok(Object? data) => Response(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: data,
    );
    final excluded = (body['exclude_ids'] as List?)?.cast<String>() ?? const [];
    final q = (body['search'] as String?)?.toLowerCase() ?? '';
    final eligible = _all
        .where((p) => !excluded.contains(p['id']))
        .where((p) => (p['name'] as String).toLowerCase().contains(q))
        .toList();
    if (path.contains('/select-all')) {
      return ok({'items': eligible, 'total': eligible.length, 'pages': 1});
    }
    final page = body['page'] as int? ?? 1;
    final size = body['page_size'] as int? ?? 50;
    final start = (page - 1) * size;
    return ok({
      'items': eligible.skip(start).take(size).toList(),
      'total': eligible.length,
      'page': page,
      'pages': (eligible.length / size).ceil(),
    });
  });
  return dio;
}

Future<void> _open(
  WidgetTester tester,
  MockDio dio,
  void Function(List<dynamic>?) capture,
) async {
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
              key: const Key('open-picker'),
              onPressed: () async {
                capture(
                  await showPurchaseProductMultiPicker(context),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.byKey(const Key('open-picker')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('loads more than 40, keeps picks across pages and confirms all',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    List<dynamic>? result;
    await _open(tester, _dio(), (value) => result = value);

    // Page 1 has 50 loaded rows out of 120.
    expect(
      tester
          .widget<Text>(
            find.byKey(const Key('purchase-product-multi-picker-scope')),
          )
          .data,
      contains('50 / 120'),
    );
    await tester.tap(find.byKey(const Key('purchase-product-multi-option-p0')));
    await tester.pumpAndSettle();

    // Load page 2 and pick a row that was not loaded initially.
    await tester.scrollUntilVisible(
      find.byKey(const Key('purchase-product-multi-picker-load-more')),
      200,
      scrollable: find.descendant(
        of: find.byKey(
          const Key('purchase-product-multi-picker-list'),
        ),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-load-more')),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('purchase-product-multi-option-p51')),
      200,
      scrollable: find.descendant(
        of: find.byKey(
          const Key('purchase-product-multi-picker-list'),
        ),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-option-p51')),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Text>(
            find.byKey(const Key('purchase-product-multi-picker-count')),
          )
          .data,
      '2',
    );

    // Select every matching product (all 120), not just the loaded rows.
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-select-matching')),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Text>(
            find.byKey(const Key('purchase-product-multi-picker-count')),
          )
          .data,
      '120',
    );

    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-confirm')),
    );
    await tester.pumpAndSettle();
    expect(result, isNotNull);
    expect(result!.length, 120);
    expect(result!.map((e) => e.id).toSet().length, 120);
  });

  testWidgets('search keeps explicit picks and select matching is scoped',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    List<dynamic>? result;
    await _open(tester, _dio(), (value) => result = value);

    await tester.tap(find.byKey(const Key('purchase-product-multi-option-p0')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('purchase-product-multi-picker-search')),
      'Product 05',
    );
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    // Explicit pick survives the filter change.
    expect(
      tester
          .widget<Text>(
            find.byKey(const Key('purchase-product-multi-picker-count')),
          )
          .data,
      '1',
    );
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-select-matching')),
    );
    await tester.pumpAndSettle();
    // 050-059 match, plus the earlier explicit pick.
    expect(
      tester
          .widget<Text>(
            find.byKey(const Key('purchase-product-multi-picker-count')),
          )
          .data,
      '11',
    );
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-confirm')),
    );
    await tester.pumpAndSettle();
    expect(result!.length, 11);
  });
}
