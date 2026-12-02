// Responsive target-resolution suite (KlickPOS Windows desktop).
//
// The application must be usable without clipped or overlapping UI at
// 1280x720, 1366x768, 1600x900 and 1920x1080 — and while the window is
// being resized, since not everyone runs maximized. This suite:
//
//   1. logs in once at a comfortable size, then resizes to each target
//      and visits every route (no RenderFlex overflow allowed);
//   2. opens the create/edit dialogs on the screens that own them and
//      asserts the dialog stays INSIDE the window and does not overflow;
//   3. resizes the live app down/up through the targets on the screens
//      that carry the densest chrome (POS, Dashboard, Products, Stock,
//      Settings) and re-checks overflow;
//   4. repeats the POS / Dashboard checks in English (LTR), because the
//      default locale is Arabic (RTL).
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/pos_catalog_mode.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/shell/app_nav_rail.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/main.dart';
import 'package:supermarket_pos/network/api_client.dart';
import 'package:supermarket_pos/router/app_router.dart';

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

/// Every scope the shell and the screens gate on — the worst case for
/// headers, toolbars and action clusters.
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

/// The four target resolutions from the acceptance brief.
const _targets = <String, Size>{
  '1280x720': Size(1280, 720),
  '1366x768': Size(1366, 768),
  '1600x900': Size(1600, 900),
  '1920x1080': Size(1920, 1080),
};

const _routes = [
  '/',
  '/pos',
  '/returns',
  '/expenses',
  '/clients',
  '/products',
  '/packs',
  '/promotions',
  '/stock',
  '/sales',
  '/debts',
  '/suppliers',
  '/purchases',
  '/facturation',
  '/invoice-clients',
  '/reports',
  '/zakat',
  '/users',
  '/devices',
  '/connected-devices',
  '/data-transfer',
  '/backup-restore',
  '/audit-log',
  '/settings',
  '/about',
  '/documentation',
];

