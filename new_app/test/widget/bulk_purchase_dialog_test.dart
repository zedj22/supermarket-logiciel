// Bulk purchase for existing catalog products — multi-select, prefills,
// per-line stock switch, live totals and the posting payload.
//
// Contracts covered here:
// - several products can be staged in one invoice;
// - purchase cost / selling price are prefilled from the PRODUCT itself
//   (never from another product's history), and stay editable;
// - each line owns an independent "Add quantity to stock" checkbox, on by
//   default, with a global switch above the lines started checked;
// - the invoice total includes every line while the stock-quantity summary
//   counts only the checked ones;
// - posting a mixed invoice asks for confirmation and sends
//   `affects_inventory: false` on the excluded lines only;
// - a fully stocked invoice posts without a confirmation;
// - saving a draft never asks and sends receive=false;
// - Enter inside a line field never posts the invoice;
// - the Arabic/RTL layout renders without overflow.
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

Map<String, dynamic> _productJson(
  String id,
  String name, {
  String price = '150.000',
  String cost = '100.000',
  String? sku,
  String unit = 'piece',
}) => {
  'id': id,
  'name': name,
  'barcode': null,
  'sku': sku,
  'unit': unit,
  'price': price,
  'cost': cost,
  'avg_cost': cost,
  'quantity': '0.000',
  'low_stock_threshold': '5',
  'allow_negative_stock': false,
  'vat_rate': 0,
  'is_archived': false,
};

/// Every `POST /purchases` body the dialog sent, in order.
final List<Map<String, dynamic>> _posted = [];

void _stub(MockDio dio, {required List<Map<String, dynamic>> products}) {
  _posted.clear();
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
      return ok(path, {'items': products, 'total': products.length});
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
      return ok(path, {
        'items': products,
        'total': products.length,
        'page': 1,
        'page_size': 50,
        'pages': 1,
      });
    }
    if (path.contains('/purchases')) {
      _posted.add(Map<String, dynamic>.from(data as Map));
      return ok(path, {
        'id': 'purchase-1',
        'invoice_number': 'PUR-TEST-1',
        'status': 'received',
        'supplier_id': null,
        'subtotal': '0',
        'discount': '0',
        'total': '0',
        'paid': '0',
        'lines': <dynamic>[],
      }, status: 201);
    }
    return ok(path, {'ok': true});
  });
}

