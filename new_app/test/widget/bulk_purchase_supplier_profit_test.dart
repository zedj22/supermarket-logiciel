// Bulk purchase — supplier quick-add + per-line profit.
//
// Contracts covered here:
// - "+ Add Supplier" opens the EXISTING supplier form (same dialog/key as
//   the Suppliers screen), and a successful create closes it, selects the
//   new supplier in place, and preserves every staged line, quantity, cost,
//   selling price, payment amount and note;
// - cancelling that form changes nothing (still "No supplier", invoice
//   fields untouched, no POST /suppliers);
// - a rejected creation keeps the form open with its own error and leaves
//   the invoice untouched;
// - a second submit while the first is still saving posts only once;
// - every line shows `profit = selling − cost` and
//   `percentage = profit / cost × 100` in its own badge:
//   positive in the success green, below-cost negative in the error tone,
//   and `—` when the cost is empty, invalid or zero (no division by zero);
// - each line keeps its own independent figures;
// - the Arabic RTL layout at 1280×720 renders the supplier actions and the
//   profit badges without overflow.
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/core/colors.dart';
import 'package:supermarket_pos/core/strings.dart';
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

Map<String, dynamic> _supplier(String id, String name) => {
  'id': id,
  'name': name,
  'phone': null,
  'address': null,
  'email': null,
  'contact_person': null,
  'notes': null,
  'balance': '0.000',
  'is_archived': false,
  'created_at': '2026-01-01T00:00:00Z',
  'updated_at': '2026-01-01T00:00:00Z',
};

/// Everything the dialog sent, in order.
class _Captures {
  final List<Map<String, dynamic>> supplierPosts = [];
  final List<Map<String, dynamic>> purchasePosts = [];
}

