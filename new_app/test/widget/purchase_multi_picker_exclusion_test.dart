// Purchase product picker: already-staged products are excluded SERVER-side.
//
// The fake API below implements the real exclusion contract: `exclude_ids`
// arrives in the POST body, is applied BEFORE the page window is cut, so the
// `total`, the pages and "select all matching" describe the eligible
// products only. The tests stage 100 of 250 products (and 600 of 1 000) and
// prove the remaining ones are reachable without deleting a staged line.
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

const String _bakery = 'cat-bakery';
const String _dairy = 'cat-dairy';

const List<Map<String, dynamic>> _categories = [
  {
    'id': _bakery,
    'name': 'Bakery',
    'parent_id': null,
    'sort_order': 0,
    'product_count': 0,
    'is_archived': false,
  },
  {
    'id': _dairy,
    'name': 'Dairy',
    'parent_id': null,
    'sort_order': 1,
    'product_count': 0,
    'is_archived': false,
  },
];

String _name(int index) => 'Picker ${index.toString().padLeft(3, '0')}';

Map<String, dynamic> _product(int index) => {
  'id': 'p$index',
  'name': _name(index),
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
  'category_id': index.isEven ? _bakery : _dairy,
  'category_name': index.isEven ? 'Bakery' : 'Dairy',
};

List<Map<String, dynamic>> _catalogue(int size) =>
    List.generate(size, _product);

/// The fake server's `exclude_ids` contract (body field, no length limit).
Set<String> _excluded(Map body) {
  final raw = body['exclude_ids'];
  if (raw is List) return raw.map((e) => e.toString()).toSet();
  return const {};
}

List<Map<String, dynamic>> _eligible(
  Map body,
  List<Map<String, dynamic>> all, {
  required String queryKey,
  bool withCategory = true,
}) {
  final q = (body[queryKey] as String?)?.toLowerCase().trim() ?? '';
  final category = withCategory ? body['category_id'] as String? : null;
  final excluded = _excluded(body);
  return all
      .where((p) => !excluded.contains(p['id']))
      .where((p) => (p['name'] as String).toLowerCase().contains(q))
      .where((p) => category == null || p['category_id'] == category)
      .toList();
}

