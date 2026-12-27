// Sale History → receipt detail: Left/Right Arrow walk the saved receipts,
// exactly as they do from the POS Tab shortcut.
//
// Both entry points share ONE viewer (`ReceiptViewerDialog`) over the ONE
// history query (`GET /api/v1/sales`, newest first). These cases prove the
// history position is honoured (selected row, its page), that the boundaries
// hold, that page crossing still works when the receipt was opened from
// History, and that the list, the receipt actions and the POS keys (F8) are
// untouched.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supermarket_pos/core/barcode_scanner.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_models.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/pos/pos_screen.dart';
import 'package:supermarket_pos/features/settings/pos_settings_provider.dart';
import 'package:supermarket_pos/features/settings/scan_settings_provider.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/main.dart';
import 'package:supermarket_pos/network/api_client.dart';

class MockDio extends Mock implements Dio {}

class FakeCredentialStorage extends SecureCredentialStorage {
  String? _token;

  @override
  Future<bool> hasToken() async => _token != null && _token!.isNotEmpty;

  @override
  Future<String?> readToken() async => _token;

  @override
  Future<void> clearAll() async => _token = null;

  @override
  Future<void> saveToken(String token) async => _token = token;

  @override
  Future<void> saveUserId(String userId) async {}

  @override
  Future<void> saveUserName(String name) async {}

  @override
  Future<void> saveUserRoles(List<String> roles) async {}

  @override
  Future<void> saveUserPermissions(List<String> permissions) async {}

  @override
  Future<List<String>> readUserRoles() async => const [];

  @override
  Future<List<String>> readUserPermissions() async => const [];
}

const _salesPath = '/api/v1/sales';

const _scopes = <String>[
  'pos_sale',
  'pos_discount',
  'pos_credit_sale',
  'product_view',
  'customer_view',
];

AuthUser _user() => const AuthUser(
      id: '00000000-0000-0000-0000-0000000000b1',
      fullName: 'Cashier',
      isActive: true,
      roles: ['cashier'],
      permissions: _scopes,
    );

Response<dynamic> _ok(String path, Object? data) => Response<dynamic>(
      requestOptions: RequestOptions(path: path),
      data: data,
      statusCode: 200,
    );

Map<String, dynamic> _listItem(String id) => <String, dynamic>{
      'id': id,
      'invoice_number': 'INV-$id',
      'total': '100.00',
      'paid': '100.00',
      'payment_method': 'cash',
      'status': 'completed',
      'sale_date': '2026-09-24T10:00:00',
      'customer_id': null,
      'lines': <Map<String, dynamic>>[],
    };

Map<String, dynamic> _detail(String id) => <String, dynamic>{
      'id': id,
      'invoice_number': 'INV-$id',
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
      'lines': [
        {
          'id': 'line-1',
          'product_id': '00000000-0000-0000-0000-0000000000a1',
          'variant_id': null,
          'product_name': 'Bread',
          'product_sku': null,
          'product_barcode': '111',
          'product_unit': 'piece',
          'unit_price': '100.00',
          'unit_cost': '50.00',
          'quantity': '1',
          'line_discount': '0',
          'line_total': '100.00',
        },
      ],
      'payments': [
        {'id': 'pay-1', 'method': 'cash', 'amount': '100.00'},
      ],
      'idempotent_replay': false,
    };