MockDio _dio(
  _Captures captures, {
  List<Map<String, dynamic>>? products,
  bool failSupplier = false,
  Completer<void>? supplierGate,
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
    if (path.contains('/products/search')) {
      // A query only narrows by name; the fixture ignores it so every test
      // can stage the product it needs.
      final all = products ?? [_product('prod-1', 'Lait')];
      final q = ((params['q'] as String?) ?? '').trim().toLowerCase();
      final items = q.isEmpty
          ? all
          : all
                .where(
                  (p) =>
                      (p['name'] as String).toLowerCase().contains(q),
                )
                .toList();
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
    final data = Map<String, dynamic>.from(
      (invocation.namedArguments[#data] as Map?) ?? const {},
    );
    if (path.contains('/products/available') ||
        path.contains('/products/select-all')) {
      final all = products ?? [_product('prod-1', 'Lait')];
      final q = ((data['search'] as String?) ?? '').trim().toLowerCase();
      final items = q.isEmpty
          ? all
          : all
                .where(
                  (p) =>
                      (p['name'] as String).toLowerCase().contains(q),
                )
                .toList();
      return ok(path, {
        'items': items,
        'total': items.length,
        'page': 1,
        'page_size': 50,
        'pages': 1,
      });
    }
    if (path.endsWith('/suppliers')) {
      captures.supplierPosts.add(data);
      // Optional gate: holds the response open so a test can try a second
      // submit while the first is still in flight.
      if (supplierGate != null) await supplierGate.future;
      if (failSupplier) {
        throw DioException(
          requestOptions: RequestOptions(path: path),
          response: Response(
            requestOptions: RequestOptions(path: path),
            statusCode: 400,
            data: {'detail': 'supplier name already exists'},
          ),
        );
      }
      return ok(
        path,
        _supplier('sup-new', (data['name'] as String?) ?? 'New supplier'),
        status: 201,
      );
    }
    if (path.contains('/purchases')) {
      captures.purchasePosts.add(data);
      return ok(path, {
        'id': 'purchase-1',
        'invoice_number': 'PUR-QA-1',
        'status': 'received',
        'supplier_id': data['supplier_id'],
        'subtotal': '500',
        'discount': '0',
        'total': '500',
        'paid': '${data['paid'] ?? '0'}',
        'lines': <dynamic>[],
      }, status: 201);
    }
    if (path.endsWith('/products')) {
      return ok(
        path,
        _product('prod-new', '${data['name'] ?? 'New product'}'),
        status: 201,
      );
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

String _text(WidgetTester tester, String key) =>
    tester.widget<Text>(find.byKey(Key(key))).data!;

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

/// Stages the given products and types a quantity into every line.
Future<void> _stage(
  WidgetTester tester,
  List<String> ids, {
  String qty = '10',
}) async {
  await _addProducts(tester, ids);
  for (var i = 0; i < ids.length; i++) {
    await _scrollToLine(tester, i);
    await tester.enterText(
      find.byKey(Key('bulk-purchase-line-qty-$i')),
      qty,
    );
    await tester.pumpAndSettle();
  }
}

void main() {
  group('supplier quick-add', () {
    testWidgets(
      '+ Add Supplier opens the existing form and selects the created '
      'supplier without losing the invoice',
      (tester) async {
        final captures = _Captures();
        await _pumpDialog(tester, dio: _dio(captures));
        await _stage(tester, ['prod-1']);

        await tester.enterText(
          find.byKey(const Key('bulk-purchase-paid')),
          '200',
        );
        await tester.enterText(
          find.byKey(const Key('bulk-purchase-note')),
          'keep me',
        );
        await tester.pumpAndSettle();

        // The button lives in the supplier row, next to Select.
        expect(
          find.byKey(const Key('bulk-purchase-quick-add-supplier')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('bulk-purchase-quick-add-supplier')),
        );
        await tester.pumpAndSettle();

        // The SAME supplier form used by the Suppliers screen.
        expect(find.byKey(const Key('supplier-form-dialog')), findsOneWidget);
        expect(
          find.byKey(const Key('supplier-name-field')),
          findsOneWidget,
        );

        await tester.enterText(
          find.byKey(const Key('supplier-name-field')),
          'Grossiste Alpha',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('supplier-form-submit')));
        await tester.pumpAndSettle();

        // Form closed, supplier selected in place...
        expect(find.byKey(const Key('supplier-form-dialog')), findsNothing);
        expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
        expect(
          _text(tester, 'bulk-purchase-supplier'),
          'Grossiste Alpha',
        );
        // ...and every entered value survived.
        expect(_field(tester, 'bulk-purchase-line-qty-0'), '10');
        expect(_field(tester, 'bulk-purchase-paid'), '200');
        expect(_field(tester, 'bulk-purchase-note'), 'keep me');

        expect(captures.supplierPosts, hasLength(1));
        expect(captures.supplierPosts.single['name'], 'Grossiste Alpha');

        // The invoice now carries that supplier.
        await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
        await tester.pumpAndSettle();
        expect(captures.purchasePosts, hasLength(1));
        expect(captures.purchasePosts.single['supplier_id'], 'sup-new');
        expect(captures.purchasePosts.single['paid'], '200');
      },
    );

    testWidgets('cancelling the supplier form changes nothing', (tester) async {
      final captures = _Captures();
      await _pumpDialog(tester, dio: _dio(captures));
      await _stage(tester, ['prod-1']);
      await tester.enterText(
        find.byKey(const Key('bulk-purchase-paid')),
        '150',
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const Key('bulk-purchase-quick-add-supplier')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('supplier-form-dialog')), findsOneWidget);

      await tester.tap(find.byKey(const Key('supplier-form-cancel')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('supplier-form-dialog')), findsNothing);
      expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
      expect(_text(tester, 'bulk-purchase-supplier'), 'No supplier');
      expect(_field(tester, 'bulk-purchase-line-qty-0'), '10');
      expect(_field(tester, 'bulk-purchase-paid'), '150');
      expect(captures.supplierPosts, isEmpty);
    });

    testWidgets('a rejected creation keeps the form open with its error', (
      tester,
    ) async {
      final captures = _Captures();
      await _pumpDialog(tester, dio: _dio(captures, failSupplier: true));
      await _stage(tester, ['prod-1']);

      await tester.tap(
        find.byKey(const Key('bulk-purchase-quick-add-supplier')),
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('supplier-name-field')),
        'Doublon',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('supplier-form-submit')));
      await tester.pumpAndSettle();

      // The existing form reports its own failure and stays open.
      expect(find.byKey(const Key('supplier-form-dialog')), findsOneWidget);
      expect(find.byKey(const Key('supplier-form-error')), findsOneWidget);

      // Backing out leaves the invoice exactly as it was.
      await tester.tap(find.byKey(const Key('supplier-form-cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
      expect(_text(tester, 'bulk-purchase-supplier'), 'No supplier');
      expect(_field(tester, 'bulk-purchase-line-qty-0'), '10');
      expect(captures.supplierPosts, hasLength(1));
    });

    testWidgets('a second submit while saving posts the supplier once', (
      tester,
    ) async {
      final captures = _Captures();
      final gate = Completer<void>();
      await _pumpDialog(
        tester,
        dio: _dio(captures, supplierGate: gate),
      );

      await tester.tap(
        find.byKey(const Key('bulk-purchase-quick-add-supplier')),
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('supplier-name-field')),
        'Unique',
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('supplier-form-submit')));
      await tester.pump();
      // Still in flight: the form's own button is disabled, so this tap does
      // nothing (and the bulk dialog is behind a modal barrier).
      await tester.tap(find.byKey(const Key('supplier-form-submit')));
      await tester.pump();

      gate.complete();
      await tester.pumpAndSettle();

      expect(captures.supplierPosts, hasLength(1));
      expect(find.byKey(const Key('supplier-form-dialog')), findsNothing);
      expect(_text(tester, 'bulk-purchase-supplier'), 'Unique');
    });
  });

  group('per-line profit', () {
    testWidgets('shows the cost-based profit amount and percentage', (
      tester,
    ) async {
      final captures = _Captures();
      await _pumpDialog(tester, dio: _dio(captures));
      await _stage(tester, ['prod-1']);

      // Cost 50, selling 80 -> +30 per unit, 60% markup on cost.
      expect(_text(tester, 'bulk-purchase-line-profit-amount-0'), '+30 DA');
      expect(_text(tester, 'bulk-purchase-line-profit-percent-0'), '60%');

      final context = tester.element(
        find.byKey(const Key('bulk-purchase-line-profit-percent-0')),
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const Key('bulk-purchase-line-profit-percent-0')),
            )
            .style
            ?.color,
        AppColors.success,
        reason: 'a positive profit uses the subtle success green',
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const Key('bulk-purchase-line-profit-amount-0')),
            )
            .style
            ?.color,
        AppColors.success,
      );

      // Editing the purchase cost recalculates immediately.
      await tester.enterText(
        find.byKey(const Key('bulk-purchase-line-cost-0')),
        '100',
      );
      await tester.pumpAndSettle();
      expect(_text(tester, 'bulk-purchase-line-profit-amount-0'), '−20 DA');
      expect(_text(tester, 'bulk-purchase-line-profit-percent-0'), '−20%');
      expect(
        tester
            .widget<Text>(
              find.byKey(const Key('bulk-purchase-line-profit-percent-0')),
            )
            .style
            ?.color,
        Theme.of(context).colorScheme.error,
        reason: 'a below-cost price is a warning, not a profit',
      );

      // Editing the selling price recalculates immediately too.
      await tester.enterText(
        find.byKey(const Key('bulk-purchase-line-cost-0')),
        '50',
      );
      await tester.enterText(
        find.byKey(const Key('bulk-purchase-line-price-0')),
        '100',
      );
      await tester.pumpAndSettle();
      expect(_text(tester, 'bulk-purchase-line-profit-amount-0'), '+50 DA');
      expect(_text(tester, 'bulk-purchase-line-profit-percent-0'), '100%');
    });

    testWidgets('an empty, invalid or zero cost shows a dash', (tester) async {
      final captures = _Captures();
      await _pumpDialog(tester, dio: _dio(captures));
      await _stage(tester, ['prod-1']);

      await tester.enterText(
        find.byKey(const Key('bulk-purchase-line-cost-0')),
        '',
      );
      await tester.pumpAndSettle();
      expect(_text(tester, 'bulk-purchase-line-profit-amount-0'), '—');
      expect(_text(tester, 'bulk-purchase-line-profit-percent-0'), '—');

      await tester.enterText(
        find.byKey(const Key('bulk-purchase-line-cost-0')),
        '0',
      );
      await tester.pumpAndSettle();
      expect(_text(tester, 'bulk-purchase-line-profit-amount-0'), '—');
      expect(_text(tester, 'bulk-purchase-line-profit-percent-0'), '—');

      // A missing selling price cannot yield a profit either.
      await tester.enterText(
        find.byKey(const Key('bulk-purchase-line-cost-0')),
        '50',
      );
      await tester.enterText(
        find.byKey(const Key('bulk-purchase-line-price-0')),
        '',
      );
      await tester.pumpAndSettle();
      expect(_text(tester, 'bulk-purchase-line-profit-amount-0'), '—');
    });

    testWidgets('each line keeps its own independent profit', (tester) async {
      final captures = _Captures();
      await _pumpDialog(
        tester,
        dio: _dio(
          captures,
          products: [
            _product('prod-1', 'Lait', price: '80.000', cost: '50.000'),
            _product('prod-2', 'Sucre', price: '25.000', cost: '10.000'),
          ],
        ),
      );
      await _stage(tester, ['prod-1', 'prod-2']);

      expect(_text(tester, 'bulk-purchase-line-profit-amount-0'), '+30 DA');
      expect(_text(tester, 'bulk-purchase-line-profit-percent-0'), '60%');
      expect(_text(tester, 'bulk-purchase-line-profit-amount-1'), '+15 DA');
      expect(_text(tester, 'bulk-purchase-line-profit-percent-1'), '150%');

      // Editing line 0 leaves line 1 alone.
      await tester.enterText(
        find.byKey(const Key('bulk-purchase-line-cost-0')),
        '20',
      );
      await tester.pumpAndSettle();
      await _scrollToLine(tester, 1);
      expect(_text(tester, 'bulk-purchase-line-profit-percent-0'), '300%');
      expect(_text(tester, 'bulk-purchase-line-profit-percent-1'), '150%');
    });

    testWidgets('Arabic RTL at 1280x720: no overflow in the row or badges', (
      tester,
    ) async {
      final captures = _Captures();
      await _pumpDialog(
        tester,
        dio: _dio(
          captures,
          products: [
            _product('prod-1', 'حليب', price: '80.000', cost: '50.000'),
            _product('prod-2', 'سكر', price: '25.000', cost: '10.000'),
          ],
        ),
        locale: AppLocale.ar,
        direction: TextDirection.rtl,
        size: const Size(1280, 720),
      );
      await _stage(tester, ['prod-1', 'prod-2']);

      expect(
        find.byKey(const Key('bulk-purchase-quick-add-supplier')),
        findsOneWidget,
      );
      expect(
        find.text(AppStrings.t('add_supplier', 'ar')),
        findsOneWidget,
      );
      await _scrollToLine(tester, 1);
      expect(
        find.byKey(const Key('bulk-purchase-line-profit-1')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });
}