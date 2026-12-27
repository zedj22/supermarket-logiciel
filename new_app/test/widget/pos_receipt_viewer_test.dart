// Tab = receipt viewer on the POS screen (latest saved receipt, then
// Left/Right Arrow walk older/newer receipts through the EXISTING sale
// history query and the EXISTING sale detail viewer).
//
// The cases below cover the whole contract: the key opens the newest saved
// sale, it never takes Tab away from a text field or a barcode scan, the
// arrows respect both boundaries, pagination works in both directions, and
// every other POS key (F8, F11) behaves exactly as before.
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

/// Mock for one paginated sale history.
///
/// [pages] holds the invoice ids of each page (page 1 = newest, the backend's
/// own ordering). Every `/api/v1/sales` request appends its page number to
/// [requestedPages] so a test can prove which pages were actually fetched.
MockDio _mockHistory({
  List<List<String>> pages = const [],
  required List<int> requestedPages,
  int pageSize = 50,
  bool listFails = false,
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
      if (listFails) {
        throw DioException(
          requestOptions: RequestOptions(path: path),
          type: DioExceptionType.badResponse,
          response: Response<dynamic>(
            requestOptions: RequestOptions(path: path),
            statusCode: 500,
            data: <String, dynamic>{
              'error': <String, dynamic>{
                'code': 'INTERNAL',
                'message': 'boom',
              },
            },
          ),
        );
      }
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

Future<void> _pumpPos(
  WidgetTester tester,
  MockDio dio, {
  AppLocale locale = AppLocale.en,
  bool catalog = false,
}) async {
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
        localeProvider.overrideWith((ref) => LocaleNotifier()..setLocale(locale)),
        scanSettingsProvider.overrideWith((ref) => ScanSettingsNotifier(prefs)),
        posSettingsProvider.overrideWith((ref) {
          final notifier = PosSettingsNotifier(prefs);
          if (catalog) notifier.setShowPosProductList(true);
          return notifier;
        }),
      ],
      child: MaterialApp(
        locale: Locale(locale.name),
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

Future<void> _pressCtrlN(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
  await tester.pumpAndSettle();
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

  group('Ctrl+N opens the latest receipt', () {
    testWidgets('Ctrl+N opens the newest saved sale', (tester) async {
      final pages = <int>[];
      final dio = _mockHistory(
        pages: [
          ['s3', 's2', 's1'],
        ],
        requestedPages: pages,
        pageSize: 3,
      );
      await _pumpPos(tester, dio);
      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);

      await _pressCtrlN(tester);

      expect(find.byKey(const Key('sale-detail-dialog')), findsOneWidget);
      expect(_invoice(tester), 'INV-s3');
      // Page 1 only: the newest receipt is the first row of the first page.
      expect(pages, <int>[1]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('empty history shows the empty message, not a receipt',
        (tester) async {
      final dio = _mockHistory(pages: const [], requestedPages: <int>[]);
      await _pumpPos(tester, dio);

      await _pressCtrlN(tester);

      expect(find.byKey(const Key('receipt-viewer-status')), findsOneWidget);
      expect(
        find.text(AppStrings.t('no_sales', 'en')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);
    });

    testWidgets('a failing history query shows an error, not a receipt',
        (tester) async {
      final dio = _mockHistory(
        pages: [
          ['s3'],
        ],
        requestedPages: <int>[],
        listFails: true,
      );
      await _pumpPos(tester, dio);

      await _pressCtrlN(tester);

      expect(find.byKey(const Key('receipt-viewer-status')), findsOneWidget);
      expect(find.byKey(const Key('receipt-viewer-message')), findsOneWidget);
      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);
    });
  });

  group('Tab keeps its normal meaning while typing', () {
    testWidgets('barcode field with a scanned code keeps Tab', (tester) async {
      final dio = _mockHistory(
        pages: [
          ['s3', 's2'],
        ],
        requestedPages: <int>[],
        pageSize: 2,
      );
      await _pumpPos(tester, dio);

      await tester.tap(find.byKey(const Key('pos-search-field')));
      await tester.pump();
      await tester.enterText(
        find.byKey(const Key('pos-search-field')),
        '5901234123457',
      );
      await tester.pump();

      await _press(tester, LogicalKeyboardKey.tab);

      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);
      expect(find.byKey(const Key('receipt-viewer-status')), findsNothing);
      expect(find.byKey(const Key('product-picker-dialog')), findsNothing);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('pos-search-field')))
            .controller!
            .text,
        '5901234123457',
      );
    });

    testWidgets('product search query keeps Tab', (tester) async {
      final dio = _mockHistory(
        pages: [
          ['s3', 's2'],
        ],
        requestedPages: <int>[],
        pageSize: 2,
      );
      await _pumpPos(tester, dio, catalog: true);

      await tester.tap(find.byKey(const Key('pos-search-field')));
      await tester.enterText(find.byKey(const Key('pos-search-field')), 'bread');
      await tester.pump();

      await _press(tester, LogicalKeyboardKey.tab);

      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);
      expect(find.byKey(const Key('receipt-viewer-status')), findsNothing);
      expect(find.byKey(const Key('product-picker-dialog')), findsNothing);
    });

    testWidgets('Shift+Tab never opens the viewer', (tester) async {
      final dio = _mockHistory(
        pages: [
          ['s3'],
        ],
        requestedPages: <int>[],
      );
      await _pumpPos(tester, dio);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);
    });
  });

  group('Left / Right arrows walk the receipts', () {
    testWidgets('Left Arrow opens the previous (older) receipt',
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
      await _pressCtrlN(tester);
      expect(_invoice(tester), 'INV-s3');

      await _press(tester, LogicalKeyboardKey.arrowLeft);

      expect(find.byKey(const Key('sale-detail-dialog')), findsOneWidget);
      expect(_invoice(tester), 'INV-s2');
      expect(pages, <int>[1]);
    });

    testWidgets('Right Arrow opens the next (newer) receipt', (tester) async {
      final dio = _mockHistory(
        pages: [
          ['s3', 's2', 's1'],
        ],
        requestedPages: <int>[],
        pageSize: 3,
      );
      await _pumpPos(tester, dio);
      await _pressCtrlN(tester);
      await _press(tester, LogicalKeyboardKey.arrowLeft);
      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_invoice(tester), 'INV-s1');

      await _press(tester, LogicalKeyboardKey.arrowRight);

      expect(_invoice(tester), 'INV-s2');
    });

    testWidgets('navigation stops at the newest receipt', (tester) async {
      final dio = _mockHistory(
        pages: [
          ['s3', 's2', 's1'],
        ],
        requestedPages: <int>[],
        pageSize: 3,
      );
      await _pumpPos(tester, dio);
      await _pressCtrlN(tester);

      expect(_enabled(tester, 'sale-nav-newer'), isFalse);
      await _press(tester, LogicalKeyboardKey.arrowRight);
      expect(_invoice(tester), 'INV-s3');
      expect(find.byKey(const Key('sale-detail-dialog')), findsOneWidget);

      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_enabled(tester, 'sale-nav-newer'), isTrue);
    });

    testWidgets('navigation stops at the oldest receipt', (tester) async {
      final pages = <int>[];
      final dio = _mockHistory(
        pages: [
          ['s3', 's2', 's1'],
        ],
        requestedPages: pages,
        pageSize: 3,
      );
      await _pumpPos(tester, dio);
      await _pressCtrlN(tester);
      await _press(tester, LogicalKeyboardKey.arrowLeft);
      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_invoice(tester), 'INV-s1');
      expect(_enabled(tester, 'sale-nav-older'), isFalse);

      await _press(tester, LogicalKeyboardKey.arrowLeft);

      expect(_invoice(tester), 'INV-s1');
      // A boundary press never fetches another page.
      expect(pages, <int>[1]);
    });

    testWidgets('navigation crosses page boundaries in both directions',
        (tester) async {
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
      await _pressCtrlN(tester);
      expect(_invoice(tester), 'INV-s5');

      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_invoice(tester), 'INV-s4');

      // End of page 1 → the next page is fetched, newest row of it shown.
      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_invoice(tester), 'INV-s3');
      expect(pages, <int>[1, 2]);

      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_invoice(tester), 'INV-s2');

      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_invoice(tester), 'INV-s1');
      expect(pages, <int>[1, 2, 3]);
      expect(_enabled(tester, 'sale-nav-older'), isFalse);

      // Back up: the previous page is re-read, its LAST row is the newer one.
      await _press(tester, LogicalKeyboardKey.arrowRight);
      expect(_invoice(tester), 'INV-s2');
      await _press(tester, LogicalKeyboardKey.arrowRight);
      expect(_invoice(tester), 'INV-s3');
      await _press(tester, LogicalKeyboardKey.arrowRight);
      expect(_invoice(tester), 'INV-s4');
      await _press(tester, LogicalKeyboardKey.arrowRight);
      expect(_invoice(tester), 'INV-s5');
      expect(pages, <int>[1, 2, 3, 2, 1]);
      expect(_enabled(tester, 'sale-nav-newer'), isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the viewer navigator buttons walk the receipts too',
        (tester) async {
      final dio = _mockHistory(
        pages: [
          ['s3', 's2', 's1'],
        ],
        requestedPages: <int>[],
        pageSize: 3,
      );
      await _pumpPos(tester, dio);
      await _pressCtrlN(tester);

      await tester.tap(find.byKey(const Key('sale-nav-older')));
      await tester.pumpAndSettle();
      expect(_invoice(tester), 'INV-s2');

      await tester.tap(find.byKey(const Key('sale-nav-newer')));
      await tester.pumpAndSettle();
      expect(_invoice(tester), 'INV-s3');
    });
  });

  group('the rest of the POS keyboard is unchanged', () {
    testWidgets('closing the viewer restores the POS shortcuts',
        (tester) async {
      final dio = _mockHistory(
        pages: [
          ['s3', 's2'],
        ],
        requestedPages: <int>[],
        pageSize: 2,
      );
      await _pumpPos(tester, dio);
      await _pressCtrlN(tester);
      expect(find.byKey(const Key('sale-detail-dialog')), findsOneWidget);

      await tester.tap(find.byKey(const Key('sale-detail-close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);

      // F8 still runs the payment path (empty cart → its own message).
      await _press(tester, LogicalKeyboardKey.f8);
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.text(AppStrings.t('cart_empty', 'en')),
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);

      // And Tab still opens the viewer afterwards.
      await _pressCtrlN(tester);
      expect(find.byKey(const Key('sale-detail-dialog')), findsOneWidget);
    });

    testWidgets('F8 keeps the payment action, not the receipt viewer',
        (tester) async {
      final dio = _mockHistory(
        pages: [
          ['s3'],
        ],
        requestedPages: <int>[],
      );
      await _pumpPos(tester, dio);

      await _press(tester, LogicalKeyboardKey.f8);

      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);
      expect(
        find.descendant(
          of: find.byType(SnackBar),
          matching: find.text(AppStrings.t('cart_empty', 'en')),
        ),
        findsOneWidget,
      );
    });

    testWidgets('F11 still opens the sale history list', (tester) async {
      final dio = _mockHistory(
        pages: [
          ['s3', 's2'],
        ],
        requestedPages: <int>[],
      );
      await _pumpPos(tester, dio);

      await _press(tester, LogicalKeyboardKey.f11);

      expect(find.byKey(const Key('sale-history-dialog')), findsOneWidget);
      expect(find.byKey(const Key('sale-detail-dialog')), findsNothing);
    });
  });
}
