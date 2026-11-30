// Compact laptop layout contract (KlickPOS Windows desktop).
//
// 1280x720 and 1366x768 are the sizes the till is actually installed on.
// They get a dedicated vertical rhythm — a shorter app bar, 16px page
// gutters, a 56px favorites strip and ONE merged POS action row — while
// 1600x900 and 1920x1080 keep the spacious design untouched: 56px bar,
// 24px gutters, a 72px favorites strip and the 2x2 action grid.
//
// Presentation only: this suite reads geometry. No business value, key or
// callback is asserted here — those keep their own suites.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/core/responsive/responsive.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/dashboard/dashboard_screen.dart';
import 'package:supermarket_pos/features/shell/app_nav_rail.dart';
import 'package:supermarket_pos/main.dart';
import 'package:supermarket_pos/network/api_client.dart';
import 'package:supermarket_pos/router/app_router.dart';

import '../helpers/pos_catalog_mode.dart';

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

const _allScopes = [
  'pos_sale',
  'pos_return',
  'pos_credit_sale',
  'pos_discount',
  'pos_void',
  'pos_price_override',
  'product_view',
  'product_create',
  'product_update',
  'product_archive',
  'category_manage',
  'inventory_view',
  'inventory_adjust',
  'customer_view',
  'customer_manage',
  'supplier_view',
  'supplier_manage',
  'purchase_view',
  'purchase_create',
  'purchase_delete',
  'promotion_view',
  'promotion_create',
  'promotion_update',
  'user_manage',
  'report_financial',
  'export_data',
  'facturation_view',
  'expense_view',
  'expense_create',
  'expense_cancel',
  'audit_view',
];

const _emptyBody = {
  'items': <Map<String, dynamic>>[],
  'total': 0,
  'page': 1,
  'page_size': 25,
  'pages': 1,
};

