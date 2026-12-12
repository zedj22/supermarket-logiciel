// Bulk purchase UX — the four improvements requested after the first
// review of the live Arabic dialog.
//
// Contracts covered here:
// - the quantity autofill checkbox starts unchecked and quantity fields are
//   empty; enabling it fills EVERY line from that line's OWN current stock
//   (including a real `0`), disabling clears them, and a manual edit is only
//   overwritten by the next explicit "fill" action;
// - switching autofill never touches unit cost, selling price, the per-line
//   stock switch, the supplier or the note;
// - "Add all products to stock" starts checked, selects/clears every
//   staged line, and the per-line changes keep it accurate (checked only
//   when ALL lines are checked); newly added lines follow the global intent;
// - each line opens the shared read-only purchase history dialog for its OWN
//   product, which shows whether the line affected inventory, and closing it
//   preserves every staged value;
// - Select All in the picker selects the CURRENT loaded search results only,
//   keeps earlier picks across searches, never duplicates an already-staged
//   product, and Confirm appends in pick order;
// - the Arabic RTL layout with both global controls renders without
//   overflow.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/purchases/bulk_purchase_dialog.dart';
import 'package:supermarket_pos/features/purchases/purchase_multi_picker.dart';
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
  String price = '150.000',
  String cost = '100.000',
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

/// Everything the dialog asked the server, so the tests can prove the
/// requests were scoped to the right product / search rather than merely
/// rendering plausible text.
class _Captured {
  final List<Map<String, dynamic>> posted = [];
  final List<Map<String, dynamic>> history = [];
  final List<String> searches = [];
}

