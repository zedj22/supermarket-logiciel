// Bulk purchase — optional supplier payment.
//
// Contracts covered here:
// - an EMPTY payment field is an unpaid invoice (paid 0, remaining = total,
//   status "Unpaid") and posts `paid: "0"` — never a full payment;
// - a partial amount posts exactly what was typed and leaves
//   total - paid as the balance, status "Partially paid";
// - paying the whole total leaves a zero balance, status "Fully paid";
// - an amount ABOVE the current invoice total is an OVERPAYMENT: remaining
//   clamps at 0, the excess is shown as information only and the amount is
//   posted (the backend books NO supplier credit from it);
// - the trailing quick-fill icon writes the CURRENT invoice total into the
//   payment field, including after the total changes;
// - the remaining balance follows live total changes (quantity edits and
//   removed lines);
// - a negative amount cannot even be typed (the server also rejects it);
// - Enter inside the payment field never posts the invoice;
// - a supplier-less invoice says the remainder is not booked as a payable;
// - the "do not register the remaining balance as supplier payable" box
//   opens UNCHECKED, so the positive remainder is registered by default; it
//   can be checked to skip the payable without touching any figure;
// - the Arabic RTL layout with the payment section renders without overflow.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/purchases/bulk_purchase_dialog.dart';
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

Map<String, dynamic> _product(
  String id,
  String name, {
  String price = '80.000',
  String cost = '50.000',
  String stock = '0.000',
}) => {
  'id': id,
  'name': name,
  'barcode': null,
  'sku': null,
  'unit': 'piece',
  'price': price,
  'cost': cost,
  'avg_cost': cost,
  'quantity': stock,
  'low_stock_threshold': '5',
  'allow_negative_stock': false,
  'vat_rate': 0,
  'is_archived': false,
};

/// Every `POST /purchases` body the dialog sent, in order.
final List<Map<String, dynamic>> _posted = [];

