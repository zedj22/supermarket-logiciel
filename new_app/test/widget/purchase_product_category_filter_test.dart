// Purchase product-selection — category filter.
//
// The category dropdown lives inside the product pickers used by the
// Purchases workflow (single line picker + bulk multi picker), never on the
// Purchases screen itself. Contracts covered here:
// - "All" is the default and lists every product;
// - a category shows only its own products and "All" restores everything;
// - search stays inside the selected category (server-scoped request);
// - changing category never clears picks already made in the multi picker,
//   nor the quantities already typed on the caller's purchase lines;
// - the filter is localized (Arabic sample, RTL host).
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/products/models.dart';
import 'package:supermarket_pos/features/purchases/bulk_purchase_dialog.dart';
import 'package:supermarket_pos/features/purchases/purchase_multi_picker.dart';
import 'package:supermarket_pos/features/purchases/purchase_pickers.dart';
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
  Future<List<String>> readUserRoles() async => ['admin'];

  @override
  Future<List<String>> readUserPermissions() async => [];

  @override
  Future<void> clearAll() async {}
}

const String _dairy = 'c-dairy';
const String _bakery = 'c-bakery';

Map<String, dynamic> _product(
  String id,
  String name,
  String categoryId,
  String categoryName,
) => {
  'id': id,
  'name': name,
  'barcode': null,
  'sku': null,
  'unit': 'piece',
  'price': '150.000',
  'cost': '100.000',
  'avg_cost': '100.000',
  'quantity': '0.000',
  'low_stock_threshold': '5',
  'allow_negative_stock': false,
  'vat_rate': 0,
  'category_id': categoryId,
  'category_name': categoryName,
  'is_archived': false,
};

final List<Map<String, dynamic>> _products = [
  _product('p1', 'Milk', _dairy, 'Dairy'),
  _product('p2', 'Cheese', _dairy, 'Dairy'),
  _product('p3', 'Bread', _bakery, 'Bakery'),
];

const List<Map<String, dynamic>> _categories = [
  {
    'id': _dairy,
    'name': 'Dairy',
    'parent_id': null,
    'sort_order': 0,
    'product_count': 2,
    'is_archived': false,
  },
  {
    'id': _bakery,
    'name': 'Bakery',
    'parent_id': null,
    'sort_order': 0,
    'product_count': 1,
    'is_archived': false,
  },
];

bool _matches(Map<String, dynamic> product, String query) {
  if (query.isEmpty) return true;
  return product['name'].toString().toLowerCase().contains(query.toLowerCase());
}

class _Captured {
  final List<Map<String, dynamic>> requests = [];
}

Response<dynamic> _ok(String path, Object? data) => Response<dynamic>(
  requestOptions: RequestOptions(path: path),
  statusCode: 200,
  data: data,
);