/// One paginated sale history. [pages] holds the invoice ids per page
/// (page 1 = newest, the backend's ordering); every `/api/v1/sales` request
/// records its page number in [requestedPages].
MockDio _mockHistory({
  List<List<String>> pages = const [],
  required List<int> requestedPages,
  int pageSize = 50,
}) {
  final dio = MockDio();
  when(() => dio.interceptors).thenReturn(Interceptors());
  when(() => dio.options).thenReturn(BaseOptions());
  final total = pages.fold<int>(0, (sum, page) => sum + page.length);

  Future<Response<dynamic>> answer(Invocation invocation) async {
    final path = invocation.positionalArguments.first as String;
    final query =
        invocation.namedArguments[#queryParameters] as Map<String, dynamic>? ??
            const <String, dynamic>{};
    if (path == _salesPath) {
      final page = query['page'] as int? ?? 1;
      requestedPages.add(page);
      final ids = page >= 1 && page <= pages.length
          ? pages[page - 1]
          : const <String>[];
      return _ok(path, <String, dynamic>{
        'items': [for (final id in ids) _listItem(id)],
        'total': total,
        'page': page,
        'page_size': pageSize,
      });
    }
    if (path.startsWith('$_salesPath/')) {
      return _ok(path, _detail(path.substring(_salesPath.length + 1)));
    }
    return _ok(path, <String, dynamic>{'items': <dynamic>[], 'total': 0});
  }

  when(
    () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
  ).thenAnswer(answer);
  when(() => dio.get(any())).thenAnswer(answer);
  return dio;
}

Future<void> _pumpPos(WidgetTester tester, MockDio dio) async {
  SharedPreferences.setMockInitialValues(<String, Object>{
    PosSettingsNotifier.quickSaleWithSpaceKey: false,
  });
  final prefs = await SharedPreferences.getInstance();
  tester.view.physicalSize = const Size(1366, 768);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
        credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
        currentUserProvider.overrideWithValue(_user()),
        localeProvider.overrideWith((ref) => LocaleNotifier()..setLocale(AppLocale.en)),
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
}

Future<void> _press(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
  await tester.pumpAndSettle();
}

/// F11 → the Sale History list.
Future<void> _openHistory(WidgetTester tester) async {
  await _press(tester, LogicalKeyboardKey.f11);
  expect(find.byKey(const Key('sale-history-dialog')), findsOneWidget);
}

/// Taps one history row and waits for the receipt detail.
Future<void> _tapRow(WidgetTester tester, String id) async {
  await tester.tap(find.byKey(Key('sale-row-$id')));
  await tester.pumpAndSettle();
  expect(find.byKey(const Key('sale-detail-dialog')), findsOneWidget);
}

String? _invoice(WidgetTester tester) => tester
    .widget<Text>(find.byKey(const Key('sale-detail-invoice')))
    .data;

bool _enabled(WidgetTester tester, String key) =>
    tester.widget<IconButton>(find.byKey(Key(key))).onPressed != null;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    BarcodeScannerGateway.instance.resetForTest();
  });

  group('a receipt opened from History', () {
    testWidgets('the latest one walks older and newer', (tester) async {
      final pages = <int>[];
      final dio = _mockHistory(
        pages: [
          ['s3', 's2', 's1'],
        ],
        requestedPages: pages,
        pageSize: 3,
      );
      await _pumpPos(tester, dio);
      await _openHistory(tester);

      await _tapRow(tester, 's3');

      expect(_invoice(tester), 'INV-s3');
      // The newest receipt: no newer one.
      expect(_enabled(tester, 'sale-nav-newer'), isFalse);
      expect(_enabled(tester, 'sale-nav-older'), isTrue);

      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_invoice(tester), 'INV-s2');

      await _press(tester, LogicalKeyboardKey.arrowRight);
      expect(_invoice(tester), 'INV-s3');
      // The viewer reused the list's page: no extra history query.
      expect(pages, <int>[1]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a middle one walks to older and newer receipts',
        (tester) async {
      final pages = <int>[];
      final dio = _mockHistory(
        pages: [
          ['s4', 's3', 's2', 's1'],
        ],
        requestedPages: pages,
        pageSize: 4,
      );
      await _pumpPos(tester, dio);
      await _openHistory(tester);

      await _tapRow(tester, 's3');
      expect(_invoice(tester), 'INV-s3');
      expect(_enabled(tester, 'sale-nav-older'), isTrue);
      expect(_enabled(tester, 'sale-nav-newer'), isTrue);

      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_invoice(tester), 'INV-s2');

      await _press(tester, LogicalKeyboardKey.arrowRight);
      expect(_invoice(tester), 'INV-s3');

      await _press(tester, LogicalKeyboardKey.arrowRight);
      expect(_invoice(tester), 'INV-s4');
      expect(pages, <int>[1]);
    });

    testWidgets('the oldest one disables the older direction',
        (tester) async {
      final pages = <int>[];
      final dio = _mockHistory(
        pages: [
          ['s3', 's2', 's1'],
        ],
        requestedPages: pages,
        pageSize: 3,
      );
      await _pumpPos(tester, dio);
      await _openHistory(tester);

      await _tapRow(tester, 's1');

      expect(_invoice(tester), 'INV-s1');
      expect(_enabled(tester, 'sale-nav-older'), isFalse);
      expect(_enabled(tester, 'sale-nav-newer'), isTrue);

      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_invoice(tester), 'INV-s1');
      // A boundary press never fetches another page.
      expect(pages, <int>[1]);
    });

    testWidgets('pagination continues across page boundaries', (tester) async {
      final pages = <int>[];
      final dio = _mockHistory(
        pages: [
          ['s5', 's4'],
          ['s3', 's2'],
          ['s1'],
        ],
        requestedPages: pages,
        pageSize: 2,
      );
      await _pumpPos(tester, dio);
      await _openHistory(tester);

      // Last row of page 1: older navigation must fetch page 2.
      await _tapRow(tester, 's4');
      expect(_invoice(tester), 'INV-s4');
      expect(pages, <int>[1]);

      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_invoice(tester), 'INV-s3');
      expect(pages, <int>[1, 2]);

      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_invoice(tester), 'INV-s2');

      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_invoice(tester), 'INV-s1');
      expect(pages, <int>[1, 2, 3]);
      expect(_enabled(tester, 'sale-nav-older'), isFalse);

      // Back up: page 2 is re-read and its LAST row is the newer receipt.
      await _press(tester, LogicalKeyboardKey.arrowRight);
      expect(_invoice(tester), 'INV-s2');
      expect(find.byKey(const Key('sale-detail-dialog')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('closing it restores the history list and the POS keys',
        (tester) async {
      final dio = _mockHistory(
        pages: [
          ['s3', 's2'],
        ],
        requestedPages: <int>[],
        pageSize: 2,
      );
      await _pumpPos(tester, dio);
      await _openHistory(tester);
      await _tapRow(tester, 's3');

      await tester.tap(find.byKey(const Key('sale-detail-close')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);
      expect(find.byKey(const Key('sale-history-dialog')), findsOneWidget);
      expect(find.byKey(const Key('sale-row-s3')), findsOneWidget);
      expect(find.byKey(const Key('sale-row-s2')), findsOneWidget);

      // The list still opens another receipt, arrows included.
      await _tapRow(tester, 's2');
      expect(_invoice(tester), 'INV-s2');
      expect(find.byKey(const Key('sale-nav-older')), findsOneWidget);

      await tester.tap(find.byKey(const Key('sale-detail-close')));
      await tester.pumpAndSettle();
      // Close the list itself, then the POS keys are back.
      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('sale-history-dialog')),
          matching: find.text(AppStrings.t('cancel', 'en')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sale-history-dialog')), findsNothing);

      await _press(tester, LogicalKeyboardKey.f8);
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.text(AppStrings.t('cart_empty', 'en')),
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);
    });
  });

  group('the POS Ctrl+N receipt shortcut', () {
    testWidgets('Ctrl+N opens the latest receipt with arrows',
        (tester) async {
      final pages = <int>[];
      final dio = _mockHistory(
        pages: [
          ['s3', 's2', 's1'],
        ],
        requestedPages: pages,
        pageSize: 3,
      );
      await _pumpPos(tester, dio);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('sale-detail-dialog')), findsOneWidget);
      expect(_invoice(tester), 'INV-s3');
      expect(pages, <int>[1]);

      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_invoice(tester), 'INV-s2');

      await _press(tester, LogicalKeyboardKey.arrowRight);
      expect(_invoice(tester), 'INV-s3');
      expect(tester.takeException(), isNull);
    });
  });
}
