// Purchase success toast — automatic dismissal.
//
// The purchase success notification is the ONE purchase toast that carries
// an action (Print). Material keeps an action-carrying snackbar on screen
// until the user dismisses it (`persist = persist ?? action != null`), which
// is why it used to sit above the purchases list forever. These tests pin
// the fixed contract:
//
// 1. a successful purchase shows it (success green, invoice number, Print);
// 2. it is still there before 4 s;
// 3. it dismisses itself after 4 s;
// 4. manual dismissal still works (close button and swipe down);
// 5. an older toast's timer never dismisses a newer notification;
// 6. Print stays usable while the toast is visible.
//
// Error / warning notifications are untouched: they keep their own
// lifetimes because only this success toast passes `persist: false`.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/core/colors.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/purchases/bulk_purchase_dialog.dart';
import 'package:supermarket_pos/features/purchases/purchase_success_toast.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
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

Map<String, dynamic> _product(String id, String name) => {
  'id': id,
  'name': name,
  'barcode': null,
  'sku': null,
  'unit': 'piece',
  'price': '80.000',
  'cost': '50.000',
  'avg_cost': '50.000',
  'quantity': '0.000',
  'low_stock_threshold': '5',
  'allow_negative_stock': false,
  'vat_rate': 0,
  'is_archived': false,
};

MockDio _dio() {
  final dio = MockDio();
  Response<dynamic> ok(String path, Object? data, {int status = 200}) =>
      Response(
        requestOptions: RequestOptions(path: path),
        statusCode: status,
        data: data,
      );

  when(() => dio.interceptors).thenReturn(Interceptors());
  when(() => dio.options).thenReturn(BaseOptions());
  when(
    () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
  ).thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String? ?? '';
    if (path.contains('/products/search')) {
      final items = [_product('prod-1', 'Lait')];
      return ok(path, {'items': items, 'total': items.length});
    }
    return ok(path, {'items': <dynamic>[], 'total': 0, 'pages': 1});
  });
  when(() => dio.get(any())).thenAnswer(
    (invocation) async => ok(
      invocation.positionalArguments.first as String? ?? '',
      {'items': <dynamic>[], 'total': 0, 'pages': 1},
    ),
  );
  when(() => dio.post(any(), data: any(named: 'data'))).thenAnswer((
    invocation,
  ) async {
    final path = invocation.positionalArguments.first as String? ?? '';
    if (path.contains('/products/available') ||
        path.contains('/products/select-all')) {
      final items = [_product('prod-1', 'Lait')];
      return ok(path, {
        'items': items,
        'total': items.length,
        'page': 1,
        'page_size': 50,
        'pages': 1,
      });
    }
    if (path.contains('/purchases')) {
      return ok(path, {
        'id': 'purchase-1',
        'invoice_number': 'PUR-PAY-1',
        'status': 'received',
        'supplier_id': null,
        'subtotal': '500',
        'discount': '0',
        'total': '500',
        'paid': '0',
        'lines': <dynamic>[],
      }, status: 201);
    }
    return ok(path, {'ok': true});
  });
  return dio;
}

const Key _toastKey = Key('bulk-purchase-success-toast');
const Key _printKey = Key('bulk-purchase-print-action');