MockDio _dio(
  _Captured captured, {
  required List<Map<String, dynamic>> Function(String query) search,
  Map<String, dynamic>? historyBody,
}) {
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
    if (path.contains('/purchases/history')) {
      captured.history.add(Map<String, dynamic>.from(params));
      return ok(
        path,
        historyBody ??
            {
              'product_id': params['product_id'],
              'product_unit': 'piece',
              'items': <dynamic>[],
              'total': 0,
              'page': 1,
              'page_size': 25,
              'pages': 1,
            },
      );
    }
    if (path.contains('/products/search')) {
      final query = (params['q'] as String?) ?? '';
      captured.searches.add(query);
      final items = search(query);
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
      final query = (body['search'] as String?) ?? '';
      captured.searches.add(query);
      final items = search(query);
      return ok(path, {
        'items': items,
        'total': items.length,
        'page': 1,
        'page_size': 50,
        'pages': 1,
      });
    }
    if (path.contains('/purchases')) {
      captured.posted.add(Map<String, dynamic>.from(data as Map));
      return ok(path, {
        'id': 'purchase-1',
        'invoice_number': 'PUR-UX-1',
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
  return dio;
}

Future<void> _pumpDialog(
  WidgetTester tester, {
  required MockDio dio,
  AppLocale locale = AppLocale.en,
  TextDirection direction = TextDirection.ltr,
}) async {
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

bool _lineStock(WidgetTester tester, int index) => tester
    .widget<CheckboxListTile>(
      find.byKey(Key('bulk-purchase-line-stock-$index')),
    )
    .value!;

bool _globalStock(WidgetTester tester) => tester
    .widget<Checkbox>(find.byKey(const Key('bulk-purchase-stock-all')))
    .value!;

bool _globalFill(WidgetTester tester) => tester
    .widget<Checkbox>(find.byKey(const Key('bulk-purchase-fill-qty')))
    .value!;

String _pickerCount(WidgetTester tester) =>
    tester
        .widget<Text>(
          find.byKey(const Key('purchase-product-multi-picker-count')),
        )
        .data!;

/// Number of staged lines, read from the global switch's `checked / total`
/// counter (the line list is lazy, so an off-screen card is not in the tree).
int _stagedCount(WidgetTester tester) {
  final raw = tester
      .widget<Text>(find.byKey(const Key('bulk-purchase-stock-all-count')))
      .data!;
  return int.parse(raw.split('/').last.trim());
}

/// Brings one line card into view (the list only builds visible cards).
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
    // `.first` is the ListView's own scrollable: the line fields each wrap
    // their own Scrollable, so an unqualified descendant finder matches
    // several widgets.
    scrollable: find
        .descendant(
          of: find.byKey(const Key('bulk-purchase-lines')),
          matching: find.byType(Scrollable),
        )
        .first,
  );
  await tester.pumpAndSettle();
}

Future<void> _tapLineStock(WidgetTester tester, int index) async {
  await _scrollToLine(tester, index);
  await tester.tap(find.byKey(Key('bulk-purchase-line-stock-$index')));
  await tester.pumpAndSettle();
}

void main() {
  test('stockQuantityText renders each catalog value plainly', () {
    expect(stockQuantityText('12.000'), '12');
    expect(stockQuantityText('3.500'), '3.5');
    expect(stockQuantityText('0.000'), '0');
    expect(stockQuantityText('2.125'), '2.125');
    // Never negative, never another product's number: the value is parsed
    // from the line's OWN product only.
    expect(stockQuantityText('0'), '0');
  });

  testWidgets('quantity autofill is off, fills each line from its own stock, '
      'then clears', (tester) async {
    final captured = _Captured();
    final dio = _dio(
      captured,
      // Each product carries a DIFFERENT stock: autofill must never copy one
      // product's quantity onto another, and a real zero stays zero.
      search: (_) => [
        _product('prod-1', 'Lait', stock: '12.000'),
        _product('prod-2', 'Sel', stock: '0.000'),
      ],
    );
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1', 'prod-2']);

    // Off by default: no quantity is invented from stock.
    expect(_globalFill(tester), isFalse);
    expect(_field(tester, 'bulk-purchase-line-qty-0'), '');
    expect(_field(tester, 'bulk-purchase-line-qty-1'), '');

    await tester.tap(find.byKey(const Key('bulk-purchase-fill-qty')));
    await tester.pumpAndSettle();

    expect(_globalFill(tester), isTrue);
    expect(_field(tester, 'bulk-purchase-line-qty-0'), '12');
    // Zero stock is a real value, shown as 0 — not the other product's
    // figure and not an empty string.
    expect(_field(tester, 'bulk-purchase-line-qty-1'), '0');

    await tester.tap(find.byKey(const Key('bulk-purchase-fill-qty')));
    await tester.pumpAndSettle();

    expect(_globalFill(tester), isFalse);
    expect(_field(tester, 'bulk-purchase-line-qty-0'), '');
    expect(_field(tester, 'bulk-purchase-line-qty-1'), '');
  });

  testWidgets('autofill never touches cost, price, stock switch or note, and '
      'manual quantity edits stay predictable', (tester) async {
    final captured = _Captured();
    final dio = _dio(
      captured,
      search: (_) => [
        _product('prod-1', 'Lait', cost: '100.000', price: '150.000'),
        _product('prod-2', 'Farine', cost: '80.000', price: '120.000'),
      ],
    );
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1', 'prod-2']);

    await tester.enterText(
      find.byKey(const Key('bulk-purchase-note')),
      'livraison du matin',
    );
    // New lines are in stock by default; the autofill leaves that alone.
    expect(_lineStock(tester, 0), isTrue);
    expect(_lineStock(tester, 1), isTrue);

    // Manual entry BEFORE the fill is replaced — that is what "fill from
    // stock" means.
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '7',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('bulk-purchase-fill-qty')));
    await tester.pumpAndSettle();

    expect(_field(tester, 'bulk-purchase-line-qty-0'), '0');
    expect(_field(tester, 'bulk-purchase-line-qty-1'), '0');
    // Everything else survived the autofill.
    expect(_field(tester, 'bulk-purchase-line-cost-0'), '100');
    expect(_field(tester, 'bulk-purchase-line-cost-1'), '80');
    expect(_field(tester, 'bulk-purchase-line-price-0'), '150');
    expect(_field(tester, 'bulk-purchase-line-price-1'), '120');
    expect(_lineStock(tester, 0), isTrue);
    expect(_lineStock(tester, 1), isTrue);
    expect(_globalStock(tester), isTrue);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('bulk-purchase-note')))
          .controller!
          .text,
      'livraison du matin',
    );

    // A manual edit after the fill leaves the mode untouched; toggling off
    // clears and toggling on refills from stock again.
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '9',
    );
    await tester.pump();
    expect(_globalFill(tester), isTrue);
    expect(_field(tester, 'bulk-purchase-line-qty-0'), '9');

    await tester.tap(find.byKey(const Key('bulk-purchase-fill-qty')));
    await tester.pumpAndSettle();
    expect(_field(tester, 'bulk-purchase-line-qty-0'), '');
    expect(_field(tester, 'bulk-purchase-line-cost-0'), '100');

    await tester.tap(find.byKey(const Key('bulk-purchase-fill-qty')));
    await tester.pumpAndSettle();
    expect(_field(tester, 'bulk-purchase-line-qty-0'), '0');
    expect(_field(tester, 'bulk-purchase-line-price-0'), '150');
  });

  testWidgets('global stock switch selects and clears every staged line', (
    tester,
  ) async {
    final captured = _Captured();
    final dio = _dio(
      captured,
      search: (_) => [
        _product('prod-1', 'Lait'),
        _product('prod-2', 'Farine'),
      ],
    );
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1', 'prod-2']);

    // Checked by default: a new invoice adds every staged product to stock.
    expect(_globalStock(tester), isTrue);
    expect(_lineStock(tester, 0), isTrue);
    expect(_lineStock(tester, 1), isTrue);
    expect(
      tester
          .widget<Text>(find.byKey(const Key('bulk-purchase-stock-all-count')))
          .data,
      '2 / 2',
    );

    // One tap clears every line…
    await tester.tap(find.byKey(const Key('bulk-purchase-stock-all')));
    await tester.pumpAndSettle();
    expect(_globalStock(tester), isFalse);
    expect(_lineStock(tester, 0), isFalse);
    expect(_lineStock(tester, 1), isFalse);

    // …and another restores them all.
    await tester.tap(find.byKey(const Key('bulk-purchase-stock-all')));
    await tester.pumpAndSettle();
    expect(_globalStock(tester), isTrue);
    expect(_lineStock(tester, 0), isTrue);
    expect(_lineStock(tester, 1), isTrue);
  });

  testWidgets('individual changes keep the global switch accurate and new '
      'lines follow it', (tester) async {
    final captured = _Captured();
    final dio = _dio(
      captured,
      search: (_) => [
        _product('prod-1', 'Lait'),
        _product('prod-2', 'Farine'),
        _product('prod-3', 'Sel'),
      ],
    );
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1', 'prod-2']);

    // Every staged line is in stock by default.
    expect(_globalStock(tester), isTrue);

    // One line off => mixed => the global switch reads unchecked.
    await _tapLineStock(tester, 0);
    expect(_lineStock(tester, 0), isFalse);
    expect(_globalStock(tester), isFalse);

    // All checked again => checked again.
    await _tapLineStock(tester, 0);
    expect(_globalStock(tester), isTrue);

    // A product added while every line is checked keeps the invoice
    // consistently "all in stock" instead of silently flipping the switch.
    await _addProducts(tester, ['prod-3']);
    expect(_stagedCount(tester), 3);
    expect(_globalStock(tester), isTrue);
    await _scrollToLine(tester, 2);
    expect(_lineStock(tester, 2), isTrue);

    await _tapLineStock(tester, 2);
    expect(_globalStock(tester), isFalse);
  });

  testWidgets('purchase history opens for the right product and preserves the '
      'invoice', (tester) async {
    final captured = _Captured();
    final history = {
      'product_id': 'prod-2',
      'product_unit': 'piece',
      'items': [
        {
          'line_id': 'line-h1',
          'purchase_id': 'purchase-h1',
          'invoice_number': 'PUR-H-1',
          'status': 'received',
          'product_unit': 'piece',
          'quantity': '4.000',
          'unit_cost': '80.000',
          'line_total': '320.000',
          'selling_price': '120.000',
          'affects_inventory': false,
          'purchase_date': '2026-11-20T09:30:00',
        },
        {
          'line_id': 'line-h2',
          'purchase_id': 'purchase-h2',
          'invoice_number': 'PUR-H-2',
          'status': 'received',
          'product_unit': 'piece',
          'quantity': '6.000',
          'unit_cost': '85.000',
          'line_total': '510.000',
          'supplier_name': 'SARL Test',
          'affects_inventory': true,
          'purchase_date': '2026-11-10T08:00:00',
        },
      ],
      'total': 2,
      'page': 1,
      'page_size': 25,
      'pages': 1,
    };
    final dio = _dio(
      captured,
      search: (_) => [
        _product('prod-1', 'Lait', cost: '100.000', price: '150.000'),
        _product('prod-2', 'Farine', cost: '80.000', price: '120.000'),
      ],
      historyBody: history,
    );
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1', 'prod-2']);

    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '2',
    );
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-cost-0')),
      '105',
    );
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-price-0')),
      '160',
    );
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-note')),
      'commande',
    );
    // Line 0 stays in stock (default); line 1 is opted out, so the history
    // table can report both effects.
    await _tapLineStock(tester, 1);

    await tester.tap(find.byKey(const Key('bulk-purchase-line-history-1')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('purchase-history-dialog')), findsOneWidget);
    expect(captured.history, hasLength(1));
    expect(captured.history.single['product_id'], 'prod-2');
    expect(captured.history.single.containsKey('variant_id'), isFalse);
    expect(find.text('Farine'), findsWidgets);
    // The read-only table reports the per-line stock effect.
    expect(find.text('No'), findsWidgets);
    expect(find.text('Yes'), findsWidgets);
    // A supplier-less line still renders (and does not invent a supplier).
    expect(find.text('No supplier'), findsWidgets);

    await tester.tap(find.byKey(const Key('purchase-history-close')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('purchase-history-dialog')), findsNothing);
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
    expect(_field(tester, 'bulk-purchase-line-qty-0'), '2');
    expect(_field(tester, 'bulk-purchase-line-cost-0'), '105');
    expect(_field(tester, 'bulk-purchase-line-price-0'), '160');
    expect(_field(tester, 'bulk-purchase-line-cost-1'), '80');
    expect(_lineStock(tester, 0), isTrue);
    expect(_lineStock(tester, 1), isFalse);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('bulk-purchase-note')))
          .controller!
          .text,
      'commande',
    );
    // History is read-only: nothing was posted by opening it.
    expect(captured.posted, isEmpty);
  });

  testWidgets('Select All selects the current search results and keeps '
      'earlier picks', (tester) async {
    final captured = _Captured();
    final dio = _dio(
      captured,
      search: (query) => query == 'f'
          ? [
              _product('prod-10', 'Farine fine'),
              _product('prod-11', 'Farine complète'),
            ]
          : [
              _product('prod-1', 'Lait'),
              _product('prod-2', 'Eau'),
              _product('prod-3', 'Sel'),
            ],
    );
    await _pumpDialog(tester, dio: dio);

    await tester.tap(find.byKey(const Key('bulk-purchase-add-products')));
    await tester.pumpAndSettle();

    // All three LOADED results are selected.
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-select-all')),
    );
    await tester.pumpAndSettle();
    expect(_pickerCount(tester), '3');
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const Key('purchase-product-multi-picker-select-all')),
          )
          .value,
      isTrue,
    );

    // A search narrows the visible set; earlier picks are NOT discarded.
    await tester.enterText(
      find.byKey(const Key('purchase-product-multi-picker-search')),
      'f',
    );
    await tester.pump(kPurchaseMultiPickerDebounce);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('purchase-product-multi-option-prod-1')),
      findsNothing,
    );
    expect(_pickerCount(tester), '3');
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const Key('purchase-product-multi-picker-select-all')),
          )
          .value,
      isFalse,
    );
    expect(
      tester
          .widget<Text>(
            find.byKey(const Key('purchase-product-multi-picker-scope')),
          )
          .data,
      contains('2'),
    );

    // Select All now applies ONLY to the two visible matches.
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-select-all')),
    );
    await tester.pumpAndSettle();
    expect(_pickerCount(tester), '5');

    // Deselecting one row unchecks Select All again.
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-option-prod-10')),
    );
    await tester.pumpAndSettle();
    expect(_pickerCount(tester), '4');
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const Key('purchase-product-multi-picker-select-all')),
          )
          .value,
      isFalse,
    );

    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-confirm')),
    );
    await tester.pumpAndSettle();

    // Confirm appended every pick in order: the first search's products,
    // then the second search's.
    expect(_stagedCount(tester), 4);
    expect(
      tester
          .widget<Text>(find.byKey(const Key('bulk-purchase-line-name-0')))
          .data,
      'Lait',
    );
    await _scrollToLine(tester, 3);
    expect(
      tester
          .widget<Text>(find.byKey(const Key('bulk-purchase-line-name-3')))
          .data,
      'Farine complète',
    );
  });

  testWidgets('Select All ignores products already staged on the invoice', (
    tester,
  ) async {
    final captured = _Captured();
    final all = [
      _product('prod-1', 'Lait'),
      _product('prod-2', 'Farine'),
      _product('prod-3', 'Sel'),
    ];
    final dio = _dio(captured, search: (_) => all);
    await _pumpDialog(tester, dio: dio);

    // Two lines are staged by hand.
    await _addProducts(tester, ['prod-1', 'prod-2']);
    expect(_stagedCount(tester), 2);

    // Reopening the picker cannot offer the staged products again, so Select
    // All can only add the one remaining product — never a duplicate line.
    await tester.tap(find.byKey(const Key('bulk-purchase-add-products')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('purchase-product-multi-option-prod-1')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('purchase-product-multi-option-prod-2')),
      findsNothing,
    );
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-select-all')),
    );
    await tester.pumpAndSettle();
    expect(_pickerCount(tester), '1');
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-confirm')),
    );
    await tester.pumpAndSettle();

    // Exactly one line was added — no duplicate of an already-staged
    // product ever appears.
    expect(_stagedCount(tester), 3);
  });

  testWidgets('picker open/search/confirm/cancel never resets staged edits', (
    tester,
  ) async {
    final captured = _Captured();
    final dio = _dio(
      captured,
      search: (query) => query == 'f'
          ? [_product('prod-2', 'Farine')]
          : [_product('prod-1', 'Lait'), _product('prod-2', 'Farine')],
    );
    await _pumpDialog(tester, dio: dio);
    await _addProducts(tester, ['prod-1']);
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '3',
    );
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-cost-0')),
      '111',
    );
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-price-0')),
      '199',
    );
    // The single line is in stock by default.

    // A cancelled picker session (with a search) leaves the line untouched.
    await tester.tap(find.byKey(const Key('bulk-purchase-add-products')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('purchase-product-multi-picker-search')),
      'f',
    );
    await tester.pump(kPurchaseMultiPickerDebounce);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-cancel')),
    );
    await tester.pumpAndSettle();

    expect(_field(tester, 'bulk-purchase-line-qty-0'), '3');
    expect(_field(tester, 'bulk-purchase-line-cost-0'), '111');
    expect(_field(tester, 'bulk-purchase-line-price-0'), '199');
    expect(_lineStock(tester, 0), isTrue);

    // Confirming a later session only APPENDS; earlier edits survive.
    await _addProducts(tester, ['prod-2']);
    expect(_stagedCount(tester), 2);
    expect(_field(tester, 'bulk-purchase-line-qty-0'), '3');
    expect(_field(tester, 'bulk-purchase-line-cost-0'), '111');
    expect(_field(tester, 'bulk-purchase-line-price-0'), '199');
    expect(_lineStock(tester, 0), isTrue);
    // The only staged line was checked, so the global intent was "all in
    // stock" and the addition follows it.
    expect(_lineStock(tester, 1), isTrue);
  });

  testWidgets('picker with Select All fits a 1280x720 window', (tester) async {
    final captured = _Captured();
    final dio = _dio(
      captured,
      search: (_) => [
        for (var i = 0; i < 8; i++) _product('prod-$i', 'Produit $i'),
      ],
    );
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
          credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
          localeProvider.overrideWith(
            (_) => LocaleNotifier()..setLocale(AppLocale.ar),
          ),
        ],
        child: MaterialApp(
          home: Directionality(
            textDirection: TextDirection.rtl,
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
    await tester.tap(find.byKey(const Key('bulk-purchase-add-products')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('purchase-product-multi-picker-select-all')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Arabic RTL layout with both global controls has no overflow', (
    tester,
  ) async {
    final captured = _Captured();
    final dio = _dio(
      captured,
      search: (_) => [
        _product('prod-1', 'حليب', stock: '12.000'),
        _product('prod-2', 'فرينة', stock: '3.000'),
      ],
    );
    await _pumpDialog(
      tester,
      dio: dio,
      locale: AppLocale.ar,
      direction: TextDirection.rtl,
    );
    await _addProducts(tester, ['prod-1', 'prod-2']);

    await tester.tap(find.byKey(const Key('bulk-purchase-fill-qty')));
    await tester.pumpAndSettle();
    // Stock inclusion is checked by default.
    expect(_globalStock(tester), isTrue);

    expect(find.text('تعبئة الكمية بالمخزون الحالي'), findsOneWidget);
    expect(find.text('إضافة جميع المنتجات إلى المخزون'), findsOneWidget);
    expect(_field(tester, 'bulk-purchase-line-qty-0'), '12');
    expect(_lineStock(tester, 1), isTrue);
    expect(tester.takeException(), isNull);
  });
}