MockDio _dio({int size = 250, List<Map<String, dynamic>>? bodies}) {
  final all = _catalogue(size);
  final dio = MockDio();
  when(() => dio.interceptors).thenReturn(Interceptors());
  when(() => dio.options).thenReturn(BaseOptions());
  when(
    () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
  ).thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String;
    Response<dynamic> ok(Object? data) => Response(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: data,
    );
    if (path.contains('/categories')) {
      return ok({
        'items': _categories,
        'total': _categories.length,
        'page': 1,
        'page_size': 100,
        'pages': 1,
      });
    }
    return ok({'items': <dynamic>[], 'total': 0, 'pages': 1});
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
  when(() => dio.post(any(), data: any(named: 'data'))).thenAnswer((
    invocation,
  ) async {
    final path = invocation.positionalArguments.first as String;
    final body = Map<String, dynamic>.from(
      (invocation.namedArguments[#data] as Map?) ?? const {},
    );
    bodies?.add({'path': path, ...body});
    Response<dynamic> ok(Object? data) => Response(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: data,
    );
    final eligible = _eligible(body, all, queryKey: 'search');
    if (path.contains('/select-all')) {
      return ok({'items': eligible, 'total': eligible.length, 'pages': 1});
    }
    final page = body['page'] as int? ?? 1;
    final pageSize = body['page_size'] as int? ?? 50;
    final start = (page - 1) * pageSize;
    return ok({
      'items': eligible.skip(start).take(pageSize).toList(),
      'total': eligible.length,
      'page': page,
      'size': pageSize,
      'pages': (eligible.length / pageSize).ceil(),
    });
  });
  return dio;
}

Finder get _listScrollable => find.descendant(
  of: find.byKey(const Key('purchase-product-multi-picker-list')),
  matching: find.byType(Scrollable),
);

Future<void> _open(
  WidgetTester tester,
  MockDio dio, {
  Set<String> excludeIds = const {},
  void Function(List<dynamic>?)? capture,
}) async {
  tester.view.physicalSize = const Size(1280, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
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
                final picked = await showPurchaseProductMultiPicker(
                  context,
                  excludeIds: excludeIds,
                );
                capture?.call(picked);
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

Future<void> _loadMore(WidgetTester tester) async {
  await tester.scrollUntilVisible(
    find.byKey(const Key('purchase-product-multi-picker-load-more')),
    200,
    scrollable: _listScrollable,
  );
  await tester.tap(
    find.byKey(const Key('purchase-product-multi-picker-load-more')),
  );
  await tester.pumpAndSettle();
}

/// Bring a row into view from either direction.
///
/// "Load more" leaves the list scrolled to its end, so a row of the newly
/// appended page can sit ABOVE the viewport; [scrollUntilVisible] only walks
/// forward, so the list is rewound first.
Future<void> _reveal(WidgetTester tester, String id) async {
  for (var attempt = 0; attempt < 12; attempt++) {
    await tester.drag(_listScrollable, const Offset(0, 600));
    await tester.pump();
  }
  await tester.pumpAndSettle();
  await tester.scrollUntilVisible(
    find.byKey(Key('purchase-product-multi-option-$id')),
    200,
    scrollable: _listScrollable,
  );
  await tester.pumpAndSettle();
}

Future<void> _tapOption(WidgetTester tester, String id) async {
  await tester.tap(find.byKey(Key('purchase-product-multi-option-$id')));
  await tester.pumpAndSettle();
}

String _scope(WidgetTester tester) => tester
    .widget<Text>(find.byKey(const Key('purchase-product-multi-picker-scope')))
    .data!;

String _count(WidgetTester tester) => tester
    .widget<Text>(find.byKey(const Key('purchase-product-multi-picker-count')))
    .data!;

Future<void> _confirm(WidgetTester tester) async {
  await tester.tap(
    find.byKey(const Key('purchase-product-multi-picker-confirm')),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('250 products: first page is 50 and load more adds the next 50', (
    tester,
  ) async {
    await _open(tester, _dio());

    expect(_scope(tester), contains('50 / 250'));
    expect(
      find.byKey(const Key('purchase-product-multi-option-p0')),
      findsOneWidget,
    );

    await _loadMore(tester);
    expect(_scope(tester), contains('100 / 250'));
    await _reveal(tester, 'p99');
  });

  testWidgets('staged products are hidden and the remaining 150 are reachable', (
    tester,
  ) async {
    final staged = {for (var index = 0; index < 100; index++) 'p$index'};
    List<dynamic>? picked;
    await _open(
      tester,
      _dio(),
      excludeIds: staged,
      capture: (value) => picked = value,
    );

    // The server never sends a staged row: page 1 starts at the 101st.
    expect(_scope(tester), contains('50 / 150'));
    expect(
      find.byKey(const Key('purchase-product-multi-option-p100')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('purchase-product-multi-option-p0')),
      findsNothing,
    );

    await _loadMore(tester);
    expect(_scope(tester), contains('100 / 150'));
    await _loadMore(tester);
    expect(_scope(tester), contains('150 / 150'));
    // Load more disappears once every eligible product is loaded.
    expect(
      find.byKey(const Key('purchase-product-multi-picker-load-more')),
      findsNothing,
    );

    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-select-matching')),
    );
    await tester.pumpAndSettle();
    expect(_count(tester), '150');

    await _confirm(tester);
    expect(picked, isNotNull);
    expect(picked!.length, 150);
    expect(picked!.map((e) => e.id).toSet().length, 150);
    expect(staged.intersection(picked!.map((e) => e.id).toSet()), isEmpty);
  });

  testWidgets('more than 300 exclusions: 600 of 1 000 stay reachable', (
    tester,
  ) async {
    // The old URL form rejected a draft this big; the body form has no cap.
    final staged = {for (var index = 0; index < 600; index++) 'p$index'};
    final bodies = <Map<String, dynamic>>[];
    List<dynamic>? picked;
    await _open(
      tester,
      _dio(size: 1000, bodies: bodies),
      excludeIds: staged,
      capture: (value) => picked = value,
    );

    expect(_scope(tester), contains('50 / 400'));
    expect(
      find.byKey(const Key('purchase-product-multi-option-p600')),
      findsOneWidget,
    );
    // The whole staged set left the device in ONE body, uncut.
    expect(bodies.first['exclude_ids'], hasLength(600));

    for (var page = 0; page < 7; page++) {
      await _loadMore(tester);
    }
    expect(_scope(tester), contains('400 / 400'));

    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-select-matching')),
    );
    await tester.pumpAndSettle();
    expect(_count(tester), '400');

    await _confirm(tester);
    expect(picked!.length, 400);
    expect(picked!.map((e) => e.id).toSet().length, 400);
    expect(staged.intersection(picked!.map((e) => e.id).toSet()), isEmpty);
  });

  testWidgets('select loaded takes only the loaded rows, matching takes all', (
    tester,
  ) async {
    final staged = {for (var index = 0; index < 100; index++) 'p$index'};
    await _open(tester, _dio(), excludeIds: staged);

    // Header checkbox: the 50 loaded rows, never the 150 eligible ones.
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-select-all')),
    );
    await tester.pumpAndSettle();
    expect(_count(tester), '50');

    // Unticking removes exactly those 50 again.
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-select-all')),
    );
    await tester.pumpAndSettle();
    expect(_count(tester), '0');

    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-select-matching')),
    );
    await tester.pumpAndSettle();
    expect(_count(tester), '150');
  });

  testWidgets('search and category filters combine with the exclusions', (
    tester,
  ) async {
    final staged = {'p20', 'p22', 'p24'};
    await _open(tester, _dio(), excludeIds: staged);

    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-category')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Bakery').last);
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('purchase-product-multi-picker-search')),
      'Picker 02',
    );
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    // 020-029: even numbers are Bakery, odd ones Dairy; 020/022/024 are
    // already staged, so only 026 and 028 remain.
    expect(
      find.byKey(const Key('purchase-product-multi-option-p26')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('purchase-product-multi-option-p28')),
      findsOneWidget,
    );
    for (final id in {'p20', 'p22', 'p24', 'p21', 'p23', 'p25'}) {
      expect(find.byKey(Key('purchase-product-multi-option-$id')), findsNothing);
    }
    expect(_scope(tester), contains('2 / 2'));
  });

  testWidgets('selection survives paging and filter changes', (tester) async {
    final staged = {for (var index = 0; index < 100; index++) 'p$index'};
    List<dynamic>? picked;
    await _open(
      tester,
      _dio(),
      excludeIds: staged,
      capture: (value) => picked = value,
    );

    await _tapOption(tester, 'p100');
    await _loadMore(tester);
    await _reveal(tester, 'p120');
    await _tapOption(tester, 'p120');
    expect(_count(tester), '2');

    // A different filter keeps the two explicit picks and shows other rows.
    await tester.enterText(
      find.byKey(const Key('purchase-product-multi-picker-search')),
      'Picker 149',
    );
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(_count(tester), '2');
    expect(
      find.byKey(const Key('purchase-product-multi-option-p149')),
      findsOneWidget,
    );

    await _confirm(tester);
    expect(picked!.map((e) => e.id).toList(), ['p100', 'p120']);
  });

  testWidgets('reopening after a confirmation offers the next products only', (
    tester,
  ) async {
    // First session: stage the 100 products the operator confirmed.
    List<dynamic>? first;
    await _open(tester, _dio(), capture: (value) => first = value);
    await _loadMore(tester);
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-select-all')),
    );
    await tester.pumpAndSettle();
    expect(_count(tester), '100');
    await _confirm(tester);
    expect(first!.length, 100);

    // Second session: those 100 are on the invoice now.
    final staged = first!.map((e) => e.id as String).toSet();
    List<dynamic>? second;
    await _open(
      tester,
      _dio(),
      excludeIds: staged,
      capture: (value) => second = value,
    );
    expect(_scope(tester), contains('50 / 150'));
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-select-matching')),
    );
    await tester.pumpAndSettle();
    await _confirm(tester);

    final firstIds = first!.map((e) => e.id as String).toSet();
    final secondIds = second!.map((e) => e.id as String).toSet();
    expect(secondIds.length, 150);
    // No purchase line can be duplicated: the two sets never overlap.
    expect(firstIds.intersection(secondIds), isEmpty);
    expect(firstIds.length + secondIds.length, 250);
  });
}