Future<void> _pumpDialog(
  WidgetTester tester, {
  required MockDio dio,
  AppLocale locale = AppLocale.en,
  TextDirection direction = TextDirection.ltr,
}) async {
  // Laptop-sized surface: the dialog is designed for a desktop window, and
  // the default 800x600 test view would leave very little room for the
  // scrollable line list.
  tester.view.physicalSize = const Size(1440, 1000);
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

/// Visible value of one summary cell (bidi isolates stripped).
///
/// `numericText` puts the key ON the Text it builds, so the keyed widget may
/// itself be the Text rather than an ancestor of one.
String _summaryValue(WidgetTester tester, String key) {
  final finder = find.byKey(Key(key));
  final texts = tester
      .widgetList<Text>(
        find.descendant(of: finder, matching: find.byType(Text)),
      )
      .toList();
  final raw = texts.isNotEmpty
      ? (texts.last.data ?? '')
      : (tester.widget<Text>(finder).data ?? '');
  return raw.replaceAll(RegExp(r'[\u2066-\u2069]'), '');
}

bool _addsStock(WidgetTester tester, int index) => tester
    .widget<CheckboxListTile>(
      find.byKey(Key('bulk-purchase-line-stock-$index')),
    )
    .value!;

/// Global "Add all products to stock" checkbox.
bool _globalStock(WidgetTester tester) => tester
    .widget<Checkbox>(find.byKey(const Key('bulk-purchase-stock-all')))
    .value!;

void main() {
  testWidgets('multi-select stages editable lines prefilled from the product', (
    tester,
  ) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [
        _productJson('prod-1', 'Lait', cost: '100.000', price: '150.000'),
        _productJson(
          'prod-2',
          'Farine',
          cost: '80.000',
          price: '120.000',
          sku: 'FAR-2',
        ),
      ],
    );
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1', 'prod-2']);

    // Both products staged as separate lines.
    expect(find.byKey(const Key('bulk-purchase-line-0')), findsOneWidget);
    expect(find.byKey(const Key('bulk-purchase-line-1')), findsOneWidget);
    expect(find.byKey(const Key('bulk-purchase-empty')), findsNothing);

    // Cost and selling price come from each product's own catalog values.
    expect(_field(tester, 'bulk-purchase-line-cost-0'), '100');
    expect(_field(tester, 'bulk-purchase-line-price-0'), '150');
    expect(_field(tester, 'bulk-purchase-line-cost-1'), '80');
    expect(_field(tester, 'bulk-purchase-line-price-1'), '120');

    // Stock addition defaults to ON on every new line, so the global switch
    // reads checked as soon as products are staged.
    expect(_addsStock(tester, 0), isTrue);
    expect(_addsStock(tester, 1), isTrue);
    expect(_globalStock(tester), isTrue);
    expect(find.byKey(const Key('bulk-purchase-line-hint-0')), findsNothing);
    // Quantities stay empty until the operator asks to fill them.
    expect(_field(tester, 'bulk-purchase-line-qty-0'), '');
    expect(_field(tester, 'bulk-purchase-line-qty-1'), '');
  });

  testWidgets('values stay editable and each checkbox is independent', (
    tester,
  ) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [
        _productJson('prod-1', 'Lait', cost: '100.000', price: '150.000'),
        _productJson('prod-2', 'Farine', cost: '80.000', price: '120.000'),
      ],
    );
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1', 'prod-2']);

    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-cost-0')),
      '110',
    );
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-price-0')),
      '160',
    );
    await tester.pump();

    // Unchecking one line leaves the other one checked. The line list is
    // short enough that the second card may sit below the fold.
    final firstStock = find.byKey(const Key('bulk-purchase-line-stock-0'));
    await tester.ensureVisible(firstStock);
    await tester.pumpAndSettle();
    await tester.tap(firstStock);
    await tester.pumpAndSettle();

    expect(_addsStock(tester, 0), isFalse);
    expect(_addsStock(tester, 1), isTrue);
    expect(_globalStock(tester), isFalse);
    expect(_field(tester, 'bulk-purchase-line-cost-0'), '110');
    expect(_field(tester, 'bulk-purchase-line-price-0'), '160');
    // The excluded line is marked, its stock hint appears, and its values
    // are preserved.
    expect(find.byKey(const Key('bulk-purchase-line-badge-0')), findsOneWidget);
    expect(find.byKey(const Key('bulk-purchase-line-hint-0')), findsOneWidget);
    expect(find.byKey(const Key('bulk-purchase-line-badge-1')), findsNothing);
    expect(_field(tester, 'bulk-purchase-line-cost-1'), '80');
  });

  testWidgets('invoice total includes every line; stock summary does not', (
    tester,
  ) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [
        _productJson('prod-1', 'Lait', cost: '100.000', price: '150.000'),
        _productJson('prod-2', 'Farine', cost: '80.000', price: '120.000'),
      ],
    );
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1', 'prod-2']);

    // Every line is in stock by default.
    expect(_globalStock(tester), isTrue);

    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '2',
    );
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-1')),
      '3',
    );
    await tester.pumpAndSettle();

    // 2 × 100 + 3 × 80 = 440 in BOTH cases: checked …
    expect(_summaryValue(tester, 'bulk-purchase-total'), '440');
    expect(_summaryValue(tester, 'bulk-purchase-stock-qty'), contains('5'));
    expect(_summaryValue(tester, 'bulk-purchase-financial-lines'), '0');

    final secondStock = find.byKey(const Key('bulk-purchase-line-stock-1'));
    await tester.ensureVisible(secondStock);
    await tester.pumpAndSettle();
    await tester.tap(secondStock);
    await tester.pumpAndSettle();

    // … and after excluding the second line the invoice value is unchanged
    // while only the first line's quantity counts towards stock.
    expect(_summaryValue(tester, 'bulk-purchase-total'), '440');
    expect(_summaryValue(tester, 'bulk-purchase-stock-qty'), contains('2'));
    expect(
      _summaryValue(tester, 'bulk-purchase-stock-qty'),
      isNot(contains('5')),
    );
    expect(_summaryValue(tester, 'bulk-purchase-financial-lines'), '1');
    expect(find.byKey(const Key('bulk-purchase-line-total-1')), findsOneWidget);
  });

  testWidgets(
    'posting a mixed invoice confirms, then sends the per-line flag',
    (tester) async {
      final dio = MockDio();
      _stub(
        dio,
        products: [
          _productJson('prod-1', 'Lait', cost: '100.000', price: '150.000'),
          _productJson('prod-2', 'Farine', cost: '80.000', price: '120.000'),
        ],
      );
      await _pumpDialog(tester, dio: dio);
      await _addProducts(tester, ['prod-1', 'prod-2']);
      await tester.enterText(
        find.byKey(const Key('bulk-purchase-line-qty-0')),
        '2',
      );
      await tester.enterText(
        find.byKey(const Key('bulk-purchase-line-qty-1')),
        '3',
      );
      // Line 0 stays in stock (default); line 1 is opted out and becomes
      // financial-only.
      final secondStock = find.byKey(const Key('bulk-purchase-line-stock-1'));
      await tester.ensureVisible(secondStock);
      await tester.pumpAndSettle();
      await tester.tap(secondStock);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
      await tester.pumpAndSettle();

      // Nothing is sent before the operator acknowledges the partial stock.
      expect(find.byKey(const Key('bulk-purchase-confirm')), findsOneWidget);
      expect(_posted, isEmpty);

      await tester.tap(find.byKey(const Key('bulk-purchase-confirm-ok')));
      await tester.pumpAndSettle();

      expect(_posted, hasLength(1));
      final payload = _posted.single;
      expect(payload['supplier_id'], isNull);
      expect(payload['receive'], isTrue);
      final lines = (payload['lines'] as List).cast<Map<String, dynamic>>();
      expect(lines, hasLength(2));
      // The checked line omits the flag (server default = true); the excluded
      // one states it explicitly.
      expect(lines[0].containsKey('affects_inventory'), isFalse);
      expect(lines[1]['affects_inventory'], isFalse);
      expect(lines[0]['quantity'], '2');
      expect(lines[1]['quantity'], '3');
      expect(lines[0]['selling_price'], '150');
      expect(lines[0]['unit_cost'], '100');
      // The dialog closes on success.
      expect(find.byKey(const Key('bulk-purchase-dialog')), findsNothing);
    },
  );

  testWidgets('cancelling the confirmation keeps the invoice open', (
    tester,
  ) async {
    final dio = MockDio();
    _stub(dio, products: [_productJson('prod-1', 'Lait', cost: '100.000')]);
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1']);
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '4',
    );
    await tester.pumpAndSettle();
    // Opt the only line out of stock: posting now needs the confirmation.
    final stock = find.byKey(const Key('bulk-purchase-line-stock-0'));
    await tester.ensureVisible(stock);
    await tester.pumpAndSettle();
    await tester.tap(stock);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('bulk-purchase-confirm-cancel')));
    await tester.pumpAndSettle();

    expect(_posted, isEmpty);
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
    // The staged values survive the cancelled confirmation.
    expect(_field(tester, 'bulk-purchase-line-qty-0'), '4');
  });

  testWidgets('a fully stocked invoice posts without a confirmation', (
    tester,
  ) async {
    final dio = MockDio();
    _stub(dio, products: [_productJson('prod-1', 'Lait', cost: '100.000')]);
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1']);
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '1',
    );
    await tester.pumpAndSettle();
    // The line is in stock by default, so no confirmation is expected.
    expect(_globalStock(tester), isTrue);
    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('bulk-purchase-confirm')), findsNothing);
    expect(_posted, hasLength(1));
    final line =
        (_posted.single['lines'] as List).single as Map<String, dynamic>;
    expect(line.containsKey('affects_inventory'), isFalse);
  });

  testWidgets('saving a draft never confirms and sends receive=false', (
    tester,
  ) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [
        _productJson('prod-1', 'Lait', cost: '100.000'),
        _productJson('prod-2', 'Farine', cost: '80.000'),
      ],
    );
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1', 'prod-2']);
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '1',
    );
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-1')),
      '1',
    );
    // Mixed invoice: line 0 stocks (default), line 1 is opted out.
    final secondStock = find.byKey(const Key('bulk-purchase-line-stock-1'));
    await tester.ensureVisible(secondStock);
    await tester.pumpAndSettle();
    await tester.tap(secondStock);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('bulk-purchase-save-draft')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('bulk-purchase-confirm')), findsNothing);
    expect(_posted, hasLength(1));
    expect(_posted.single['receive'], isFalse);
    final lines = (_posted.single['lines'] as List)
        .cast<Map<String, dynamic>>();
    expect(lines[1]['affects_inventory'], isFalse);
  });

  testWidgets('Enter inside a line field never posts the invoice', (
    tester,
  ) async {
    final dio = MockDio();
    _stub(dio, products: [_productJson('prod-1', 'Lait', cost: '100.000')]);
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1']);
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '5',
    );
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(_posted, isEmpty);
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
    expect(find.byKey(const Key('bulk-purchase-confirm')), findsNothing);
  });

  testWidgets('missing quantity is rejected before any request', (
    tester,
  ) async {
    final dio = MockDio();
    _stub(dio, products: [_productJson('prod-1', 'Lait', cost: '100.000')]);
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1']);

    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();

    expect(_posted, isEmpty);
    expect(find.byKey(const Key('bulk-purchase-error')), findsOneWidget);
  });

  testWidgets('Arabic RTL layout renders without overflow', (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [
        _productJson('prod-1', 'حليب', cost: '100.000', price: '150.000'),
        _productJson('prod-2', 'فرينة', cost: '80.000', price: '120.000'),
      ],
    );
    await _pumpDialog(
      tester,
      dio: dio,
      locale: AppLocale.ar,
      direction: TextDirection.rtl,
    );
    await _addProducts(tester, ['prod-1', 'prod-2']);
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '2',
    );
    // Exclude the products from stock with the global switch: every line is
    // then financial-only, so each card shows the badge.
    await tester.tap(find.byKey(const Key('bulk-purchase-stock-all')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
    expect(find.byKey(const Key('bulk-purchase-line-badge-1')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an invalid quantity highlights only its own field and clears '
      'once corrected', (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [
        _productJson('prod-1', 'Lait', cost: '100.000'),
        _productJson('prod-2', 'Farine', cost: '80.000'),
      ],
    );
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1', 'prod-2']);

    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();
    expect(_posted, isEmpty);

    final qtyError0 = find.byKey(const Key('bulk-purchase-line-qty-error-0'));
    final qtyError1 = find.byKey(const Key('bulk-purchase-line-qty-error-1'));
    expect(qtyError0, findsOneWidget);
    expect(qtyError1, findsOneWidget);
    // Each message sits under ITS own field.
    expect(tester.widget<Text>(qtyError0).data, 'Invalid quantity');
    expect(tester.widget<Text>(qtyError1).data, 'Invalid quantity');
    // The fields that ARE valid carry no error styling at all.
    expect(
      find.byKey(const Key('bulk-purchase-line-cost-error-0')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('bulk-purchase-line-price-error-0')),
      findsNothing,
    );
    expect(find.byKey(const Key('bulk-purchase-paid-error')), findsNothing);

    // The failing field itself is outlined and tinted with the design
    // system's error tone.
    final errorColor = Theme.of(
      tester.element(find.byKey(const Key('bulk-purchase-line-qty-0'))),
    ).colorScheme.error;
    final decoration = tester
        .widget<TextField>(find.byKey(const Key('bulk-purchase-line-qty-0')))
        .decoration!;
    expect(decoration.filled, isTrue);
    expect(decoration.fillColor, isNotNull);
    expect(
      (decoration.enabledBorder! as OutlineInputBorder).borderSide.color,
      errorColor,
    );

    // Correcting one value removes ITS error only.
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '2',
    );
    await tester.pumpAndSettle();
    expect(qtyError0, findsNothing);
    expect(qtyError1, findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('bulk-purchase-line-qty-0')))
          .decoration!
          .filled,
      isFalse,
    );

    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-1')),
      '3',
    );
    await tester.pumpAndSettle();
    expect(qtyError1, findsNothing);
    expect(find.byKey(const Key('bulk-purchase-error')), findsNothing);
  });

  testWidgets('only the failing cost, selling price and payment fields are '
      'highlighted', (tester) async {
    final dio = MockDio();
    _stub(dio, products: [_productJson('prod-1', 'Lait', cost: '0.000')]);
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1']);
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '2',
    );
    // Both are unparsable, so each must fail on its own field.
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-price-0')),
      '1..2',
    );
    await tester.enterText(find.byKey(const Key('bulk-purchase-paid')), '1..2');
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();
    expect(_posted, isEmpty);

    expect(
      find.byKey(const Key('bulk-purchase-line-cost-error-0')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('bulk-purchase-line-price-error-0')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('bulk-purchase-paid-error')), findsOneWidget);
    // The quantity is valid and there is no second line.
    expect(
      find.byKey(const Key('bulk-purchase-line-qty-error-0')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('bulk-purchase-line-qty-error-1')),
      findsNothing,
    );

    // Each correction clears its own highlight only.
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-cost-0')),
      '100',
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('bulk-purchase-line-cost-error-0')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('bulk-purchase-line-price-error-0')),
      findsOneWidget,
    );

    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-price-0')),
      '150',
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('bulk-purchase-line-price-error-0')),
      findsNothing,
    );
    expect(find.byKey(const Key('bulk-purchase-paid-error')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('bulk-purchase-paid')), '');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('bulk-purchase-paid-error')), findsNothing);
  });
}