/// Screen → the button that opens its primary create/edit dialog.
const _dialogTriggers = <String, String>{
  '/products': 'products-add-button',
  '/packs': 'packs-add-button',
  '/promotions': 'promotions-add',
  '/clients': 'clients-add-button',
  '/expenses': 'expenses-add',
  '/suppliers': 'suppliers-add-button',
  // Purchases offers ONE creation action (the catalogue-first bulk
  // invoice, labelled "new purchase"); the single-product form is no
  // longer surfaced on that toolbar.
  '/purchases': 'purchases-bulk-button',
  '/invoice-clients': 'invoice-clients-add-button',
  '/facturation': 'facturation-add-button',
};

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

  setUpAll(() {
    registerFallbackValue(<String, dynamic>{});
  });

  Response<dynamic> okResponse(String path, Object? data) =>
      Response<dynamic>(
        requestOptions: RequestOptions(path: path),
        data: data,
        statusCode: 200,
      );

  void stubRequests(MockDio dio) {
    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(BaseOptions());

    when(() => dio.post(any(), data: any(named: 'data'))).thenAnswer(
      (invocation) async {
        final path = invocation.positionalArguments.first as String;
        if (path == '/api/v1/auth/login') {
          return okResponse('/api/v1/auth/login', _loginBody());
        }
        return okResponse(path, {'message': 'ok'});
      },
    );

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
      return okResponse(path, _emptyBody);
    });
  }

  /// Logs in at a comfortable size (the PIN pad does not fit 720-tall
  /// windows comfortably), then switches to [size].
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

  void expectNoOverflow(WidgetTester tester, String where) {
    expect(
      tester.takeException(),
      isNull,
      reason: 'no RenderFlex overflow allowed on $where',
    );
  }

  /// The dialog surface must be fully inside the window — no part of it
  /// (title, body, action buttons) may extend past the client area.
  void expectDialogInsideWindow(WidgetTester tester, String where) {
    final surfaces = find.byWidgetPredicate(
      (w) => w is Dialog || w is AlertDialog || w is SimpleDialog,
    );
    expect(surfaces, findsWidgets, reason: '$where opened no dialog surface');
    final window = tester.view.physicalSize / tester.view.devicePixelRatio;
    for (var i = 0; i < surfaces.evaluate().length; i++) {
      final rect = tester.getRect(surfaces.at(i));
      expect(rect.left, greaterThanOrEqualTo(-0.5),
          reason: '$where: dialog starts left of the window');
      expect(rect.top, greaterThanOrEqualTo(-0.5),
          reason: '$where: dialog starts above the window');
      expect(rect.right, lessThanOrEqualTo(window.width + 0.5),
          reason: '$where: dialog runs past the right edge');
      expect(rect.bottom, lessThanOrEqualTo(window.height + 0.5),
          reason: '$where: dialog runs past the bottom edge');
    }
  }

  Future<void> closeTopDialog(WidgetTester tester) async {
    final cancel = find.widgetWithText(TextButton, 'إلغاء');
    final cancelEn = find.widgetWithText(TextButton, 'Cancel');
    if (cancel.evaluate().isNotEmpty) {
      await tester.tap(cancel.last);
    } else if (cancelEn.evaluate().isNotEmpty) {
      await tester.tap(cancelEn.last);
    } else {
      await tester.tapAt(const Offset(4, 4));
    }
    await tester.pumpAndSettle();
  }

  for (final target in _targets.entries) {
    testWidgets('every route fits ${target.key}', (tester) async {
      final dio = MockDio();
      stubRequests(dio);
      final container = await pumpApp(tester, dio, size: target.value);

      for (final route in _routes) {
        await visit(tester, container, route);
        expectNoOverflow(tester, '$route at ${target.key}');
      }
    });

    testWidgets('every main dialog stays inside the window at ${target.key}',
        (tester) async {
      final dio = MockDio();
      stubRequests(dio);
      final container = await pumpApp(tester, dio, size: target.value);

      for (final entry in _dialogTriggers.entries) {
        await visit(tester, container, entry.key);
        final trigger = find.byKey(Key(entry.value));
        expect(
          trigger,
          findsOneWidget,
          reason: '${entry.value} must exist on ${entry.key}',
        );
        await tester.tap(trigger);
        await tester.pumpAndSettle();

        final where = '${entry.key} dialog at ${target.key}';
        expectNoOverflow(tester, where);
        expectDialogInsideWindow(tester, where);

        await closeTopDialog(tester);
        expectNoOverflow(tester, 'after closing $where');
      }
    });

    // The till is the screen a cashier lives on: search, cart and the PAY
    // button must all be on screen and tappable at this resolution — not
    // merely rendered somewhere below the fold.
    testWidgets('POS keeps search, cart and PAY usable at ${target.key}',
        (tester) async {
      final dio = MockDio();
      stubRequests(dio);
      final container = await pumpApp(tester, dio, size: target.value);

      await visit(tester, container, '/pos');
      expectNoOverflow(tester, 'POS at ${target.key}');

      for (final key in const [
        'pos-search-field',
        'pos-cart-panel',
        'pos-totals-panel',
        'pos-pay-button',
      ]) {
        final finder = find.byKey(Key(key));
        expect(finder, findsOneWidget, reason: '$key must exist at ${target.key}');

        final rect = tester.getRect(finder);
        final window = target.value;
        expect(rect.left, greaterThanOrEqualTo(-0.5), reason: '$key clipped left');
        expect(rect.top, greaterThanOrEqualTo(-0.5), reason: '$key clipped top');
        expect(rect.right, lessThanOrEqualTo(window.width + 0.5),
            reason: '$key runs past the right edge');
        expect(rect.bottom, lessThanOrEqualTo(window.height + 0.5),
            reason: '$key runs past the bottom edge');
        expect(rect.width, greaterThan(0), reason: '$key has no width');
        expect(rect.height, greaterThan(0), reason: '$key has no height');
      }

      // PAY is genuinely reachable (not covered by an overlay).
      expect(
        find.byKey(const Key('pos-pay-button')).hitTestable(),
        findsOneWidget,
        reason: 'PAY must be tappable at ${target.key}',
      );
      expectNoOverflow(tester, 'POS controls at ${target.key}');
    });
  }

  testWidgets('live resize through every target stays clean', (tester) async {
    final dio = MockDio();
    stubRequests(dio);
    final container = await pumpApp(
      tester,
      dio,
      size: const Size(1920, 1080),
    );

    const denseRoutes = ['/pos', '/', '/products', '/stock', '/settings'];
    for (final step in const ['1600x900', '1366x768', '1280x720']) {
      tester.view.physicalSize = _targets[step]!;
      tester.view.devicePixelRatio = 1.0;
      await tester.pumpAndSettle();
      for (final route in denseRoutes) {
        await visit(tester, container, route);
        expectNoOverflow(tester, '$route while resizing to $step');
      }
    }

    // Grow back up (restore / maximize) — the same screens must still fit.
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    await tester.pumpAndSettle();
    for (final route in denseRoutes) {
      await visit(tester, container, route);
      expectNoOverflow(tester, '$route after restoring to 1920x1080');
    }
  });

  testWidgets('English (LTR) matches Arabic (RTL) at 1366x768',
      (tester) async {
    final dio = MockDio();
    stubRequests(dio);
    final container = await pumpApp(
      tester,
      dio,
      size: const Size(1366, 768),
    );

    for (final route in const ['/', '/pos', '/products', '/stock']) {
      await visit(tester, container, route);
      expectNoOverflow(tester, '$route in Arabic');
    }

    container.read(localeProvider.notifier).setLocale(AppLocale.en);
    await tester.pumpAndSettle();
    expectNoOverflow(tester, 'locale switch (still on /stock)');
    for (final route in const ['/', '/pos', '/products', '/stock']) {
      await visit(tester, container, route);
      expectNoOverflow(tester, '$route in English');
    }
  });
}