/// Host app: the purchases surface (a plain Scaffold with a snackbar host)
/// plus the two entry points the tests need — the real bulk purchase dialog
/// and a second success toast that stands in for a slightly later purchase.
Future<void> _pumpHost(WidgetTester tester, {required MockDio dio}) async {
  tester.view.physicalSize = const Size(1440, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
        credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
        localeProvider.overrideWith(
          (_) => LocaleNotifier()..setLocale(AppLocale.en),
        ),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                ElevatedButton(
                  key: const Key('open-bulk'),
                  onPressed: () => showBulkPurchaseDialog(context),
                  child: const Text('open'),
                ),
                ElevatedButton(
                  key: const Key('show-newer-toast'),
                  onPressed: () => showPurchaseSuccessToast(
                    context,
                    message: 'Purchase received',
                    loc: 'en',
                    toastKey: _toastKey,
                    printActionKey: _printKey,
                    invoiceNumber: 'PUR-PAY-2',
                    purchaseId: 'purchase-2',
                  ),
                  child: const Text('newer'),
                ),
                ElevatedButton(
                  key: const Key('show-long-toast'),
                  onPressed: () => showPurchaseSuccessToast(
                    context,
                    message:
                        'Purchase received and posted to inventory with its '
                        'lines — the supplier balance was updated as well.',
                    loc: 'en',
                    toastKey: _toastKey,
                    printActionKey: _printKey,
                    invoiceNumber: 'PUR-PAY-3',
                    purchaseId: 'purchase-3',
                  ),
                  child: const Text('long'),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

/// Opens the bulk invoice, stages one line (10 × 50 = 500) and posts it —
/// a complete, successful purchase that ends on the success toast.
Future<void> _completePurchase(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('open-bulk')));
  await tester.pumpAndSettle();

  await tester.tap(find.byKey(const Key('bulk-purchase-add-products')));
  await tester.pumpAndSettle();
  await tester.tap(
    find.byKey(const Key('purchase-product-multi-option-prod-1')),
  );
  await tester.pumpAndSettle();
  await tester.tap(
    find.byKey(const Key('purchase-product-multi-picker-confirm')),
  );
  await tester.pumpAndSettle();
  await tester.enterText(
    find.byKey(const Key('bulk-purchase-line-qty-0')),
    '10',
  );
  await tester.pumpAndSettle();

  await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
  await tester.pumpAndSettle();
}

Finder get _toast => find.byKey(_toastKey);

void main() {
  test('the purchase success toast dismisses itself after 4 seconds', () {
    expect(kPurchaseSuccessToastDuration, const Duration(seconds: 4));
  });

  testWidgets('a successful purchase shows the purchase success toast', (
    tester,
  ) async {
    await _pumpHost(tester, dio: _dio());

    await _completePurchase(tester);

    // The form closed and the notification is on screen.
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsNothing);
    expect(_toast, findsOneWidget);
    // The design is unchanged: success green, invoice number, Print action.
    expect(tester.widget<SnackBar>(_toast).backgroundColor, AppColors.success);
    expect(find.text('PUR-PAY-1'), findsOneWidget);
    expect(find.byKey(_printKey), findsOneWidget);
  });

  testWidgets('the purchase success toast is still visible before 4 seconds', (
    tester,
  ) async {
    await _pumpHost(tester, dio: _dio());
    await _completePurchase(tester);
    expect(_toast, findsOneWidget);

    // Entry animation finished with pumpAndSettle; well inside the lifetime.
    await tester.pump(const Duration(seconds: 3));
    expect(_toast, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 900));
    expect(_toast, findsOneWidget);
  });

  testWidgets('the purchase success toast disappears after 4 seconds', (
    tester,
  ) async {
    await _pumpHost(tester, dio: _dio());
    await _completePurchase(tester);
    expect(_toast, findsOneWidget);

    // The lifetime elapses on top of the entry animation.
    await tester.pump(kPurchaseSuccessToastDuration);
    await tester.pumpAndSettle();

    expect(_toast, findsNothing);
    expect(find.text('PUR-PAY-1'), findsNothing);
  });

  testWidgets('the close button still dismisses the toast manually', (
    tester,
  ) async {
    await _pumpHost(tester, dio: _dio());

    // A long purchase message keeps the existing close affordance.
    await tester.tap(find.byKey(const Key('show-long-toast')));
    await tester.pumpAndSettle();
    expect(_toast, findsOneWidget);
    final close = find.byKey(const Key('pos-toast-close'));
    expect(close, findsOneWidget);

    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(_toast, findsNothing);
  });

  testWidgets('swiping the purchase toast down dismisses it manually', (
    tester,
  ) async {
    await _pumpHost(tester, dio: _dio());
    await _completePurchase(tester);
    expect(_toast, findsOneWidget);

    await tester.drag(_toast, const Offset(0, 300));
    await tester.pumpAndSettle();

    expect(_toast, findsNothing);
  });

  testWidgets('an older timer never dismisses a newer notification', (
    tester,
  ) async {
    await _pumpHost(tester, dio: _dio());
    await _completePurchase(tester);
    expect(find.text('PUR-PAY-1'), findsOneWidget);

    // Most of the first toast's lifetime passes, then a second purchase
    // notification replaces it.
    await tester.pump(const Duration(milliseconds: 3200));
    await tester.tap(find.byKey(const Key('show-newer-toast')));
    await tester.pumpAndSettle();
    expect(find.text('PUR-PAY-2'), findsOneWidget);

    // Past the OLD toast's 4 s deadline: the new notification is untouched.
    await tester.pump(const Duration(seconds: 2));
    expect(_toast, findsOneWidget);
    expect(find.text('PUR-PAY-2'), findsOneWidget);

    // Its own lifetime still ends, 4 s after IT appeared.
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(_toast, findsNothing);
  });

  testWidgets('Print works while the toast is visible', (tester) async {
    await _pumpHost(tester, dio: _dio());
    await _completePurchase(tester);
    expect(_toast, findsOneWidget);

    await tester.tap(find.byKey(_printKey));
    await tester.pumpAndSettle();

    // The invoice preview opened from the toast's own action.
    expect(find.byKey(const Key('print-preview-dialog')), findsOneWidget);
  });
}
