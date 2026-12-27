// POS keyboard shortcut remap: Tab = Select Product, Ctrl+N = Last Receipt.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supermarket_pos/core/barcode_scanner.dart';
import 'package:supermarket_pos/features/auth/auth_models.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/pos/pos_providers.dart';
import 'package:supermarket_pos/features/pos/pos_screen.dart';
import 'package:supermarket_pos/features/settings/pos_settings_provider.dart';
import 'package:supermarket_pos/features/settings/scan_settings_provider.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/main.dart';
import 'package:supermarket_pos/network/api_client.dart';

import '../helpers/wedge_scanner.dart';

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
  'pos_discount',
  'product_view',
  'customer_view',
];
const _barcode = '1111111111116';

AuthUser _user() => const AuthUser(
      id: '00000000-0000-0000-0000-0000000000b1',
      fullName: 'Cashier',
      isActive: true,
      roles: ['cashier'],
      permissions: _scopes,
    );

Map<String, dynamic> _product() => <String, dynamic>{
      'id': 'p1',
      'name': 'Bread',
      'barcode': _barcode,
      'sku': null,
      'description': null,
      'unit': 'piece',
      'price': '10.0',
      'cost': '5',
      'avg_cost': '5',
      'quantity': '20',
      'low_stock_threshold': '5',
      'allow_negative_stock': false,
      'category_id': null,
      'category_name': null,
      'image_path': null,
      'is_archived': false,
    };

Map<String, dynamic> _saleDetail() => <String, dynamic>{
      'id': 's3',
      'invoice_number': 'INV-s3',
      'client_request_id': null,
      'customer_id': null,
      'status': 'completed',
      'subtotal': '100.00',
      'discount': '0',
      'total': '100.00',
      'paid': '100.00',
      'change': '0',
      'debt': '0',
      'payment_method': 'cash',
      'device_id': 'dev-1',
      'note': null,
      'sale_date': '2026-09-24T10:00:00',
      'lines': <Map<String, dynamic>>[],
      'payments': <Map<String, dynamic>>[],
      'idempotent_replay': false,
    };

void _stubBackend(MockDio dio) {
  Object? bodyFor(String path, Map<String, dynamic> query) {
    if (path == '/api/v1/sales') {
      return <String, dynamic>{
        'items': [
          {
            'id': 's3',
            'invoice_number': 'INV-s3',
            'total': '100.00',
            'paid': '100.00',
            'payment_method': 'cash',
            'status': 'completed',
            'sale_date': '2026-09-24T10:00:00',
            'customer_id': null,
            'lines': <Map<String, dynamic>>[],
          },
        ],
        'total': 1,
        'page': 1,
        'page_size': 50,
        'pages': 1,
      };
    }
    if (path.startsWith('/api/v1/sales/')) return _saleDetail();
    if (path == '/api/v1/products/barcode-lookup') {
      final code = query['barcode'];
      if (code == _barcode) {
        return <String, dynamic>{
          'found': true,
          'kind': 'product',
          'product_id': 'p1',
          'product_name': 'Bread',
          'product_price': '10.0',
          'product_quantity': '20',
          'product_unit': 'piece',
          'variant_id': null,
          'selling_unit_id': null,
          'is_archived': false,
        };
      }
      return <String, dynamic>{'found': false};
    }
    if (path == '/api/v1/products/p1') return _product();
    if (path == '/api/v1/products') {
      return <String, dynamic>{
        'items': [_product()],
        'total': 1,
        'page': 1,
        'page_size': 100,
        'pages': 1,
      };
    }
    return <String, dynamic>{'items': <dynamic>[], 'total': 0};
  }

  when(() => dio.interceptors).thenReturn(Interceptors());
  when(() => dio.options).thenReturn(BaseOptions());
  when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
      .thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String? ?? '';
    final query = Map<String, dynamic>.from(
      (invocation.namedArguments[#queryParameters] as Map?) ?? const {},
    );
    return Response<dynamic>(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: bodyFor(path, query),
    );
  });
  when(() => dio.get(any())).thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String? ?? '';
    return Response<dynamic>(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: bodyFor(path, const {}),
    );
  });
  when(() => dio.post(any(), data: any(named: 'data'))).thenAnswer(
    (invocation) async => Response<dynamic>(
      requestOptions: RequestOptions(
        path: invocation.positionalArguments.first as String? ?? '',
      ),
      statusCode: 200,
      data: <String, dynamic>{},
    ),
  );
}

