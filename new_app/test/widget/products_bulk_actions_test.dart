// Products screen — advanced table features (multi-select, bulk actions,
// header sorting, column configuration).
//
// These tests drive the real screen through the real providers against a
// stubbed API, so the assertions cover the wire contract (which endpoint and
// payload the UI produces), not just widget presence.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/products/product_last_activity.dart';
import 'package:supermarket_pos/features/products/product_table_config.dart';
import 'package:supermarket_pos/features/products/products_screen.dart';
import 'package:supermarket_pos/main.dart';
import 'package:supermarket_pos/network/api_client.dart';

class MockDio extends Mock implements Dio {}

class FakeCredentialStorage extends SecureCredentialStorage {
  String? _token;
  List<String> _roles = [];
  List<String> _permissions = [];

  @override
  Future<bool> hasToken() async => _token != null && _token!.isNotEmpty;

  @override
  Future<String?> readToken() async => _token;

  @override
  Future<void> saveToken(String token) async => _token = token;

  @override
  Future<void> saveUserId(String userId) async {}

  @override
  Future<void> saveUserName(String name) async {}

  @override
  Future<void> saveUserRoles(List<String> roles) async => _roles = roles;

  @override
  Future<void> saveUserPermissions(List<String> permissions) async =>
      _permissions = permissions;

  @override
  Future<List<String>> readUserRoles() async => _roles;

  @override
  Future<List<String>> readUserPermissions() async => _permissions;

  @override
  Future<void> clearAll() async {
    _token = null;
    _roles = [];
    _permissions = [];
  }
}

const _productsPath = '/api/v1/products';
const _p1 = '00000000-0000-0000-0000-0000000000p1';
const _p2 = '00000000-0000-0000-0000-0000000000p2';

Map<String, dynamic> _adminLoginBody({List<String>? scopes}) => {
      'access_token': 'tok-admin',
      'token_type': 'bearer',
      'expires_in': 3600,
      'user': {
        'id': '00000000-0000-0000-0000-0000000000a1',
        'full_name': 'Admin',
        'is_active': true,
        'roles': [
          {
            'name': 'admin',
            'permissions': [
              for (final scope in scopes ??
                  const [
                    'product_view',
                    'product_create',
                    'product_update',
                    'product_archive',
                    'category_view',
                    'category_manage',
                  ])
                {'id': 'p-$scope', 'scope': scope, 'description': null},
            ],
          },
        ],
      },
    };

Map<String, dynamic> _productJson({
  required String id,
  required String name,
  required String barcode,
  String price = '100.0',
  String cost = '80.0',
  String quantity = '10.0',
  String? categoryId,
  String? categoryName,
  String createdAt = '2026-01-01T00:00:00Z',
  String? updatedAt = '2026-01-01T00:00:00Z',
}) =>
    {
      'id': id,
      'name': name,
      'barcode': barcode,
      'sku': null,
      'description': null,
      'unit': 'piece',
      'price': price,
      'cost': cost,
      'avg_cost': cost,
      'quantity': quantity,
      'low_stock_threshold': '5.0',
      'allow_negative_stock': false,
      'expiry_date': null,
      'image_path': null,
      'category_id': categoryId,
      'category_name': categoryName,
      'is_archived': false,
      'archived_at': null,
      'created_at': createdAt,
      'updated_at': updatedAt,
    };

Map<String, dynamic> _productsListBody({
  String p1CreatedAt = '2026-01-01T00:00:00Z',
  String? p1UpdatedAt = '2026-01-01T00:00:00Z',
  String p2CreatedAt = '2026-01-01T00:00:00Z',
  String? p2UpdatedAt = '2026-01-01T00:00:00Z',
}) => {
      'items': [
        _productJson(
          id: _p1,
          name: 'Apple Juice',
          barcode: '111222333',
          categoryId: '00000000-0000-0000-0000-0000000000c1',
          categoryName: 'Drinks',
          createdAt: p1CreatedAt,
          updatedAt: p1UpdatedAt,
        ),
        _productJson(
          id: _p2,
          name: 'Bread',
          barcode: '444555666',
          price: '50.0',
          cost: '30.0',
          quantity: '20.0',
          createdAt: p2CreatedAt,
          updatedAt: p2UpdatedAt,
        ),
      ],
      'total': 2,
      'page': 1,
      'page_size': 100,
      'pages': 1,
    };