MockDio _dio(_Captured captured) {
  final dio = MockDio();
  when(() => dio.interceptors).thenReturn(Interceptors());
  when(() => dio.options).thenReturn(BaseOptions());
  when(
    () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
  ).thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String;
    final params = Map<String, dynamic>.from(
      (invocation.namedArguments[#queryParameters] as Map?) ?? const {},
    );
    captured.requests.add({'path': path, ...params});
    if (path == '/api/v1/categories') {
      return _ok(path, {
        'items': _categories,
        'total': _categories.length,
        'page': 1,
        'page_size': 100,
        'pages': 1,
      });
    }
    if (path == '/api/v1/products/search') {
      final q = (params['q'] as String? ?? '').trim();
      final items = _products.where((p) => _matches(p, q)).toList();
      return _ok(path, {'items': items, 'total': items.length});
    }
    if (path == '/api/v1/products') {
      final category = params['category_id'] as String?;
      final q = (params['search'] as String? ?? '').trim();
      final items = _products
          .where(
            (p) =>
                (category == null || p['category_id'] == category) &&
                _matches(p, q),
          )
          .toList();
      return _ok(path, {
        'items': items,
        'total': items.length,
        'page': 1,
        'page_size': 40,
        'pages': 1,
      });
    }
    return _ok(path, {'items': <dynamic>[], 'total': 0, 'pages': 1});
  });
  when(() => dio.get(any())).thenAnswer(
    (invocation) async => _ok(invocation.positionalArguments.first as String, {
      'items': <dynamic>[],
      'total': 0,
      'pages': 1,
    }),
  );
  // The multi picker reads its eligible pages from the body endpoint.
  when(() => dio.post(any(), data: any(named: 'data'))).thenAnswer((
    invocation,
  ) async {
    final path = invocation.positionalArguments.first as String;
    final body = Map<String, dynamic>.from(
      (invocation.namedArguments[#data] as Map?) ?? const {},
    );
    captured.requests.add({'path': path, ...body});
    final category = body['category_id'] as String?;
    final q = (body['search'] as String? ?? '').trim();
    final excluded = (body['exclude_ids'] as List?)?.cast<String>() ?? const [];
    final items = _products
        .where((p) => !excluded.contains(p['id']))
        .where(
          (p) =>
              (category == null || p['category_id'] == category) &&
              _matches(p, q),
        )
        .toList();
    return _ok(path, {
      'items': items,
      'total': items.length,
      'page': 1,
      'page_size': 50,
      'pages': 1,
    });
  });
  return dio;
}

List<ProductModel>? _picked;

Future<void> _pumpHost(
  WidgetTester tester, {
  required MockDio dio,
  required Future<void> Function(BuildContext context) open,
  AppLocale locale = AppLocale.en,
  TextDirection direction = TextDirection.ltr,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
        credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
        localeProvider.overrideWith((_) => LocaleNotifier()..setLocale(locale)),
      ],
      child: MaterialApp(
        // Mirror the app's global locale wiring so Localizations.localeOf
        // (which the picker labels read) follows the selected language.
        locale: Locale(locale.name),
        supportedLocales: appSupportedLocales,
        localizationsDelegates: appLocalizationsDelegates,
        home: Directionality(
          textDirection: direction,
          child: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                key: const Key('open-picker'),
                onPressed: () => open(context),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.byKey(const Key('open-picker')));
  await tester.pumpAndSettle();
}

Future<void> _openMulti(WidgetTester tester, MockDio dio) async {
  _picked = null;
  await _pumpHost(
    tester,
    dio: dio,
    open: (context) => showPurchaseProductMultiPicker(
      context,
    ).then((value) => _picked = value),
  );
}

Future<void> _selectCategory(
  WidgetTester tester,
  String dropdownKey,
  String label,
) async {
  await tester.tap(find.byKey(Key(dropdownKey)));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

const String _multiCategory = 'purchase-product-multi-picker-category';
const String _singleCategory = 'purchase-product-picker-category';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('All is the default and displays every product', (tester) async {
    final captured = _Captured();
    await _openMulti(tester, _dio(captured));

    expect(find.byKey(const Key(_multiCategory)), findsOneWidget);
    expect(find.text(AppStrings.t('category', 'en')), findsOneWidget);
    expect(find.text(AppStrings.t('all', 'en')), findsWidgets);
    for (final product in _products) {
      expect(
        find.byKey(Key('purchase-product-multi-option-${product['id']}')),
        findsOneWidget,
      );
    }
    // No category was sent: every page comes from the eligible endpoint.
    expect(
      captured.requests.first['path'],
      '/api/v1/products/available',
    );
  });

  testWidgets('selecting a category displays only its products', (
    tester,
  ) async {
    final captured = _Captured();
    await _openMulti(tester, _dio(captured));

    await _selectCategory(tester, _multiCategory, 'Bakery');

    expect(
      find.byKey(const Key('purchase-product-multi-option-p3')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('purchase-product-multi-option-p1')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('purchase-product-multi-option-p2')),
      findsNothing,
    );
    final request = captured.requests.lastWhere(
      (r) => r['path'] == '/api/v1/products/available',
    );
    expect(request['category_id'], _bakery);
  });

  testWidgets('search stays within the selected category', (tester) async {
    final captured = _Captured();
    await _openMulti(tester, _dio(captured));

    await _selectCategory(tester, _multiCategory, 'Dairy');
    await tester.enterText(
      find.byKey(const Key('purchase-product-multi-picker-search')),
      'milk',
    );
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('purchase-product-multi-option-p1')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('purchase-product-multi-option-p2')),
      findsNothing,
    );
    final request = captured.requests.lastWhere(
      (r) => r['path'] == '/api/v1/products/available',
    );
    expect(request['category_id'], _dairy);
    expect(request['search'], 'milk');
  });

  testWidgets('selecting All restores every product', (tester) async {
    final captured = _Captured();
    await _openMulti(tester, _dio(captured));

    await _selectCategory(tester, _multiCategory, 'Bakery');
    expect(
      find.byKey(const Key('purchase-product-multi-option-p1')),
      findsNothing,
    );

    await _selectCategory(tester, _multiCategory, AppStrings.t('all', 'en'));

    for (final product in _products) {
      expect(
        find.byKey(Key('purchase-product-multi-option-${product['id']}')),
        findsOneWidget,
      );
    }
  });

  testWidgets('changing category keeps earlier picks and their pick order', (
    tester,
  ) async {
    final captured = _Captured();
    await _openMulti(tester, _dio(captured));

    await tester.tap(find.byKey(const Key('purchase-product-multi-option-p1')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Text>(
            find.byKey(const Key('purchase-product-multi-picker-count')),
          )
          .data,
      '1',
    );

    await _selectCategory(tester, _multiCategory, 'Bakery');
    // The hidden pick is retained while another category is displayed.
    expect(
      find.byKey(const Key('purchase-product-multi-option-p1')),
      findsNothing,
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(const Key('purchase-product-multi-picker-count')),
          )
          .data,
      '1',
    );

    await _selectCategory(tester, _multiCategory, AppStrings.t('all', 'en'));
    expect(
      tester
          .widget<CheckboxListTile>(
            find.byKey(const Key('purchase-product-multi-option-p1')),
          )
          .value,
      isTrue,
    );

    await tester.tap(find.byKey(const Key('purchase-product-multi-option-p3')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-confirm')),
    );
    await tester.pumpAndSettle();

    expect(_picked?.map((p) => p.id).toList(), ['p1', 'p3']);
  });

  testWidgets('category changes never reset quantities on the purchase lines', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final captured = _Captured();
    await _pumpHost(
      tester,
      dio: _dio(captured),
      open: (context) => showBulkPurchaseDialog(context),
    );
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);

    await tester.tap(find.byKey(const Key('bulk-purchase-add-products')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('purchase-product-multi-option-p1')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-confirm')),
    );
    await tester.pumpAndSettle();

    final qty = find.byKey(const Key('bulk-purchase-line-qty-0'));
    await tester.enterText(qty, '7');
    await tester.pump();

    // Re-open the picker on another category, then cancel it.
    await tester.tap(find.byKey(const Key('bulk-purchase-add-products')));
    await tester.pumpAndSettle();
    await _selectCategory(tester, _multiCategory, 'Bakery');
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-cancel')),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
    expect(tester.widget<TextField>(qty).controller!.text, '7');
  });

  testWidgets(
    'single product picker filters by category, searches inside it and '
    'restores All',
    (tester) async {
      final captured = _Captured();
      await _pumpHost(
        tester,
        dio: _dio(captured),
        open: (context) async {
          await showPurchaseProductPicker(context);
        },
      );

      expect(
        find.byKey(const Key('purchase-product-option-p1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('purchase-product-option-p3')),
        findsOneWidget,
      );

      await _selectCategory(tester, _singleCategory, 'Bakery');
      expect(
        find.byKey(const Key('purchase-product-option-p3')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('purchase-product-option-p1')), findsNothing);

      await _selectCategory(tester, _singleCategory, AppStrings.t('all', 'en'));
      expect(
        find.byKey(const Key('purchase-product-option-p1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('purchase-product-option-p3')),
        findsOneWidget,
      );

      await _selectCategory(tester, _singleCategory, 'Dairy');
      await tester.enterText(
        find.byKey(const Key('purchase-product-picker-search')),
        'cheese',
      );
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('purchase-product-option-p2')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('purchase-product-option-p1')), findsNothing);
    },
  );

  testWidgets('Arabic picker shows localized Category and All labels', (
    tester,
  ) async {
    final captured = _Captured();
    _picked = null;
    await _pumpHost(
      tester,
      dio: _dio(captured),
      locale: AppLocale.ar,
      direction: TextDirection.rtl,
      open: (context) => showPurchaseProductMultiPicker(context),
    );

    expect(find.text(AppStrings.t('category', 'ar')), findsOneWidget);
    expect(find.text(AppStrings.t('all', 'ar')), findsWidgets);
    expect(tester.takeException(), isNull);
  });
}