Future<ProviderContainer> _pumpPos(WidgetTester tester) async {
  SharedPreferences.setMockInitialValues(<String, Object>{
    PosSettingsNotifier.quickSaleWithSpaceKey: false,
  });
  final prefs = await SharedPreferences.getInstance();
  tester.view.physicalSize = const Size(1366, 768);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final dio = MockDio();
  _stubBackend(dio);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
        credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
        currentUserProvider.overrideWithValue(_user()),
        localeProvider.overrideWith((ref) => LocaleNotifier()),
        scanSettingsProvider.overrideWith((ref) => ScanSettingsNotifier(prefs)),
        posSettingsProvider.overrideWith((ref) => PosSettingsNotifier(prefs)),
      ],
      child: MaterialApp(
        locale: const Locale('en'),
        supportedLocales: appSupportedLocales,
        localizationsDelegates: appLocalizationsDelegates,
        home: const Scaffold(body: PosScreen()),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 100));
  return ProviderScope.containerOf(
    tester.element(find.byKey(const Key('pos-screen'))),
    listen: false,
  );
}

Future<void> _pressTab(WidgetTester tester) async {
  await tester.sendKeyEvent(LogicalKeyboardKey.tab);
  await tester.pumpAndSettle();
}

Future<void> _pressCtrlN(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    BarcodeScannerGateway.instance.resetForTest();
  });

  group('shortcut remap', () {
    testWidgets('Tab opens Select Product in the POS context', (tester) async {
      await _pumpPos(tester);

      await _pressTab(tester);

      expect(find.byKey(const Key('product-picker-dialog')), findsOneWidget);
      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Ctrl+N opens Last Receipt', (tester) async {
      await _pumpPos(tester);

      await _pressCtrlN(tester);

      expect(find.byKey(const Key('sale-detail-dialog')), findsOneWidget);
      expect(find.byKey(const Key('product-picker-dialog')), findsNothing);
      expect(
        tester.widget<Text>(find.byKey(const Key('sale-detail-invoice'))).data,
        'INV-s3',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('Tab no longer opens Last Receipt', (tester) async {
      await _pumpPos(tester);

      await _pressTab(tester);

      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);
      expect(find.byKey(const Key('receipt-viewer-status')), findsNothing);
    });

    testWidgets('Ctrl+N no longer opens Select Product', (tester) async {
      await _pumpPos(tester);

      await _pressCtrlN(tester);

      expect(find.byKey(const Key('product-picker-dialog')), findsNothing);
    });
  });

  group('focus safety', () {
    testWidgets('Tab in a text input keeps normal focus behavior',
        (tester) async {
      await _pumpPos(tester);
      await tester.tap(find.byKey(const Key('pos-search-field')));
      await tester.enterText(
        find.byKey(const Key('pos-search-field')),
        'bread',
      );
      await tester.pump();

      await _pressTab(tester);

      expect(find.byKey(const Key('product-picker-dialog')), findsNothing);
      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('pos-search-field')))
            .controller!
            .text,
        'bread',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('Tab inside a dialog keeps expected dialog focus behavior',
        (tester) async {
      await _pumpPos(tester);
      await _pressTab(tester);
      expect(find.byKey(const Key('product-picker-dialog')), findsOneWidget);

      await _pressTab(tester);
      await _pressTab(tester);

      expect(find.byKey(const Key('product-picker-dialog')), findsOneWidget);
      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('scanner and single activation', () {
    testWidgets('barcode scanning still adds a product', (tester) async {
      final container = await _pumpPos(tester);

      await sendWedgeScan(tester, _barcode);
      await tester.pumpAndSettle();

      final cart = container.read(posCartProvider);
      expect(cart.lines, hasLength(1));
      expect(cart.lines.single.productId, 'p1');
      expect(tester.takeException(), isNull);
    });

    testWidgets('one press triggers exactly one action', (tester) async {
      await _pumpPos(tester);

      await _pressTab(tester);
      expect(find.byKey(const Key('product-picker-dialog')), findsOneWidget);
      await tester.tap(find.byKey(const Key('product-picker-cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('product-picker-dialog')), findsNothing);

      await _pressCtrlN(tester);
      expect(find.byKey(const Key('sale-detail-dialog')), findsOneWidget);
    });
  });
}