Map<String, dynamic> _categoriesBody() => {
      'items': [
        {
          'id': '00000000-0000-0000-0000-0000000000c1',
          'name': 'Drinks',
          'parent_id': null,
          'sort_order': 0,
          'product_count': 1,
          'is_archived': false,
          'archived_at': null,
          'created_at': '2026-01-01T00:00:00Z',
          'updated_at': '2026-01-01T00:00:00Z',
        },
        {
          'id': '00000000-0000-0000-0000-0000000000c2',
          'name': 'Snacks',
          'parent_id': null,
          'sort_order': 1,
          'product_count': 0,
          'is_archived': false,
          'archived_at': null,
          'created_at': '2026-01-01T00:00:00Z',
          'updated_at': '2026-01-01T00:00:00Z',
        },
      ],
      'total': 2,
      'page': 1,
      'page_size': 100,
      'pages': 1,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  setUpAll(() {
    registerFallbackValue(<String, dynamic>{});
  });

  Response<dynamic> ok(String path, Object? data, {int status = 200}) =>
      Response<dynamic>(
        requestOptions: RequestOptions(path: path),
        data: data,
        statusCode: status,
      );

  void stub(
    MockDio dio, {
    List<Map<String, dynamic>>? productQueries,
    Map<String, dynamic>? bulkResponse,
    Map<String, dynamic>? productsBody,
    List<String>? scopes,
  }) {
    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(BaseOptions());
    when(() => dio.get('/api/v1/auth/setup/check')).thenAnswer(
      (_) async => ok('/api/v1/auth/setup/check', {'setup_needed': false}),
    );
    when(() => dio.get('/api/v1/auth/login-users')).thenAnswer(
      (_) async => ok('/api/v1/auth/login-users', {
        'items': [
          {
            'id': '00000000-0000-0000-0000-0000000000a1',
            'full_name': 'Admin',
            'is_active': true,
            'roles': [
              {'name': 'admin'},
            ],
          },
        ],
        'total': 1,
      }),
    );
    when(() => dio.post('/api/v1/auth/login', data: any(named: 'data')))
        .thenAnswer(
      (_) async => ok('/api/v1/auth/login', _adminLoginBody(scopes: scopes)),
    );
    when(() => dio.post('/api/v1/auth/logout-token',
        data: any(named: 'data'))).thenAnswer(
      (_) async => ok('/api/v1/auth/logout-token', {'message': 'ok'}),
    );
    when(
      () => dio.get(
        _productsPath,
        queryParameters: any(named: 'queryParameters'),
      ),
    ).thenAnswer((invocation) async {
      if (productQueries != null) {
        final params = invocation.namedArguments[#queryParameters];
        if (params is Map<String, dynamic>) {
          productQueries.add(Map<String, dynamic>.from(params));
        }
      }
      return ok(_productsPath, productsBody ?? _productsListBody());
    });
    when(
      () => dio.get(
        '/api/v1/categories',
        queryParameters: any(named: 'queryParameters'),
      ),
    ).thenAnswer((_) async => ok('/api/v1/categories', _categoriesBody()));
    when(
      () => dio.post(
        '/api/v1/products/bulk/category',
        data: any(named: 'data'),
      ),
    ).thenAnswer(
      (_) async => ok(
        '/api/v1/products/bulk/category',
        bulkResponse ??
            {
              'requested': 1,
              'succeeded': 1,
              'product_ids': [_p1],
              'rejected': <Map<String, dynamic>>[],
            },
      ),
    );
    when(
      () => dio.post(
        '/api/v1/products/bulk/archive',
        data: any(named: 'data'),
      ),
    ).thenAnswer(
      (_) async => ok(
        '/api/v1/products/bulk/archive',
        bulkResponse ??
            {
              'requested': 2,
              'succeeded': 2,
              'product_ids': [_p1, _p2],
              'rejected': <Map<String, dynamic>>[],
            },
      ),
    );
  }

  Future<void> pumpProducts(
    WidgetTester tester,
    MockDio dio, {
    List<String>? scopes,
  }) async {
    tester.view.physicalSize = const Size(2200, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
          credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
        ],
        child: const SupermarketPosApp(),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Admin'));
    await tester.pumpAndSettle();
    for (final digit in ['1', '2', '3', '4']) {
      await tester.tap(find.text(digit));
      await tester.pump();
    }
    await tester.tap(find.byKey(const Key('login-submit-button')));
    await tester.pumpAndSettle();

    // The nav label is localized (Arabic is the default locale).
    await tester.tap(find.text(AppStrings.t('products', 'ar')));
    await tester.pumpAndSettle();
    expect(find.byType(ProductsScreen), findsOneWidget);
  }

  group('multi-selection', () {
    testWidgets('each row and the header expose a selection checkbox',
        (tester) async {
      final dio = MockDio();
      stub(dio);
      await pumpProducts(tester, dio);

      expect(find.byKey(const Key('products-bulk-check-all')), findsOneWidget);
      expect(
        find.byKey(const Key('product-bulk-check-$_p1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('product-bulk-check-$_p2')),
        findsOneWidget,
      );
      // Actions stay untouched next to the utility checkbox.
      expect(
        find.byKey(const Key('product-edit-$_p1')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('selecting a product shows the bulk toolbar with a count',
        (tester) async {
      final dio = MockDio();
      stub(dio);
      await pumpProducts(tester, dio);

      expect(find.byKey(const Key('products-bulk-bar')), findsNothing);

      await tester.tap(find.byKey(const Key('product-bulk-check-$_p1')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('products-bulk-bar')), findsOneWidget);
      expect(
        find.text(
          AppStrings.t('bulk_selected_count', 'ar')
              .replaceAll('{count}', '1'),
        ),
        findsOneWidget,
      );

      // Selecting the same row again deselects it — never a duplicate.
      await tester.tap(find.byKey(const Key('product-bulk-check-$_p1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('products-bulk-bar')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('header select-all covers the page, deselect-all clears it',
        (tester) async {
      final dio = MockDio();
      stub(dio);
      await pumpProducts(tester, dio);

      await tester.tap(find.byKey(const Key('products-bulk-check-all')));
      await tester.pumpAndSettle();
      expect(
        find.text(
          AppStrings.t('bulk_selected_count', 'ar')
              .replaceAll('{count}', '2'),
        ),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('products-bulk-clear')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('products-bulk-bar')), findsNothing);

      // Toggle again from the header: still exactly the two visible rows.
      await tester.tap(find.byKey(const Key('products-bulk-check-all')));
      await tester.pumpAndSettle();
      expect(
        find.text(
          AppStrings.t('bulk_selected_count', 'ar')
              .replaceAll('{count}', '2'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('the selection survives searching and sorting',
        (tester) async {
      final dio = MockDio();
      final queries = <Map<String, dynamic>>[];
      stub(dio, productQueries: queries);
      await pumpProducts(tester, dio);

      await tester.tap(find.byKey(const Key('product-bulk-check-$_p1')));
      await tester.pumpAndSettle();

      // Sorting re-queries the list; the selection is keyed by product id.
      await tester.tap(
        find.byKey(const Key('products-sort-header-price')),
      );
      await tester.pumpAndSettle();
      expect(queries.last['sort_by'], 'price');

      expect(
        find.text(
          AppStrings.t('bulk_selected_count', 'ar')
              .replaceAll('{count}', '1'),
        ),
        findsOneWidget,
      );

      // Searching keeps it too.
      await tester.enterText(
        find.byKey(const Key('products-search-field')),
        'apple',
      );
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(queries.last['search'], 'apple');
      expect(find.byKey(const Key('products-bulk-bar')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('header sorting', () {
    testWidgets('clicking a sortable header cycles asc → desc → default',
        (tester) async {
      final dio = MockDio();
      final queries = <Map<String, dynamic>>[];
      stub(dio, productQueries: queries);
      await pumpProducts(tester, dio);

      expect(queries.last['sort_by'], 'name');

      await tester.tap(find.byKey(const Key('products-sort-header-price')));
      await tester.pumpAndSettle();
      expect(queries.last['sort_by'], 'price');
      expect(queries.last['sort_order'], 'asc');
      expect(
        find.byIcon(Icons.arrow_upward),
        findsWidgets,
        reason: 'an active sort must be visible in the header',
      );

      await tester.tap(find.byKey(const Key('products-sort-header-price')));
      await tester.pumpAndSettle();
      expect(queries.last['sort_by'], 'price');
      expect(queries.last['sort_order'], 'desc');
      expect(find.byIcon(Icons.arrow_downward), findsWidgets);

      await tester.tap(find.byKey(const Key('products-sort-header-price')));
      await tester.pumpAndSettle();
      // Back to the catalog's default order, with no active indicator.
      expect(queries.last['sort_by'], 'name');
      expect(queries.last['sort_order'], 'asc');
      expect(find.byIcon(Icons.arrow_upward), findsNothing);
      expect(find.byIcon(Icons.arrow_downward), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('cost, profit and quantity headers sort too', (tester) async {
      final dio = MockDio();
      final queries = <Map<String, dynamic>>[];
      stub(dio, productQueries: queries);
      await pumpProducts(tester, dio);

      for (final field in ['cost', 'profit', 'quantity']) {
        await tester.tap(find.byKey(Key('products-sort-header-$field')));
        await tester.pumpAndSettle();
        expect(queries.last['sort_by'], field, reason: '$field header');
        expect(queries.last['sort_order'], 'asc');
      }
      expect(tester.takeException(), isNull);
    });
  });

  group('bulk category assignment', () {
    testWidgets('asks for confirmation and posts the selection',
        (tester) async {
      final dio = MockDio();
      stub(dio);
      await pumpProducts(tester, dio);

      await tester.tap(find.byKey(const Key('product-bulk-check-$_p1')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('products-bulk-assign-category')),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('bulk-category-dialog')), findsOneWidget);
      // The dialog states how many products will change.
      expect(
        find.text(
          AppStrings.t('bulk_products_will_update', 'ar')
              .replaceAll('{count}', '1'),
        ),
        findsOneWidget,
      );
      // Confirmation is disabled until a category is chosen.
      final confirm = tester.widget<FilledButton>(
        find.byKey(const Key('bulk-category-confirm')),
      );
      expect(confirm.onPressed, isNull);

      await tester.tap(find.byKey(const Key('bulk-category-field')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Snacks').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('bulk-category-confirm')));
      await tester.pumpAndSettle();

      final posted = verify(
        () => dio.post(
          '/api/v1/products/bulk/category',
          data: captureAny(named: 'data'),
        ),
      ).captured.single as Map<String, dynamic>;
      expect(posted['product_ids'], [_p1]);
      expect(posted['category_id'], '00000000-0000-0000-0000-0000000000c2');
      // Success clears the selection and hides the toolbar.
      expect(find.byKey(const Key('products-bulk-bar')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('cancelling the dialog sends nothing', (tester) async {
      final dio = MockDio();
      stub(dio);
      await pumpProducts(tester, dio);

      await tester.tap(find.byKey(const Key('product-bulk-check-$_p1')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('products-bulk-assign-category')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('bulk-category-cancel')));
      await tester.pumpAndSettle();

      verifyNever(
        () => dio.post(
          '/api/v1/products/bulk/category',
          data: any(named: 'data'),
        ),
      );
      // The selection is kept so the operator can retry.
      expect(find.byKey(const Key('products-bulk-bar')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('bulk delete', () {
    testWidgets('requires an explicit confirmation', (tester) async {
      final dio = MockDio();
      stub(dio);
      await pumpProducts(tester, dio);

      await tester.tap(find.byKey(const Key('products-bulk-check-all')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-bulk-delete')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('bulk-delete-dialog')), findsOneWidget);
      expect(
        find.text(
          AppStrings.t('bulk_products_selected', 'ar')
              .replaceAll('{count}', '2'),
        ),
        findsOneWidget,
      );
      // The historical-data warning is shown before anything happens.
      expect(find.byKey(const Key('bulk-delete-warning')), findsOneWidget);

      await tester.tap(find.byKey(const Key('bulk-delete-cancel')));
      await tester.pumpAndSettle();
      verifyNever(
        () => dio.post(
          '/api/v1/products/bulk/archive',
          data: any(named: 'data'),
        ),
      );

      await tester.tap(find.byKey(const Key('products-bulk-delete')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('bulk-delete-confirm')));
      await tester.pumpAndSettle();

      final posted = verify(
        () => dio.post(
          '/api/v1/products/bulk/archive',
          data: captureAny(named: 'data'),
        ),
      ).captured.single as Map<String, dynamic>;
      expect((posted['product_ids'] as List).toSet(), {_p1, _p2});
      expect(find.byKey(const Key('products-bulk-bar')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a single product still needs confirmation', (tester) async {
      final dio = MockDio();
      stub(dio);
      await pumpProducts(tester, dio);

      await tester.tap(find.byKey(const Key('product-bulk-check-$_p1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-bulk-delete')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('bulk-delete-dialog')), findsOneWidget);
      await tester.tap(find.byKey(const Key('bulk-delete-confirm')));
      await tester.pumpAndSettle();
      verify(
        () => dio.post(
          '/api/v1/products/bulk/archive',
          data: any(named: 'data'),
        ),
      ).called(1);
      expect(tester.takeException(), isNull);
    });
  });

  group('column configuration', () {
    testWidgets('the dialog cannot hide Actions and enforces the ceiling',
        (tester) async {
      final dio = MockDio();
      stub(dio);
      await pumpProducts(tester, dio);

      await tester.tap(find.byKey(const Key('products-columns-button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('products-columns-dialog')), findsOneWidget);

      // Default layout = 12 columns, so the ceiling notice is already shown.
      expect(find.byKey(const Key('products-columns-limit')), findsOneWidget);

      final actionsTile = tester.widget<CheckboxListTile>(
        find.byKey(const Key('products-column-toggle-actions')),
      );
      expect(actionsTile.value, isTrue);
      expect(
        actionsTile.onChanged,
        isNull,
        reason: 'the Actions column must not be switchable',
      );

      // A 13th column is not reachable while twelve are visible.
      final skuTile = tester.widget<CheckboxListTile>(
        find.byKey(const Key('products-column-toggle-sku')),
      );
      expect(skuTile.value, isFalse);
      expect(skuTile.onChanged, isNull);

      // Freeing the Markup column makes room for exactly one more.
      await tester.ensureVisible(
        find.byKey(const Key('products-column-toggle-markup')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('products-column-toggle-markup')),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('products-column-toggle-sku')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-column-toggle-sku')));
      await tester.pumpAndSettle();

      // Back at the ceiling: the next column is blocked again.
      final avgCostTile = tester.widget<CheckboxListTile>(
        find.byKey(const Key('products-column-toggle-avgCost')),
      );
      expect(avgCostTile.onChanged, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a column can be hidden and the table follows',
        (tester) async {
      final dio = MockDio();
      stub(dio);
      await pumpProducts(tester, dio);

      expect(
        find.text(AppStrings.t('unit', 'ar')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('products-columns-button')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('products-column-toggle-unit')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-column-toggle-unit')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-columns-close')));
      await tester.pumpAndSettle();

      expect(find.text(AppStrings.t('unit', 'ar')), findsNothing);
      // The rest of the table is untouched.
      expect(find.text('Apple Juice'), findsOneWidget);
      expect(find.byKey(const Key('product-edit-$_p1')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('reset restores the default layout', (tester) async {
      final dio = MockDio();
      stub(dio);
      await pumpProducts(tester, dio);

      await tester.tap(find.byKey(const Key('products-columns-button')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('products-column-toggle-unit')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-column-toggle-unit')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-columns-reset')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-columns-close')));
      await tester.pumpAndSettle();

      expect(find.text(AppStrings.t('unit', 'ar')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the saved layout is restored when the page is reopened',
        (tester) async {
      final dio = MockDio();
      stub(dio);
      await pumpProducts(tester, dio);

      await tester.tap(find.byKey(const Key('products-columns-button')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('products-column-toggle-unit')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-column-toggle-unit')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-columns-close')));
      await tester.pumpAndSettle();
      expect(find.text(AppStrings.t('unit', 'ar')), findsNothing);

      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getStringList(kProductTableColumnsPrefsKey);
      expect(stored, isNotNull);
      expect(stored, isNot(contains(ProductColumn.unit.name)));
      expect(stored, contains(ProductColumn.actions.name));
    });
  });

  group('Last Activity column', () {
    testWidgets(
        'is hidden by default; enabling shows creation date for new '
        'products and modification date for edited products', (tester) async {
      final dio = MockDio();
      final queries = <Map<String, dynamic>>[];
      stub(
        dio,
        productQueries: queries,
        productsBody: _productsListBody(
          p1CreatedAt: '2026-01-01T00:00:00Z',
          p1UpdatedAt: '2026-01-01T00:00:00Z',
          p2CreatedAt: '2026-01-02T09:15:00Z',
          p2UpdatedAt: '2026-06-15T10:30:00Z',
        ),
      );
      await pumpProducts(tester, dio);

      // Default: the optional column is not rendered.
      expect(
        find.byKey(const Key('product-last-activity-$_p1')),
        findsNothing,
      );

      await tester.tap(find.byKey(const Key('products-columns-button')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('products-column-toggle-markup')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('products-column-toggle-markup')),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('products-column-toggle-lastActivity')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('products-column-toggle-lastActivity')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-columns-close')));
      await tester.pumpAndSettle();

      expect(find.text(AppStrings.t('last_activity', 'ar')), findsOneWidget);
      final newText = tester.widget<Text>(
        find.byKey(const Key('product-last-activity-$_p1')),
      );
      expect(
        newText.data,
        formatProductLastActivity(
          DateTime.parse('2026-01-01T00:00:00Z'),
          'ar',
        ),
      );
      final editedText = tester.widget<Text>(
        find.byKey(const Key('product-last-activity-$_p2')),
      );
      expect(
        editedText.data,
        formatProductLastActivity(
          DateTime.parse('2026-06-15T10:30:00Z'),
          'ar',
        ),
      );
      final tooltip = tester.widget<Tooltip>(
        find.ancestor(
          of: find.byKey(const Key('product-last-activity-$_p2')),
          matching: find.byType(Tooltip),
        ),
      );
      expect(
        tooltip.message,
        formatProductLastActivityTooltip(
          DateTime.parse('2026-06-15T10:30:00Z'),
          'ar',
        ),
      );

      // Existing Last Edited sorting still works with the column enabled.
      await tester.tap(find.byKey(const Key('products-sort-filter')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.text('${AppStrings.t('last_edited', 'ar')} ↓').last,
      );
      await tester.pumpAndSettle();
      expect(queries.last['sort_by'], 'updated_at');
      expect(queries.last['sort_order'], 'desc');
      expect(tester.takeException(), isNull);
    });

    testWidgets('falls back to creation date when updated_at is null',
        (tester) async {
      final dio = MockDio();
      stub(
        dio,
        productsBody: _productsListBody(
          p1CreatedAt: '2026-02-03T07:05:00Z',
          p1UpdatedAt: null,
          p2CreatedAt: '2026-02-03T07:05:00Z',
          p2UpdatedAt: null,
        ),
      );
      await pumpProducts(tester, dio);
      await tester.tap(find.byKey(const Key('products-columns-button')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('products-column-toggle-markup')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('products-column-toggle-markup')),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('products-column-toggle-lastActivity')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('products-column-toggle-lastActivity')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-columns-close')));
      await tester.pumpAndSettle();

      final text = tester.widget<Text>(
        find.byKey(const Key('product-last-activity-$_p1')),
      );
      expect(
        text.data,
        formatProductLastActivity(
          DateTime.parse('2026-02-03T07:05:00Z'),
          'ar',
        ),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('column disappears again when disabled', (tester) async {
      final dio = MockDio();
      stub(dio);
      await pumpProducts(tester, dio);

      Future<void> toggleColumn(String name) async {
        await tester.tap(find.byKey(const Key('products-columns-button')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(Key('products-column-toggle-$name')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(Key('products-column-toggle-$name')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('products-columns-close')));
        await tester.pumpAndSettle();
      }

      await toggleColumn('markup');
      await toggleColumn('lastActivity');
      expect(
        find.byKey(const Key('product-last-activity-$_p1')),
        findsOneWidget,
      );

      await toggleColumn('lastActivity');
      expect(
        find.byKey(const Key('product-last-activity-$_p1')),
        findsNothing,
      );
      expect(find.text(AppStrings.t('last_activity', 'ar')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('existing saved column preferences remain intact',
        (tester) async {
      SharedPreferences.setMockInitialValues({
        kProductTableColumnsPrefsKey: <String>[
          'name',
          'sku',
          'barcode',
          'category',
          'price',
          'cost',
          'profit',
          'wholesale',
          'quantity',
          'status',
          'actions',
        ],
      });
      final dio = MockDio();
      stub(dio);
      await pumpProducts(tester, dio);

      // Saved custom layout: sku shown, markup hidden, Last Activity hidden.
      expect(find.text(AppStrings.t('sku', 'ar')), findsOneWidget);
      expect(find.text(AppStrings.t('markup', 'ar')), findsNothing);
      expect(find.text(AppStrings.t('last_activity', 'ar')), findsNothing);

      // The saved layout has one free slot: enable Last Activity.
      await tester.tap(find.byKey(const Key('products-columns-button')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('products-column-toggle-lastActivity')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('products-column-toggle-lastActivity')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-columns-close')));
      await tester.pumpAndSettle();

      expect(find.text(AppStrings.t('sku', 'ar')), findsOneWidget);
      expect(find.text(AppStrings.t('markup', 'ar')), findsNothing);
      expect(find.text(AppStrings.t('last_activity', 'ar')), findsOneWidget);
      expect(find.text(AppStrings.t('unit', 'ar')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('permissions', () {
    testWidgets('a view-only user gets no bulk or column controls',
        (tester) async {
      final dio = MockDio();
      stub(dio, scopes: ['product_view']);
      await pumpProducts(tester, dio);

      expect(find.byKey(const Key('products-bulk-bar')), findsNothing);
      // No update/archive scope: the Actions column cannot exist either, so
      // there is nothing to configure.
      expect(
        find.byKey(const Key('products-bulk-assign-category')),
        findsNothing,
      );
      expect(find.byKey(const Key('products-columns-button')), findsOneWidget);
      await tester.tap(find.byKey(const Key('products-columns-button')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('products-column-toggle-actions')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });
  });
}