MockDio _dio(List<Map<String, dynamic>> Function(String query) search) {
  _posted.clear();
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
    final params =
        (invocation.namedArguments[#queryParameters] as Map?) ?? const {};
    if (path.contains('/products/search')) {
      final items = search((params['q'] as String?) ?? '');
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
    final data = invocation.namedArguments[#data];
    if (path.contains('/products/available') ||
        path.contains('/products/select-all')) {
      final body = Map<String, dynamic>.from((data as Map?) ?? const {});
      final items = search((body['search'] as String?) ?? '');
      return ok(path, {
        'items': items,
        'total': items.length,
        'page': 1,
        'page_size': 50,
        'pages': 1,
      });
    }
    if (path.endsWith('/products')) {
      // Purchase quick-create: echo the name back as a real product row.
      final body = Map<String, dynamic>.from(data as Map);
      return ok(
        path,
        _product('prod-new', '${body['name'] ?? 'New product'}'),
        status: 201,
      );
    }
    if (path.contains('/purchases')) {
      _posted.add(Map<String, dynamic>.from(data as Map));
      return ok(path, {
        'id': 'purchase-1',
        'invoice_number': 'PUR-PAY-1',
        'status': 'received',
        'supplier_id': null,
        'subtotal': '500',
        'discount': '0',
        'total': '500',
        'paid': '${data['paid'] ?? '0'}',
        'lines': <dynamic>[],
      }, status: 201);
    }
    return ok(path, {'ok': true});
  });
  return dio;
}

Future<void> _pumpDialog(
  WidgetTester tester, {
  required MockDio dio,
  AppLocale locale = AppLocale.en,
  TextDirection direction = TextDirection.ltr,
  Size size = const Size(1440, 1000),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
        credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
        localeProvider.overrideWith((_) => LocaleNotifier()..setLocale(locale)),
      ],
      child: MaterialApp(
        home: Directionality(
          textDirection: direction,
          child: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                key: const Key('open-bulk'),
                onPressed: () => showBulkPurchaseDialog(context),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.byKey(const Key('open-bulk')));
  await tester.pumpAndSettle();
}

Future<void> _addProducts(WidgetTester tester, List<String> ids) async {
  await tester.tap(find.byKey(const Key('bulk-purchase-add-products')));
  await tester.pumpAndSettle();
  for (final id in ids) {
    await tester.tap(find.byKey(Key('purchase-product-multi-option-$id')));
    await tester.pumpAndSettle();
  }
  await tester.tap(
    find.byKey(const Key('purchase-product-multi-picker-confirm')),
  );
  await tester.pumpAndSettle();
}

String _field(WidgetTester tester, String key) =>
    tester.widget<TextField>(find.byKey(Key(key))).controller!.text;

/// A summary value as rendered (grouping separators stripped).
String _summary(WidgetTester tester, String key) {
  final finder = find.byKey(Key(key));
  final texts = tester
      .widgetList<Text>(find.descendant(of: finder, matching: find.byType(Text)))
      .toList();
  final raw = texts.isNotEmpty
      ? (texts.last.data ?? '')
      : tester.widget<Text>(finder).data!;
  return raw.replaceAll(' ', '');
}

String _status(WidgetTester tester) => tester
    .widget<Text>(find.byKey(const Key('bulk-purchase-payment-status')))
    .data!;

Future<void> _scrollToLine(WidgetTester tester, int index) async {
  final target = find.byKey(Key('bulk-purchase-line-$index'));
  if (target.evaluate().isNotEmpty) {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    return;
  }
  await tester.scrollUntilVisible(
    target,
    160,
    scrollable: find
        .descendant(
          of: find.byKey(const Key('bulk-purchase-lines')),
          matching: find.byType(Scrollable),
        )
        .first,
  );
  await tester.pumpAndSettle();
}

Future<void> _checkStock(WidgetTester tester, int index) async {
  await _scrollToLine(tester, index);
  await tester.tap(find.byKey(Key('bulk-purchase-line-stock-$index')));
  await tester.pumpAndSettle();
}

Future<void> _enterPaid(WidgetTester tester, String value) async {
  await tester.enterText(find.byKey(const Key('bulk-purchase-paid')), value);
  await tester.pumpAndSettle();
}

/// Stages one line: 10 × 50 = 500. Stock inclusion is checked by default,
/// so a submit posts without the partial-stock confirmation; pass
/// `addsStock: false` to stage a financial-only line.
Future<void> _stageInvoice(
  WidgetTester tester, {
  bool addsStock = true,
}) async {
  await _addProducts(tester, ['prod-1']);
  await tester.enterText(
    find.byKey(const Key('bulk-purchase-line-qty-0')),
    '10',
  );
  await tester.pumpAndSettle();
  if (!addsStock) await _checkStock(tester, 0);
}

void main() {
  testWidgets('empty payment field is an unpaid invoice, not a full payment', (
    tester,
  ) async {
    await _pumpDialog(tester, dio: _dio((_) => [_product('prod-1', 'Lait')]));
    await _stageInvoice(tester);

    expect(_field(tester, 'bulk-purchase-paid'), '');
    expect(_summary(tester, 'bulk-purchase-total'), '500');
    expect(_summary(tester, 'bulk-purchase-paid-amount'), '0');
    expect(_summary(tester, 'bulk-purchase-remaining'), '500');
    expect(_status(tester), 'Unpaid');

    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();

    expect(_posted, hasLength(1));
    expect(_posted.single['paid'], '0');
  });

  testWidgets('partial payment posts the amount and keeps the balance', (
    tester,
  ) async {
    await _pumpDialog(tester, dio: _dio((_) => [_product('prod-1', 'Lait')]));
    await _stageInvoice(tester);
    await _enterPaid(tester, '200');

    expect(_summary(tester, 'bulk-purchase-paid-amount'), '200');
    expect(_summary(tester, 'bulk-purchase-remaining'), '300');
    expect(_status(tester), 'Partially paid');

    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();

    expect(_posted.single['paid'], '200');
    // The invoice total is untouched by the payment.
    expect(_posted.single['discount'], '0');
  });

  testWidgets('full payment leaves a zero balance', (tester) async {
    await _pumpDialog(tester, dio: _dio((_) => [_product('prod-1', 'Lait')]));
    await _stageInvoice(tester);
    await _enterPaid(tester, '500');

    expect(_summary(tester, 'bulk-purchase-remaining'), '0');
    expect(_status(tester), 'Fully paid');

    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();

    expect(_posted.single['paid'], '500');
  });

  testWidgets('payment above the invoice total is an overpayment', (
    tester,
  ) async {
    await _pumpDialog(tester, dio: _dio((_) => [_product('prod-1', 'Lait')]));
    await _stageInvoice(tester);
    await _enterPaid(tester, '600');

    // The balance never goes negative: it is clamped and the excess is
    // reported separately as information only (no supplier credit).
    expect(_summary(tester, 'bulk-purchase-remaining'), '0');
    expect(_summary(tester, 'bulk-purchase-overpayment'), '100');
    expect(
      find.textContaining('Excess payment (not credited)'),
      findsOneWidget,
    );
    expect(_status(tester), 'Overpaid');
    expect(find.byKey(const Key('bulk-purchase-paid-error')), findsNothing);

    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();

    // The full amount is posted; the server books no advance for the excess.
    expect(_posted, hasLength(1));
    expect(_posted.single['paid'], '600');
  });

  testWidgets('the invoice is paid in full before any overpayment appears', (
    tester,
  ) async {
    await _pumpDialog(tester, dio: _dio((_) => [_product('prod-1', 'Lait')]));
    await _stageInvoice(tester);

    expect(
      find.byKey(const Key('bulk-purchase-overpayment')),
      findsNothing,
      reason: 'no advance row for an unpaid/partially paid invoice',
    );

    await _enterPaid(tester, '500');
    expect(find.byKey(const Key('bulk-purchase-overpayment')), findsNothing);
    expect(_status(tester), 'Fully paid');
  });

  testWidgets('remaining recalculates when the invoice total changes', (
    tester,
  ) async {
    await _pumpDialog(
      tester,
      dio: _dio(
        (_) => [
          _product('prod-1', 'Lait', cost: '50.000'),
          _product('prod-2', 'Sel', cost: '100.000'),
        ],
      ),
    );
    await _stageInvoice(tester);
    // Second line: 5 × 100 = 500 → total 1000.
    await _addProducts(tester, ['prod-2']);
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-1')),
      '5',
    );
    await tester.pumpAndSettle();
    await _enterPaid(tester, '500');

    expect(_summary(tester, 'bulk-purchase-total'), '1000');
    expect(_summary(tester, 'bulk-purchase-remaining'), '500');

    // A quantity change moves the balance immediately.
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '20',
    );
    await tester.pumpAndSettle();
    expect(_summary(tester, 'bulk-purchase-total'), '1500');
    expect(_summary(tester, 'bulk-purchase-remaining'), '1000');
    expect(_status(tester), 'Partially paid');

    // Removing a line recalculates it too.
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '10',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('bulk-purchase-line-remove-1')));
    await tester.pumpAndSettle();

    expect(_summary(tester, 'bulk-purchase-total'), '500');
    expect(_summary(tester, 'bulk-purchase-remaining'), '0');
    expect(_status(tester), 'Fully paid');
  });

  testWidgets('a negative amount cannot be typed', (tester) async {
    await _pumpDialog(tester, dio: _dio((_) => [_product('prod-1', 'Lait')]));
    await _stageInvoice(tester);

    await _enterPaid(tester, '-50');

    expect(_field(tester, 'bulk-purchase-paid'), '50');
    expect(find.byKey(const Key('bulk-purchase-paid-error')), findsNothing);
  });

  testWidgets('Enter in the payment field never posts the invoice', (
    tester,
  ) async {
    await _pumpDialog(tester, dio: _dio((_) => [_product('prod-1', 'Lait')]));
    await _stageInvoice(tester);
    await _enterPaid(tester, '200');

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(_posted, isEmpty);
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
    expect(find.byKey(const Key('bulk-purchase-confirm')), findsNothing);
  });

  testWidgets('supplier-less invoice explains the unbooked payable', (
    tester,
  ) async {
    await _pumpDialog(tester, dio: _dio((_) => [_product('prod-1', 'Lait')]));
    await _stageInvoice(tester);

    // Fully paid: nothing remains owed, so no hint is needed.
    await _enterPaid(tester, '500');
    expect(
      find.byKey(const Key('bulk-purchase-paid-no-supplier-hint')),
      findsNothing,
    );

    await _enterPaid(tester, '200');
    expect(
      find.byKey(const Key('bulk-purchase-paid-no-supplier-hint')),
      findsOneWidget,
    );
  });

  testWidgets('Arabic RTL layout with the payment section has no overflow', (
    tester,
  ) async {
    await _pumpDialog(
      tester,
      dio: _dio(
        (_) => [_product('prod-1', 'حليب', cost: '50.000')],
      ),
      locale: AppLocale.ar,
      direction: TextDirection.rtl,
      size: const Size(1280, 720),
    );
    // A 720-high window leaves a short line viewport, so this test checks
    // the payment layout only (no stock checkbox tap).
    await _stageInvoice(tester);
    await _enterPaid(tester, '200');

    expect(find.text('المبلغ المدفوع للمورّد'), findsOneWidget);
    expect(_summary(tester, 'bulk-purchase-remaining'), '300');
    expect(tester.takeException(), isNull);
  });

  // ── FEATURE 1 — explicit supplier payable choice ────────────────────

  testWidgets('the "no payable" box is unchecked by default and registers '
      'the positive remainder', (tester) async {
    await _pumpDialog(tester, dio: _dio((_) => [_product('prod-1', 'Lait')]));
    await _stageInvoice(tester);

    // UNCHECKED on open: the positive unpaid remainder is registered as a
    // supplier payable by default.
    expect(
      tester
          .widget<CheckboxListTile>(
            find.byKey(const Key('bulk-purchase-no-payable')),
          )
          .value,
      isFalse,
    );
    // …while every payment figure stays exactly what the lines say.
    expect(_summary(tester, 'bulk-purchase-total'), '500');
    expect(_summary(tester, 'bulk-purchase-paid-amount'), '0');
    expect(_summary(tester, 'bulk-purchase-remaining'), '500');
    expect(_status(tester), 'Unpaid');
    // No "not booked" hint: a payable IS registered.
    expect(
      find.byKey(const Key('bulk-purchase-no-payable-hint')),
      findsNothing,
    );

    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();

    expect(_posted.single['registers_payable'], isTrue);
    expect(_posted.single['paid'], '0');
  });

  testWidgets('checking the box prevents registering the remainder', (
    tester,
  ) async {
    await _pumpDialog(tester, dio: _dio((_) => [_product('prod-1', 'Lait')]));
    await _stageInvoice(tester);

    await tester.tap(find.byKey(const Key('bulk-purchase-no-payable')));
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<CheckboxListTile>(
            find.byKey(const Key('bulk-purchase-no-payable')),
          )
          .value,
      isTrue,
    );
    expect(
      find.byKey(const Key('bulk-purchase-no-payable-hint')),
      findsOneWidget,
    );
    // The figures are untouched by the accounting choice.
    expect(_summary(tester, 'bulk-purchase-total'), '500');
    expect(_summary(tester, 'bulk-purchase-remaining'), '500');

    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();

    expect(_posted.single['registers_payable'], isFalse);
  });

  // ── Paid amount quick-fill ──────────────────────────────────────────

  testWidgets('the quick-fill icon sets Paid to the current invoice total', (
    tester,
  ) async {
    await _pumpDialog(tester, dio: _dio((_) => [_product('prod-1', 'Lait')]));
    await _stageInvoice(tester);

    expect(_field(tester, 'bulk-purchase-paid'), '');
    expect(_summary(tester, 'bulk-purchase-remaining'), '500');

    await tester.tap(find.byKey(const Key('bulk-purchase-paid-fill')));
    await tester.pumpAndSettle();

    expect(_field(tester, 'bulk-purchase-paid'), '500.000');
    expect(_summary(tester, 'bulk-purchase-paid-amount'), '500');
    expect(_summary(tester, 'bulk-purchase-remaining'), '0');
    expect(_status(tester), 'Fully paid');
    // No error highlight is introduced by the programmatic fill.
    expect(find.byKey(const Key('bulk-purchase-paid-error')), findsNothing);

    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();

    expect(_posted.single['paid'], '500.000');
  });

  testWidgets('a second quick-fill uses the updated invoice total', (
    tester,
  ) async {
    await _pumpDialog(
      tester,
      dio: _dio(
        (_) => [
          _product('prod-1', 'Lait', cost: '50.000'),
          _product('prod-2', 'Sel', cost: '100.000'),
        ],
      ),
    );
    await _stageInvoice(tester);
    // Second line: 5 × 100 = 500 → total 1000.
    await _addProducts(tester, ['prod-2']);
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-1')),
      '5',
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('bulk-purchase-paid-fill')));
    await tester.pumpAndSettle();
    expect(_field(tester, 'bulk-purchase-paid'), '1000.000');
    expect(_summary(tester, 'bulk-purchase-remaining'), '0');

    // A quantity edit moves the total; the next tap uses the NEW figure
    // instead of the previous payment.
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '20',
    );
    await tester.pumpAndSettle();
    expect(_summary(tester, 'bulk-purchase-total'), '1500');
    expect(_summary(tester, 'bulk-purchase-remaining'), '500');
    expect(_status(tester), 'Partially paid');

    await tester.tap(find.byKey(const Key('bulk-purchase-paid-fill')));
    await tester.pumpAndSettle();
    expect(_field(tester, 'bulk-purchase-paid'), '1500.000');
    expect(_summary(tester, 'bulk-purchase-remaining'), '0');
    expect(_status(tester), 'Fully paid');
  });

  // ── FEATURE 3 — printing is offered, never automatic ────────────────

  testWidgets('a successful save offers a print action and never prints', (
    tester,
  ) async {
    await _pumpDialog(tester, dio: _dio((_) => [_product('prod-1', 'Lait')]));
    await _stageInvoice(tester);

    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();

    expect(_posted, hasLength(1));
    // The dialog closed; the invoice is offered for printing by an explicit
    // action on the success toast — no preview or print happens by itself.
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsNothing);
    expect(
      find.byKey(const Key('bulk-purchase-print-action')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('print-preview-dialog')), findsNothing);
  });

  // ── FEATURE 4 — product quick-create from the purchase ──────────────

  testWidgets('a product created here is staged with empty figures', (
    tester,
  ) async {
    await _pumpDialog(tester, dio: _dio((_) => [_product('prod-1', 'Lait')]));
    await _stageInvoice(tester);

    await tester.tap(find.byKey(const Key('bulk-purchase-add-new-product')));
    await tester.pumpAndSettle();

    // The form opens in purchase mode and says the figures may stay empty.
    expect(find.byKey(const Key('product-purchase-mode-hint')), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('product-name-field')),
      'Nouveau produit',
    );
    await tester.tap(find.byKey(const Key('product-form-submit')));
    await tester.pumpAndSettle();

    // Back in the invoice with the new product staged as a second line…
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
    expect(find.text('Nouveau produit'), findsOneWidget);
    // …while the first line keeps its unsaved quantity (10 × 50 = 500).
    expect(_summary(tester, 'bulk-purchase-total'), '500');
    expect(_field(tester, 'bulk-purchase-line-qty-0'), '10');
    // No purchase was posted by creating the product.
    expect(_posted, isEmpty);
  });
}
