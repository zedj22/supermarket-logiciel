// Purchase line intelligence — history lookup, cost suggestion, selling
// price and the read-only history dialog.
//
// Contracts covered here:
// - selecting a product fills the unit cost from the LATEST received
//   purchase and the selling price from the catalog;
// - changing product replaces both values (the previous product's numbers
//   are never carried over);
// - "no previous purchase" / "no selling price configured" empty states;
// - the selling price is optional, and never changes the line total;
// - the history button opens the read-only dialog (rows + empty state);
// - the dialog renders in Arabic (RTL) without overflow.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/purchases/purchase_history_dialog.dart';
import 'package:supermarket_pos/features/purchases/purchase_line_dialog.dart';
import 'package:supermarket_pos/features/purchases/purchase_models.dart';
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
}) =>
    {
      'id': id,
      'name': name,
      'barcode': null,
      'sku': null,
      'unit': 'piece',
      'price': price,
      'cost': cost,
      'avg_cost': cost,
      'quantity': '0.000',
      'low_stock_threshold': '5',
      'allow_negative_stock': false,
      'vat_rate': 0,
      'is_archived': false,
    };

Map<String, dynamic> _historyJson({
  required String lineId,
  String cost = '80.000',
  String quantity = '10.000',
  String? supplier = 'Alpha SARL',
  String invoice = 'PUR-20261101-100000-000-abcd',
  String date = '2026-11-28T09:30:00Z',
  String? sellingPrice,
  String? multiplier,
  String? purchaseUnit,
  String? baseCost,
}) =>
    {
      'line_id': lineId,
      'purchase_id': 'purchase-$lineId',
      'invoice_number': invoice,
      'status': 'received',
      'purchase_date': date,
      'received_at': date,
      'supplier_id': supplier == null ? null : 'supplier-1',
      'supplier_name': supplier,
      'supplier_archived': false,
      'variant_id': null,
      'product_unit': 'piece',
      'purchase_unit_name': purchaseUnit,
      'unit_multiplier': multiplier,
      'quantity': quantity,
      'unit_cost': cost,
      'line_total': (double.parse(quantity) * double.parse(cost))
          .toStringAsFixed(3),
      'base_qty_equivalent': quantity,
      'base_unit_cost': baseCost ?? cost,
      'selling_price': sellingPrice,
    };

Map<String, dynamic> _intelJson({
  String? currentPrice = '150.000',
  Map<String, dynamic>? latest,
  List<Map<String, dynamic>> items = const [],
  int total = 0,
  int pages = 1,
}) =>
    {
      'product_id': 'prod-1',
      'product_unit': 'piece',
      'current_selling_price': currentPrice,
      'latest': latest,
      'items': items,
      'total': total,
      'page': 1,
      'page_size': 25,
      'pages': pages,
    };

/// Query parameters of every `/purchases/history` call made by the test.
final List<Map<String, dynamic>> _historyQueries = [];

