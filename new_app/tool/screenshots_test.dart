// Visual verification harness (NOT part of the default `flutter test` run:
// it lives outside test/ and writes PNGs into build/screenshots/).
//
// Run with:
//   flutter test tool/screenshots_test.dart --update-goldens
//
// It boots the real app shell with the bundled IBM Plex Sans Arabic font,
// signs in against a mocked API, and renders the five screens named in the
// responsive brief at 1280x720, 1366x768 and 1920x1080 — the compact
// laptop layouts beside the large desktop one, same data, same locale.
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/pos/pos_models.dart';
import 'package:supermarket_pos/features/pos/pos_providers.dart';
import 'package:supermarket_pos/features/shell/app_nav_rail.dart';
import 'package:supermarket_pos/main.dart';
import 'package:supermarket_pos/network/api_client.dart';
import 'package:supermarket_pos/router/app_router.dart';

import '../test/helpers/pos_catalog_mode.dart';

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

const _scopes = [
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
              for (final s in _scopes)
                {'id': 'p-$s', 'scope': s, 'description': null},
            ],
          },
        ],
      },
    };

Map<String, dynamic> _product(int i) => {
      'id': 'p-$i',
      'name': ['Bread', 'Milk 1L', 'Coffee 250g', 'Rice 5kg', 'Olive Oil']
          [i % 5],
      'barcode': '61300000000$i',
      'unit': 'piece',
      'price': '${120 + i * 15}.00',
      'cost': '${80 + i * 10}.00',
      'quantity': '${20 + i * 3}',
      'low_stock_threshold': '5',
      'vat_rate': 0,
      'category_name': ['Bakery', 'Dairy', 'Grocery'][i % 3],
    };

const _emptyBody = {
  'items': <Map<String, dynamic>>[],
  'total': 0,
  'page': 1,
  'page_size': 25,
  'pages': 1,
};

Future<void> _loadFonts() async {
  for (final weight in const ['Regular', 'Bold']) {
    final bytes =
        await File('assets/fonts/IBMPlexSansArabic-$weight.ttf').readAsBytes();
    final loader = FontLoader('IBMPlexSansArabic')
      ..addFont(Future.value(ByteData.sublistView(bytes)));
    await loader.load();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    registerFallbackValue(<String, dynamic>{});
    await _loadFonts();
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
    when(
      () => dio.post(any(), data: any(named: 'data')),
    ).thenAnswer((invocation) async {
      final path = invocation.positionalArguments.first as String;
      if (path == '/api/v1/auth/login') return okResponse(path, _loginBody());
      return okResponse(path, {'message': 'ok'});
    });
    when(
      () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
    ).thenAnswer((invocation) async {
      final path = invocation.positionalArguments.first as String;
      if (path.startsWith('/api/v1/products')) {
        return okResponse(path, {
          'items': [for (var i = 0; i < 8; i++) _product(i)],
          'total': 8,
          'page': 1,
          'page_size': 25,
          'pages': 1,
        });
      }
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
      if (path == '/api/v1/pos/favorites') {
        return okResponse(path, {
          'items': [
            for (var i = 0; i < 5; i++)
              {
                'id': 'fav-$i',
                'product_id': 'p-$i',
                'product_name': ['Bread', 'Milk 1L', 'Coffee 250g'][i % 3],
                'barcode': '61300000000$i',
                'price': '${120 + i * 15}.00',
                'quantity': '20',
              },
          ],
          'total': 5,
        });
      }
      if (path.startsWith('/api/v1/products')) {
        return okResponse(path, {
          'items': [for (var i = 0; i < 8; i++) _product(i)],
          'total': 8,
          'page': 1,
          'page_size': 25,
          'pages': 1,
        });
      }
      return okResponse(path, _emptyBody);
    });
  }

  Future<ProviderContainer> pumpApp(
    WidgetTester tester,
    MockDio dio, {
    required Size size,
  }) async {
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues(<String, Object>{});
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
    expect(find.byType(AppNavRail), findsOneWidget);
    expect(tester.takeException(), isNull);

    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(
      tester.element(find.byType(MaterialApp)),
    );
  }

  const targets = <String, Size>{
    '1280x720': Size(1280, 720),
    '1366x768': Size(1366, 768),
    '1920x1080': Size(1920, 1080),
  };

  for (final target in targets.entries) {
    testWidgets('screens at ${target.key}', (tester) async {
      final dio = MockDio();
      stubRequests(dio);
      final container = await pumpApp(tester, dio, size: target.value);

      // A representative cart, so the POS capture shows real rows.
      if (target.key == '1280x720' || target.key == '1366x768' ||
          target.key == '1920x1080') {
        final cart = container.read(posCartProvider.notifier);
        for (var i = 0; i < 4; i++) {
          cart.addLine(
            CartLine(
              productId: 'p-$i',
              name: ['Bread', 'Milk 1L', 'Coffee 250g', 'Rice 5kg'][i],
              quantity: '${i + 1}',
              unitPrice: '${120 + i * 15}.00',
            ),
          );
        }
        await tester.pump();
      }

      for (final entry in const {
        'pos': '/pos',
        'dashboard': '/',
        'products': '/products',
        'stock': '/stock',
        'settings': '/settings',
      }.entries) {
        container.read(routerProvider).go(entry.value);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull,
            reason: '${entry.key} at ${target.key}');
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            '../build/screenshots/${entry.key}_${target.key}.png',
          ),
        );
      }
    });
  }
}