Map<String, dynamic> _loginBody() => {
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
              for (final s in _allScopes)
                {'id': 'p-$s', 'scope': s, 'description': null},
            ],
          },
        ],
      },
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() => registerFallbackValue(<String, dynamic>{}));

  Response<dynamic> okResponse(String path, Object? data) =>
      Response<dynamic>(
        requestOptions: RequestOptions(path: path),
        data: data,
        statusCode: 200,
      );

  void stubRequests(MockDio dio) {
    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(BaseOptions());
    when(
      () => dio.post(any(), data: any(named: 'data')),
    ).thenAnswer((invocation) async {
      final path = invocation.positionalArguments.first as String;
      if (path == '/api/v1/auth/login') {
        return okResponse(path, _loginBody());
      }
      return okResponse(path, {'message': 'ok'});
    });
    when(
      () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
    ).thenAnswer((invocation) async {
      final path = invocation.positionalArguments.first as String;
      if (path == '/api/v1/expenses/summary') {
        return okResponse(path, {
          'count': 0,
          'total_amount': '0',
          'drawer_amount': '0',
          'external_amount': '0',
        });
      }
      return okResponse(path, _emptyBody);
    });
    when(() => dio.get(any())).thenAnswer((invocation) async {
      final path = invocation.positionalArguments.first as String;
      if (path == '/api/v1/auth/setup/check') {
        return okResponse(path, {'setup_needed': false});
      }
      if (path == '/api/v1/auth/login-users') {
        return okResponse(path, {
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
        });
      }
      // A short favorites strip, so its compact/roomy height is real.
      if (path == '/api/v1/pos/favorites') {
        return okResponse(path, {
          'items': [
            for (var i = 0; i < 3; i++)
              {
                'id': 'fav-$i',
                'product_id': 'p-$i',
                'product_name': 'Favorite $i',
                'barcode': '60000000000$i',
                'price': '100',
                'quantity': '10',
              },
          ],
          'total': 3,
        });
      }
      return okResponse(path, _emptyBody);
    });
  }

  /// Signs in once at a comfortable size, then switches to [size].
  Future<ProviderContainer> pumpApp(
    WidgetTester tester,
    MockDio dio, {
    required Size size,
  }) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
          credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
          posCatalogMode(),
        ],
        child: const SupermarketPosApp(),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Admin'));
    await tester.pumpAndSettle();
    for (final d in ['1', '2', '3', '4']) {
      await tester.tap(find.text(d));
      await tester.pump();
    }
    await tester.tap(find.byKey(const Key('login-submit-button')));
    await tester.pumpAndSettle();
    expect(find.byType(AppNavRail), findsOneWidget, reason: 'login worked');

    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(
      tester.element(find.byType(MaterialApp)),
    );
  }

  Future<void> visit(
    WidgetTester tester,
    ProviderContainer container,
    String route,
  ) async {
    container.read(routerProvider).go(route);
    await tester.pumpAndSettle();
  }

  /// Root page gutter of a screen: the first Padding under it.
  EdgeInsets rootPadding(WidgetTester tester, Type screenType) {
    final padding = tester.widget<Padding>(
      find.descendant(of: find.byType(screenType), matching: find.byType(Padding)).first,
    );
    return padding.padding.resolve(TextDirection.ltr);
  }

  /// Distinct vertical centres of the four secondary cart actions: one row
  /// on a compact laptop, two rows on a spacious desktop.
  int actionRowCount(WidgetTester tester) {
    final ys = <int>{};
    for (final key in const [
      Key('pos-discount-button'),
      Key('pos-hold-button'),
      Key('pos-holds-button'),
      Key('pos-history-button'),
    ]) {
      ys.add(tester.getCenter(find.byKey(key)).dy.round());
    }
    return ys.length;
  }

  for (final compact in const [Size(1280, 720), Size(1366, 768)]) {
    final label = '${compact.width.toInt()}x${compact.height.toInt()}';
    testWidgets('compact rhythm applies at $label', (tester) async {
      final dio = MockDio();
      stubRequests(dio);
      final container = await pumpApp(tester, dio, size: compact);

      // Shell: an 8px-shorter app bar, not a scaled-down one.
      expect(tester.getSize(find.byType(AppBar)).height, 48);

      // Dashboard: 16px gutter (24 on a roomy desktop).
      await visit(tester, container, '/');
      expect(rootPadding(tester, DashboardScreen).left, 16);
      expect(rootPadding(tester, DashboardScreen).top, 16);

      // POS: merged action row + compact favorites strip, PAY still on
      // screen and tappable.
      await visit(tester, container, '/pos');
      expect(find.byKey(const Key('pos-favorites-row')), findsOneWidget);
      expect(
        tester.getSize(find.byKey(const Key('pos-favorites-row'))).height,
        56,
      );
      expect(actionRowCount(tester), 1,
          reason: 'secondary actions share ONE row on a compact window');
      expect(
        find.byKey(const Key('pos-pay-button')).hitTestable(),
        findsOneWidget,
      );
      expect(find.byKey(const Key('pos-search-field')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  for (final roomy in const [Size(1600, 900), Size(1920, 1080)]) {
    final label = '${roomy.width.toInt()}x${roomy.height.toInt()}';
    testWidgets('spacious rhythm is preserved at $label', (tester) async {
      final dio = MockDio();
      stubRequests(dio);
      final container = await pumpApp(tester, dio, size: roomy);

      expect(tester.getSize(find.byType(AppBar)).height, kToolbarHeight);

      await visit(tester, container, '/');
      expect(rootPadding(tester, DashboardScreen).left, 24);

      await visit(tester, container, '/pos');
      expect(
        tester.getSize(find.byKey(const Key('pos-favorites-row'))).height,
        72,
      );
      expect(actionRowCount(tester), 2,
          reason: 'the 2x2 action grid stays on a roomy desktop');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a live resize flips the rhythm both ways', (tester) async {
    final dio = MockDio();
    stubRequests(dio);
    final container = await pumpApp(
      tester,
      dio,
      size: const Size(1920, 1080),
    );

    await visit(tester, container, '/');
    expect(rootPadding(tester, DashboardScreen).left, 24);
    expect(tester.getSize(find.byType(AppBar)).height, kToolbarHeight);

    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    await tester.pumpAndSettle();
    expect(rootPadding(tester, DashboardScreen).left, 16);
    expect(tester.getSize(find.byType(AppBar)).height, 48);

    await visit(tester, container, '/pos');
    expect(actionRowCount(tester), 1);

    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(AppBar)).height, kToolbarHeight);
    expect(actionRowCount(tester), 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the compact threshold matches the shared rule', (tester) async {
    // 768 is compact, 800 is not: the threshold is a documented constant,
    // not a per-screen guess.
    expect(const Size(1366, 768).height < AppBreakpoints.compactHeight, isTrue);
    expect(const Size(1600, 900).height < AppBreakpoints.compactHeight,
        isFalse);
  });
}