/// Stubs the endpoints the line dialog touches. [intelByProduct] maps a
/// product id to its history payload; [products] feeds the picker.
/// [failHistory] simulates an unreachable/failing intelligence endpoint.
void _stub(
  MockDio dio, {
  Map<String, Map<String, dynamic>> intelByProduct = const {},
  Map<String, Map<String, dynamic>> intelByVariant = const {},
  List<Map<String, dynamic>> products = const [],
  List<Map<String, dynamic>> variants = const [],
  List<Map<String, dynamic>> purchaseUnits = const [],
  bool failHistory = false,
}) {
  _historyQueries.clear();
  Response<dynamic> ok(String path, Object? data) => Response(
        requestOptions: RequestOptions(path: path),
        statusCode: 200,
        data: data,
      );

  Future<Response<dynamic>> answer(Invocation invocation) async {
    final path = invocation.positionalArguments.first as String? ?? '';
    final named = invocation.namedArguments;
    final params = named[#queryParameters] as Map<String, dynamic>?;
    if (path.contains('/purchases/history')) {
      if (params != null) _historyQueries.add(Map.of(params));
      if (failHistory) {
        throw DioException(
          requestOptions: RequestOptions(path: path),
          response: Response(
            requestOptions: RequestOptions(path: path),
            statusCode: 500,
          ),
        );
      }
      final id = params?['product_id'] as String?;
      final variantId = params?['variant_id'] as String?;
      if (variantId != null && intelByVariant.containsKey(variantId)) {
        return ok(path, intelByVariant[variantId]!);
      }
      return ok(
        path,
        intelByProduct[id] ?? _intelJson(currentPrice: null),
      );
    }
    if (path.endsWith('/variants')) {
      return ok(path, {'items': variants, 'total': variants.length});
    }
    if (path.endsWith('/purchase-units')) {
      return ok(
        path,
        {'items': purchaseUnits, 'total': purchaseUnits.length},
      );
    }
    if (path.contains('/products/search')) {
      return ok(path, {'items': products, 'total': products.length});
    }
    return ok(path, {'items': <dynamic>[], 'total': 0});
  }

  when(() => dio.interceptors).thenReturn(Interceptors());
  when(() => dio.options).thenReturn(BaseOptions());
  when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
      .thenAnswer(answer);
  when(() => dio.get(any())).thenAnswer(answer);
}

DraftLine? _staged;

Future<void> _pumpLineDialog(
  WidgetTester tester, {
  required MockDio dio,
  DraftLine? initial,
  AppLocale locale = AppLocale.en,
  TextDirection direction = TextDirection.ltr,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
        credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
        localeProvider
            .overrideWith((_) => LocaleNotifier()..setLocale(locale)),
      ],
      child: MaterialApp(
        home: Directionality(
          textDirection: direction,
          child: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                key: const Key('open-dialog'),
                onPressed: () {
                  showPurchaseLineDialog(context, initial: initial).then(
                    (value) => _staged = value,
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  _staged = null;
  await tester.tap(find.byKey(const Key('open-dialog')));
  await tester.pumpAndSettle();
}

Future<void> _pick(WidgetTester tester, String productId) async {
  await tester.tap(find.byKey(const Key('purchase-line-pick-product')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(Key('purchase-product-option-$productId')));
  await tester.pumpAndSettle();
}

// ignore: unused_element
String _field(WidgetTester tester, String key) =>
    tester.widget<TextField>(find.byKey(Key(key))).controller!.text;

/// Visible value of one intelligence/profit cell (bidi isolates stripped).
String _infoValue(WidgetTester tester, String key) {
  final texts = tester
      .widgetList<Text>(
        find.descendant(of: find.byKey(Key(key)), matching: find.byType(Text)),
      )
      .toList();
  final raw = texts.last.data ?? '';
  return raw.replaceAll(RegExp(r'[\u2066-\u2069]'), '');
}

/// Drops a dropdown open. The form is scrollable now, so the field is
/// brought into view first (exactly what an operator does).
Future<void> _openDropdown(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('product selection prefills latest cost and catalog price',
      (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [_productJson('prod-1', 'Lait', price: '150.000')],
      intelByProduct: {
        'prod-1': _intelJson(
          currentPrice: '150.000',
          latest: _historyJson(
            lineId: 'line-1',
            cost: '180.000',
            supplier: 'Alpha SARL',
            date: '2026-11-28T09:30:00Z',
          ),
          items: [_historyJson(lineId: 'line-1', cost: '180.000')],
          total: 1,
        ),
      },
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');

    expect(_field(tester, 'purchase-line-cost'), '180');
    expect(_field(tester, 'purchase-line-selling-price'), '150');
    expect(find.byKey(const Key('purchase-line-intel')), findsOneWidget);
    expect(find.text('Alpha SARL'), findsWidgets);
    expect(find.text('28/11/2026'), findsOneWidget);
    // The comparison line exists and states the previous → new costs.
    expect(
      find.byKey(const Key('purchase-line-cost-comparison')),
      findsOneWidget,
    );
  });

  testWidgets('changing product replaces the previous suggestions',
      (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [
        _productJson('prod-1', 'Lait', price: '150.000'),
        _productJson('prod-2', 'Farine', price: '220.000'),
      ],
      intelByProduct: {
        'prod-1': _intelJson(
          currentPrice: '150.000',
          latest: _historyJson(lineId: 'line-1', cost: '180.000'),
        ),
        'prod-2': _intelJson(
          currentPrice: '220.000',
          latest: _historyJson(lineId: 'line-2', cost: '95.000'),
        ),
      },
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');
    expect(_field(tester, 'purchase-line-cost'), '180');
    expect(_field(tester, 'purchase-line-selling-price'), '150');

    await _pick(tester, 'prod-2');
    expect(_field(tester, 'purchase-line-cost'), '95');
    expect(_field(tester, 'purchase-line-selling-price'), '220');
  });

  testWidgets('empty history and missing price show explicit empty states',
      (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [_productJson('prod-1', 'Nouveau', price: '0.000')],
      intelByProduct: {'prod-1': _intelJson(currentPrice: '0.000')},
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');

    expect(_field(tester, 'purchase-line-cost'), '');
    expect(_field(tester, 'purchase-line-selling-price'), '');
    expect(
      find.text(AppStrings.t('no_previous_purchase', 'en')),
      findsOneWidget,
    );
    expect(
      find.text(AppStrings.t('no_selling_price_configured', 'en')),
      findsOneWidget,
    );
    // Nothing was invented and no comparison is shown without history.
    expect(
      find.byKey(const Key('purchase-line-cost-comparison')),
      findsNothing,
    );
  });

  testWidgets('selling price never changes the purchase line total',
      (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [_productJson('prod-1', 'Lait', price: '150.000')],
      intelByProduct: {
        'prod-1': _intelJson(
          currentPrice: '150.000',
          latest: _historyJson(lineId: 'line-1', cost: '80.000'),
        ),
      },
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');
    await tester.enterText(find.byKey(const Key('purchase-line-qty')), '10');
    await tester.enterText(find.byKey(const Key('purchase-line-cost')), '100');
    await tester.enterText(
      find.byKey(const Key('purchase-line-selling-price')),
      '999',
    );
    await tester.pump();

    await tester.tap(find.byKey(const Key('purchase-line-submit')));
    await tester.pumpAndSettle();
    final staged = _staged;
    expect(staged, isNotNull);
    expect(staged!.unitCost, '100');
    expect(staged.sellingPrice, '999');
    // Display arithmetic is quantity × cost only.
    expect(staged.lineTotalMilli, (10 * 100 * 1000));
  });

  testWidgets('leaving the price empty stages no catalog change',
      (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [_productJson('prod-1', 'Lait', price: '150.000')],
      intelByProduct: {
        'prod-1': _intelJson(
          currentPrice: '150.000',
          latest: _historyJson(lineId: 'line-1', cost: '80.000'),
        ),
      },
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');
    await tester.enterText(find.byKey(const Key('purchase-line-qty')), '2');
    await tester.pump();
    await tester.enterText(
      find.byKey(const Key('purchase-line-selling-price')),
      '',
    );
    await tester.pump();

    await tester.tap(find.byKey(const Key('purchase-line-submit')));
    await tester.pumpAndSettle();
    expect(_staged, isNotNull);
    expect(_staged!.sellingPrice, isNull);
    expect(_staged!.toPayload().containsKey('selling_price'), isFalse);
  });

  testWidgets('history button opens the read-only history dialog',
      (tester) async {
    final dio = MockDio();
    final rows = [
      _historyJson(lineId: 'line-2', cost: '95.000', supplier: 'Beta'),
      _historyJson(lineId: 'line-1', cost: '80.000', supplier: 'Alpha SARL'),
    ];
    _stub(
      dio,
      products: [_productJson('prod-1', 'Lait')],
      intelByProduct: {
        'prod-1': _intelJson(
          currentPrice: '150.000',
          latest: rows.first,
          items: rows,
          total: 2,
        ),
      },
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');
    await tester.tap(find.byKey(const Key('purchase-line-history')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('purchase-history-dialog')), findsOneWidget);
    expect(find.byKey(const Key('purchase-history-table')), findsOneWidget);
    expect(find.byKey(const Key('purchase-history-empty')), findsNothing);
    // Newest first, as served (scoped to the history dialog: the line
    // editor behind it also shows its product's latest supplier).
    final inHistory = find.descendant(
      of: find.byKey(const Key('purchase-history-dialog')),
      matching: find.text('Beta'),
    );
    expect(inHistory, findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('purchase-history-dialog')),
        matching: find.text('Alpha SARL'),
      ),
      findsOneWidget,
    );
    expect(find.text('1 / 1'), findsOneWidget);

    await tester.tap(find.byKey(const Key('purchase-history-close')));
    await tester.pumpAndSettle();
    // Still inside the invoice workflow: the line dialog is back.
    expect(find.byKey(const Key('purchase-line-dialog')), findsOneWidget);
  });

  testWidgets('history dialog shows an explicit empty state', (tester) async {
    final dio = MockDio();
    _stub(dio, intelByProduct: {'prod-1': _intelJson(currentPrice: null)});
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
          credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
          localeProvider
              .overrideWith((_) => LocaleNotifier()..setLocale(AppLocale.en)),
        ],
        child: MaterialApp(
          home: Builder(
            builder: (context) => ElevatedButton(
              key: const Key('open-history'),
              onPressed: () => showPurchaseHistoryDialog(
                context,
                productId: 'prod-1',
                productName: 'Lait',
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open-history')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('purchase-history-empty')), findsOneWidget);
    expect(
      find.text(AppStrings.t('purchase_history_empty', 'en')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('purchase-history-table')), findsNothing);
  });

  testWidgets('Arabic RTL renders the intelligence card without overflow',
      (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [_productJson('prod-1', 'حليب')],
      intelByProduct: {
        'prod-1': _intelJson(
          currentPrice: '150.000',
          latest: _historyJson(lineId: 'line-1', cost: '180.000'),
        ),
      },
    );
    await _pumpLineDialog(
      tester,
      dio: dio,
      locale: AppLocale.ar,
      direction: TextDirection.rtl,
    );
    await _pick(tester, 'prod-1');
    await tester.enterText(find.byKey(const Key('purchase-line-qty')), '10');
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('purchase-line-intel')), findsOneWidget);
    expect(
      find.text(AppStrings.t('last_purchase_cost', 'ar')),
      findsOneWidget,
    );
  });

  testWidgets('a package purchase suggests the base-unit cost, not the box price',
      (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [_productJson('prod-1', 'Lait')],
      intelByProduct: {
        'prod-1': _intelJson(
          currentPrice: '150.000',
          latest: _historyJson(
            lineId: 'line-1',
            cost: '2400.000',
            quantity: '2',
            multiplier: '12',
            purchaseUnit: 'Box',
            baseCost: '200.000',
          ),
        ),
      },
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');

    // 2 400 per box must never be typed as a per-piece cost.
    expect(_field(tester, 'purchase-line-cost'), '200');
    // The card still shows the document figure WITH its unit.
    expect(find.textContaining('2 400'), findsWidgets);
    expect(find.textContaining('Box'), findsWidgets);
  });

  testWidgets('choosing a package recomputes the untouched suggestion',
      (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [_productJson('prod-1', 'Lait')],
      purchaseUnits: [
        {
          'id': 'unit-box',
          'product_id': 'prod-1',
          'name': 'Box',
          'unit_type': 'piece',
          'multiplier': '12',
          'is_default': false,
          'is_archived': false,
        },
      ],
      intelByProduct: {
        'prod-1': _intelJson(
          latest: _historyJson(
            lineId: 'line-1',
            cost: '2400.000',
            multiplier: '12',
            purchaseUnit: 'Box',
            baseCost: '200.000',
          ),
        ),
      },
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');
    expect(_field(tester, 'purchase-line-cost'), '200');

    await _openDropdown(tester, 'purchase-line-unit');
    await tester.tap(find.text('Box ×12').last);
    await tester.pumpAndSettle();

    // 200 per piece becomes 2 400 per box — the number is not reinterpreted.
    expect(_field(tester, 'purchase-line-cost'), '2400');
  });

  testWidgets("selecting a variant loads that variant's own latest cost",
      (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [_productJson('prod-1', 'Lait')],
      variants: [
        {
          'id': 'var-red',
          'product_id': 'prod-1',
          'name': 'Rouge',
          'quantity': '0',
          'is_archived': false,
        },
        {
          'id': 'var-blue',
          'product_id': 'prod-1',
          'name': 'Bleu',
          'quantity': '0',
          'is_archived': false,
        },
      ],
      intelByProduct: {
        'prod-1': _intelJson(
          latest: _historyJson(lineId: 'line-1', cost: '50.000'),
        ),
      },
      intelByVariant: {
        'var-blue': _intelJson(
          currentPrice: '260.000',
          latest: _historyJson(lineId: 'line-2', cost: '210.000'),
        ),
      },
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');
    expect(_field(tester, 'purchase-line-cost'), '50');

    await _openDropdown(tester, 'purchase-line-variant');
    await tester.tap(find.text('Bleu').last);
    await tester.pumpAndSettle();

    expect(_field(tester, 'purchase-line-cost'), '210');
    expect(_field(tester, 'purchase-line-selling-price'), '260');
  });

  // ── The exact reported scenario: product 21001 ──────────────────────
  testWidgets('21001: cost 180 and price 250 are prefilled with 70 / 28%',
      (tester) async {
    final dio = MockDio();
    const invoice = 'PUR-20261130-220857-431-b619';
    _stub(
      dio,
      products: [_productJson('prod-21001', '21001', price: '250.000')],
      intelByProduct: {
        'prod-21001': _intelJson(
          currentPrice: '250.000',
          latest: _historyJson(
            lineId: 'l-21001',
            cost: '180.000',
            supplier: 'mohamed',
            invoice: invoice,
            date: '2026-11-30T22:08:57Z',
          ),
          items: [
            _historyJson(
              lineId: 'l-21001',
              cost: '180.000',
              supplier: 'mohamed',
              invoice: invoice,
              date: '2026-11-30T22:08:57Z',
            ),
          ],
          total: 1,
        ),
      },
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-21001');

    final currency = AppStrings.t('currency', 'en');
    final unit = AppStrings.unitLabel('piece', 'en');

    // Both editable fields are really populated.
    expect(_field(tester, 'purchase-line-cost'), '180');
    expect(_field(tester, 'purchase-line-selling-price'), '250');

    // Latest purchase: supplier, date, invoice, unit and current price.
    expect(_infoValue(tester, 'purchase-line-last-supplier'), 'mohamed');
    expect(_infoValue(tester, 'purchase-line-last-date'), '30/11/2026');
    expect(_infoValue(tester, 'purchase-line-last-invoice'), invoice);
    expect(_infoValue(tester, 'purchase-line-last-unit'), unit);
    expect(
      _infoValue(tester, 'purchase-line-current-price'),
      '250 $currency',
    );

    // Profit 70 and gross margin 28.0%.
    expect(
      _infoValue(tester, 'purchase-line-profit'),
      '+70 $currency / $unit',
    );
    expect(_infoValue(tester, 'purchase-line-margin'), '28.0%');

    // The history button is visible without scrolling the dialog.
    expect(find.byKey(const Key('purchase-line-history')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('profit and margin recompute live on cost and price edits',
      (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [_productJson('prod-1', 'Lait', price: '250.000')],
      intelByProduct: {
        'prod-1': _intelJson(
          currentPrice: '250.000',
          latest: _historyJson(lineId: 'l1', cost: '180.000'),
        ),
      },
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');
    final currency = AppStrings.t('currency', 'en');
    final unit = AppStrings.unitLabel('piece', 'en');
    expect(_infoValue(tester, 'purchase-line-margin'), '28.0%');

    // Cost 200 → profit 50, margin 20%.
    await tester.enterText(find.byKey(const Key('purchase-line-cost')), '200');
    await tester.pump();
    expect(
      _infoValue(tester, 'purchase-line-profit'),
      '+50 $currency / $unit',
    );
    expect(_infoValue(tester, 'purchase-line-margin'), '20.0%');

    // Selling price 300 → profit 100, margin 33.3%.
    await tester.enterText(
      find.byKey(const Key('purchase-line-selling-price')),
      '300',
    );
    await tester.pump();
    expect(
      _infoValue(tester, 'purchase-line-profit'),
      '+100 $currency / $unit',
    );
    expect(_infoValue(tester, 'purchase-line-margin'), '33.3%');
  });

  testWidgets('a price below cost shows a negative profit', (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [_productJson('prod-1', 'Lait', price: '250.000')],
      intelByProduct: {
        'prod-1': _intelJson(
          currentPrice: '250.000',
          latest: _historyJson(lineId: 'l1', cost: '180.000'),
        ),
      },
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');
    await tester.enterText(
      find.byKey(const Key('purchase-line-selling-price')),
      '150',
    );
    await tester.pump();

    final currency = AppStrings.t('currency', 'en');
    final unit = AppStrings.unitLabel('piece', 'en');
    expect(
      _infoValue(tester, 'purchase-line-profit'),
      '−30 $currency / $unit',
    );
    expect(_infoValue(tester, 'purchase-line-margin'), '-20.0%');
  });

  testWidgets('no selling price never divides by zero', (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [_productJson('prod-1', 'Lait', price: '0.000')],
      intelByProduct: {
        'prod-1': _intelJson(
          currentPrice: null,
          latest: _historyJson(lineId: 'l1', cost: '180.000'),
        ),
      },
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');

    expect(
      find.byKey(const Key('purchase-line-profit-unavailable')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('purchase-line-margin')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a package cost is converted before the profit is computed',
      (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [_productJson('prod-1', 'Lait', price: '250.000')],
      purchaseUnits: [
        {
          'id': 'unit-box',
          'product_id': 'prod-1',
          'name': 'Box',
          'unit_type': 'piece',
          'multiplier': '12',
          'is_default': true,
          'is_archived': false,
        },
      ],
      intelByProduct: {
        'prod-1': _intelJson(
          currentPrice: '250.000',
          latest: _historyJson(lineId: 'l1', cost: '180.000'),
        ),
      },
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');
    await _openDropdown(tester, 'purchase-line-unit');
    await tester.tap(find.text('Box ×12').last);
    await tester.pumpAndSettle();

    // 180 per piece → 2 160 per box; the base profit stays 70.
    expect(_field(tester, 'purchase-line-cost'), '2160');
    final currency = AppStrings.t('currency', 'en');
    final unit = AppStrings.unitLabel('piece', 'en');
    expect(
      _infoValue(tester, 'purchase-line-profit'),
      '+70 $currency / $unit',
    );
    expect(_infoValue(tester, 'purchase-line-margin'), '28.0%');
  });

  testWidgets('a failed lookup keeps the card, the history button and retry',
      (tester) async {
    final dio = MockDio();
    _stub(
      dio,
      products: [_productJson('prod-1', 'Lait', price: '250.000')],
      failHistory: true,
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');

    // The exact defect: a 500 used to remove the whole card, the button and
    // any hint about the empty fields.
    expect(find.byKey(const Key('purchase-line-intel')), findsOneWidget);
    expect(find.byKey(const Key('purchase-line-intel-error')), findsOneWidget);
    expect(find.byKey(const Key('purchase-line-intel-retry')), findsOneWidget);
    expect(find.byKey(const Key('purchase-line-history')), findsOneWidget);
    // No previous product's numbers are invented.
    expect(_field(tester, 'purchase-line-cost'), '');
    expect(_field(tester, 'purchase-line-selling-price'), '');
  });

  testWidgets('the history dialog scopes to the selected variant and unit',
      (tester) async {
    final dio = MockDio();
    final rows = [
      _historyJson(
        lineId: 'line-2',
        cost: '2400.000',
        quantity: '2',
        supplier: 'Beta',
        multiplier: '12',
        purchaseUnit: 'Box',
        baseCost: '200.000',
      ),
    ];
    _stub(
      dio,
      products: [_productJson('prod-1', 'Lait')],
      variants: [
        {
          'id': 'var-blue',
          'product_id': 'prod-1',
          'name': 'Bleu',
          'quantity': '0',
          'is_archived': false,
        },
      ],
      intelByProduct: {
        'prod-1': _intelJson(latest: _historyJson(lineId: 'l1')),
      },
      intelByVariant: {
        'var-blue': _intelJson(
          currentPrice: '260.000',
          latest: rows.first,
          items: rows,
          total: 1,
        ),
      },
    );
    await _pumpLineDialog(tester, dio: dio);
    await _pick(tester, 'prod-1');
    await _openDropdown(tester, 'purchase-line-variant');
    await tester.tap(find.text('Bleu').last);
    await tester.pumpAndSettle();

    final historyButton = find.byKey(const Key('purchase-line-history'));
    await tester.ensureVisible(historyButton);
    await tester.pumpAndSettle();
    await tester.tap(historyButton);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('purchase-history-dialog')), findsOneWidget);

    // Scoped to the variant, not the whole product.
    expect(
      _historyQueries.any((q) => q['variant_id'] == 'var-blue'),
      isTrue,
    );
    // Unit and conversion columns are shown.
    final inHistory = find.byKey(const Key('purchase-history-dialog'));
    expect(
      find.descendant(
        of: inHistory,
        matching: find.text(AppStrings.unitLabel('Box', 'en')),
      ),
      findsWidgets,
    );
    expect(
      find.descendant(
        of: inHistory,
        matching: find.textContaining(formatMoney('200.000')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: inHistory,
        matching: find.textContaining(formatMoney('2400.000')),
      ),
      findsOneWidget,
    );
  });
}
