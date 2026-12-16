// Reopen a saved purchase draft in the ORIGINAL purchase creation window.
//
// Contract covered:
// - Edit opens `BulkPurchaseDialog(draft: ...)` — the same creation window,
//   clearly marked as editing an existing draft;
// - every persisted field is restored (supplier, lines, product ids/names,
//   quantities, purchase units/conversions, costs, selling prices,
//   discount, paid, registers_payable, note, affects_inventory);
// - lines can be edited, removed and added; purchase unit can be changed;
// - Save Draft sends PUT /purchases/{id} to the SAME draft ID (never POST
//   create), with expected_version, and without receive/client_request_id;
// - Save & Receive updates the same draft then calls the existing receive
//   endpoint exactly once (double tap cannot double-finalize);
// - concurrency conflict / finalized-elsewhere / line-invalid errors are
//   shown and keep the draft intact;
// - normal new-purchase creation still uses POST with client_request_id.
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/purchases/bulk_purchase_dialog.dart';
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
  String price = '80.000',
  String cost = '50.000',
}) => {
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

Map<String, dynamic> _draftJson() => {
  'id': 'draft-1',
  'invoice_number': 'PUR-DRAFT-1',
  'status': 'draft',
  'supplier_id': 'sup-1',
  'supplier_name': 'Fournisseur A',
  'user_id': 'u-1',
  'subtotal': '3000.000',
  'discount': '100.000',
  'total': '2900.000',
  'paid': '500.000',
  'registers_payable': false,
  'note': 'Note initiale',
  'purchase_date': '2026-12-01T10:00:00Z',
  'created_at': '2026-12-01T10:00:00Z',
  'updated_at': '2026-12-01T10:05:00Z',
  'version': 7,
  'lines': [
    {
      'id': 'l-1',
      'product_id': 'prod-1',
      'product_name': 'Lait',
      'product_sku': 'L1',
      'product_barcode': '6130000000011',
      'product_unit': 'piece',
      'quantity': '10.000',
      'unit_cost': '100.000',
      'base_qty_equivalent': '10.000',
      'selling_price': '150.000',
      'line_total': '1000.000',
      'affects_inventory': true,
    },
    {
      'id': 'l-2',
      'product_id': 'prod-2',
      'product_name': 'Eau',
      'product_sku': null,
      'product_unit': 'piece',
      'purchase_unit_id': 'u-1',
      'purchase_unit_name': 'Carton',
      'unit_multiplier': '12.000',
      'quantity': '2.000',
      'unit_cost': '1000.000',
      'base_qty_equivalent': '24.000',
      'selling_price': '120.000',
      'line_total': '2000.000',
      'affects_inventory': false,
    },
  ],
};

class _Harness {
  _Harness({
    List<Map<String, dynamic>>? products,
    this.putGate,
    this.putErrorCode,
    this.putErrorStatus = 409,
    this.receiveFailures = 0,
  }) : products =
           products ??
           [
             _productJson(
               'prod-3',
               'Beurre',
               price: '200.000',
               cost: '120.000',
             ),
           ] {
    dio = MockDio();
    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(BaseOptions());
    when(
      () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
    ).thenAnswer(_get);
    when(() => dio.get(any())).thenAnswer(_get);
    when(() => dio.post(any(), data: any(named: 'data'))).thenAnswer(_post);
    when(() => dio.put(any(), data: any(named: 'data'))).thenAnswer(_put);
  }

  final List<Map<String, dynamic>> products;
  final Completer<Response<dynamic>>? putGate;
  final String? putErrorCode;
  final int putErrorStatus;
  int receiveFailures;
  final List<Map<String, dynamic>> creates = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> updates = <Map<String, dynamic>>[];
  final List<String> updatePaths = <String>[];
  final List<String> receives = <String>[];
  late final MockDio dio;

  Response<dynamic> _ok(String path, Object? data, {int status = 200}) =>
      Response(
        requestOptions: RequestOptions(path: path),
        statusCode: status,
        data: data,
      );

  Future<Response<dynamic>> _get(Invocation invocation) async {
    final path = invocation.positionalArguments.first as String? ?? '';
    if (path.contains('/products/search') || path.endsWith('/products')) {
      return _ok(path, {'items': products, 'total': products.length});
    }
    if (path.endsWith('/purchase-units')) {
      return _ok(path, {
        'items': [
          {
            'id': 'u-pack',
            'product_id': 'prod-1',
            'name': 'Pack',
            'unit_type': 'piece',
            'multiplier': '6',
            'is_archived': false,
          },
        ],
        'total': 1,
      });
    }
    return _ok(path, {'items': <dynamic>[], 'total': 0, 'pages': 1});
  }

  Future<Response<dynamic>> _post(Invocation invocation) async {
    final path = invocation.positionalArguments.first as String? ?? '';
    final raw = invocation.namedArguments[#data];
    final data = raw is Map ? Map<String, dynamic>.from(raw) : null;
    if (path.contains('/products/available') ||
        path.contains('/products/select-all')) {
      return _ok(path, {
        'items': products,
        'total': products.length,
        'page': 1,
        'page_size': 50,
        'pages': 1,
      });
    }
    if (path.endsWith('/receive')) {
      receives.add(path);
      if (receiveFailures > 0) {
        receiveFailures--;
        throw DioException(
          requestOptions: RequestOptions(path: path),
          type: DioExceptionType.badResponse,
          response: Response(
            requestOptions: RequestOptions(path: path),
            statusCode: 500,
            data: {
              'error': {
                'code': 'INTERNAL_ERROR',
                'message': 'temporary failure',
              },
            },
          ),
        );
      }
      return _ok(path, {
        ..._draftJson(),
        'status': 'received',
        'paid': '400.000',
      });
    }
    if (path.contains('/purchases')) {
      creates.add(data ?? <String, dynamic>{});
      return _ok(path, {
        ..._draftJson(),
        'id': 'new-1',
        'status': 'received',
      }, status: 201);
    }
    return _ok(path, {'ok': true});
  }

  Future<Response<dynamic>> _put(Invocation invocation) async {
    final path = invocation.positionalArguments.first as String? ?? '';
    final raw = invocation.namedArguments[#data];
    final data = raw is Map
        ? Map<String, dynamic>.from(raw)
        : <String, dynamic>{};
    if (putGate != null) {
      final response = await putGate!.future;
      if (response.statusCode != null && response.statusCode! >= 400) {
        throw DioException(
          requestOptions: RequestOptions(path: path),
          response: response,
          type: DioExceptionType.badResponse,
        );
      }
      updates.add(data);
      updatePaths.add(path);
      return response;
    }
    if (putErrorCode != null) {
      throw DioException(
        requestOptions: RequestOptions(path: path),
        type: DioExceptionType.badResponse,
        response: Response(
          requestOptions: RequestOptions(path: path),
          statusCode: putErrorStatus,
          data: {
            'error': {'code': putErrorCode, 'message': 'backend failure'},
          },
        ),
      );
    }
    updates.add(data);
    updatePaths.add(path);
    return _ok(path, {
      ..._draftJson(),
      'version': 8,
      'subtotal': '2880.000',
      'discount': data['discount'],
      'paid': data['paid'],
    });
  }
}

Future<void> _openDraft(
  WidgetTester tester,
  _Harness harness, {
  AppLocale locale = AppLocale.en,
}) async {
  tester.view.physicalSize = const Size(1440, 1050);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final draft = PurchaseModel.fromJson(_draftJson());
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: harness.dio)),
        credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
        localeProvider.overrideWith((_) => LocaleNotifier()..setLocale(locale)),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              key: const Key('open-draft'),
              onPressed: () => showBulkPurchaseDialog(context, draft: draft),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.byKey(const Key('open-draft')));
  await tester.pumpAndSettle();
}

String _field(WidgetTester tester, String key) =>
    tester.widget<TextField>(find.byKey(Key(key))).controller!.text;

bool _addsStock(WidgetTester tester, int index) => tester
    .widget<CheckboxListTile>(
      find.byKey(Key('bulk-purchase-line-stock-$index')),
    )
    .value!;

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('restores every draft field in the original purchase window', (
    tester,
  ) async {
    final harness = _Harness();
    await _openDraft(tester, harness);

    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
    expect(
      find.byKey(const Key('bulk-purchase-editing-draft')),
      findsOneWidget,
    );
    expect(find.text('Edit purchase draft'), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const Key('bulk-purchase-supplier'))).data,
      'Fournisseur A',
    );
    expect(_field(tester, 'bulk-purchase-line-qty-0'), '10');
    expect(_field(tester, 'bulk-purchase-line-cost-0'), '100');
    expect(_field(tester, 'bulk-purchase-line-price-0'), '150');
    expect(_addsStock(tester, 0), isTrue);
    expect(_field(tester, 'bulk-purchase-line-qty-1'), '2');
    expect(_field(tester, 'bulk-purchase-line-cost-1'), '1000');
    expect(_field(tester, 'bulk-purchase-line-price-1'), '120');
    expect(_addsStock(tester, 1), isFalse);
    expect(
      find.descendant(
        of: find.byKey(const Key('bulk-purchase-line-unit-1')),
        matching: find.textContaining('Carton'),
      ),
      findsOneWidget,
    );
    expect(_field(tester, 'bulk-purchase-discount'), '100');
    expect(_field(tester, 'bulk-purchase-paid'), '500');
    expect(_field(tester, 'bulk-purchase-note'), 'Note initiale');
    // registers_payable=false -> the opt-out checkbox shows checked.
    expect(
      tester
          .widget<CheckboxListTile>(
            find.byKey(const Key('bulk-purchase-no-payable')),
          )
          .value,
      isTrue,
    );
    // 3000 subtotal - 100 discount = 2900 invoice total.
    expect(
      tester
          .widget<Text>(find.byKey(const Key('bulk-purchase-total')))
          .data!
          .replaceAll(' ', ''),
      formatMoney('2900.000').replaceAll(' ', ''),
    );
  });

  testWidgets('edit lines + add + remove + unit change saves to SAME draft', (
    tester,
  ) async {
    final harness = _Harness();
    await _openDraft(tester, harness);

    // Change supplier link, line 0 values, discount, payment and note.
    await tester.tap(find.byKey(const Key('bulk-purchase-clear-supplier')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '8',
    );
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-cost-0')),
      '110',
    );
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-price-0')),
      '160',
    );
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-discount')),
      '50',
    );
    await tester.enterText(find.byKey(const Key('bulk-purchase-paid')), '400');
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-note')),
      'Note modifiée',
    );
    await tester.pumpAndSettle();

    // Change line 0's purchase unit to Pack ×6.
    await _tapVisible(
      tester,
      find.byKey(const Key('bulk-purchase-line-unit-0')),
    );
    expect(find.byKey(const Key('bulk-purchase-unit-picker')), findsOneWidget);
    await tester.tap(find.byKey(const Key('bulk-purchase-unit-option-u-pack')));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(const Key('bulk-purchase-line-unit-0')),
        matching: find.textContaining('Pack'),
      ),
      findsOneWidget,
    );

    // Remove line 1 (Carton line).
    await _tapVisible(
      tester,
      find.byKey(const Key('bulk-purchase-line-remove-1')),
    );
    expect(find.byKey(const Key('bulk-purchase-line-1')), findsNothing);

    // Add a new product line.
    await _tapVisible(
      tester,
      find.byKey(const Key('bulk-purchase-add-products')),
    );
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-option-prod-3')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-confirm')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('bulk-purchase-line-1')), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-1')),
      '5',
    );
    await tester.pumpAndSettle();

    // Save Draft: updates the SAME draft via PUT (no create, no receive).
    await tester.tap(find.byKey(const Key('bulk-purchase-save-draft')));
    await tester.pumpAndSettle();

    expect(harness.creates, isEmpty);
    expect(harness.receives, isEmpty);
    expect(harness.updatePaths, hasLength(1));
    expect(harness.updatePaths.single, '/api/v1/purchases/draft-1');
    final payload = harness.updates.single;
    expect(payload['expected_version'], 7);
    expect(payload['supplier_id'], isNull);
    expect(payload['discount'], '50');
    expect(payload['paid'], '400');
    expect(payload['registers_payable'], isFalse);
    expect(payload['note'], 'Note modifiée');
    expect(payload.containsKey('receive'), isFalse);
    expect(payload.containsKey('client_request_id'), isFalse);
    final lines = payload['lines'] as List<dynamic>;
    expect(lines, hasLength(2));
    final first = lines[0] as Map<String, dynamic>;
    expect(first['product_id'], 'prod-1');
    expect(first['quantity'], '8');
    expect(first['unit_cost'], '110');
    expect(first['selling_price'], '160');
    expect(first['purchase_unit_id'], 'u-pack');
    final second = lines[1] as Map<String, dynamic>;
    expect(second['product_id'], 'prod-3');
    expect(second['quantity'], '5');
    expect(second['unit_cost'], '120');
    expect(second['selling_price'], '200');
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsNothing);
  });

  testWidgets('reopening after save restores the updated draft values', (
    tester,
  ) async {
    // The server returns the updated draft on the next detail/load; here we
    // verify the dialog restores changed values from a fresh PurchaseModel
    // with the same draft identity.
    final harness = _Harness();
    final updated = _draftJson();
    updated['version'] = 8;
    updated['discount'] = '50.000';
    updated['paid'] = '400.000';
    updated['note'] = 'Note modifiée';
    (updated['lines'] as List<dynamic>)[0]['quantity'] = '8.000';
    (updated['lines'] as List<dynamic>)[0]['unit_cost'] = '110.000';
    final draft = PurchaseModel.fromJson(updated);
    tester.view.physicalSize = const Size(1440, 1050);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(dio: harness.dio)),
          credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
          localeProvider.overrideWith(
            (_) => LocaleNotifier()..setLocale(AppLocale.en),
          ),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                key: const Key('open-reopened'),
                onPressed: () => showBulkPurchaseDialog(context, draft: draft),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open-reopened')));
    await tester.pumpAndSettle();
    expect(_field(tester, 'bulk-purchase-line-qty-0'), '8');
    expect(_field(tester, 'bulk-purchase-line-cost-0'), '110');
    expect(_field(tester, 'bulk-purchase-discount'), '50');
    expect(_field(tester, 'bulk-purchase-paid'), '400');
    expect(_field(tester, 'bulk-purchase-note'), 'Note modifiée');
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
  });

  testWidgets('failed receive after PUT can be retried with the new version', (
    tester,
  ) async {
    final harness = _Harness(receiveFailures: 1);
    await _openDraft(tester, harness);

    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('bulk-purchase-confirm-ok')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
    expect(harness.updates, hasLength(1));
    expect(harness.updates.single['expected_version'], 7);
    expect(harness.receives, hasLength(1));

    // Retry: the draft PUT already bumped the version server-side.
    await tester.pump(const Duration(seconds: 5));
    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('bulk-purchase-confirm-ok')));
    await tester.pumpAndSettle();
    expect(harness.updates, hasLength(2));
    expect(harness.updates[1]['expected_version'], 8);
    expect(harness.receives, hasLength(2));
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsNothing);
  });

  testWidgets('confirm finalizes the SAME draft exactly once', (tester) async {
    final gate = Completer<Response<dynamic>>();
    final harness = _Harness(putGate: gate);
    await _openDraft(tester, harness);

    // One line is financial-only, so the existing partial-stock confirmation
    // appears first; confirm it, then double tap while the update is in
    // flight: only one PUT is made.
    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('bulk-purchase-confirm')), findsOneWidget);
    await tester.tap(find.byKey(const Key('bulk-purchase-confirm-ok')));
    await tester.pump();
    await tester.tap(
      find.byKey(const Key('bulk-purchase-save-receive')),
      warnIfMissed: false,
    );
    await tester.pump();

    gate.complete(
      Response(
        requestOptions: RequestOptions(path: '/api/v1/purchases/draft-1'),
        statusCode: 200,
        data: {..._draftJson(), 'version': 8},
      ),
    );
    await tester.pumpAndSettle();

    expect(harness.updates, hasLength(1));
    expect(harness.receives, hasLength(1));
    expect(harness.receives.single, '/api/v1/purchases/draft-1/receive');
    expect(harness.creates, isEmpty);
    final payload = harness.updates.single;
    expect(payload.containsKey('receive'), isFalse);
    expect(payload.containsKey('client_request_id'), isFalse);
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsNothing);
  });

  testWidgets('version conflict keeps draft open with localized error', (
    tester,
  ) async {
    final harness = _Harness(
      putErrorCode: 'PURCHASE_VERSION_CONFLICT',
      putErrorStatus: 409,
    );
    await _openDraft(tester, harness);
    await tester.tap(find.byKey(const Key('bulk-purchase-save-draft')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
    expect(find.byKey(const Key('bulk-purchase-error')), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const Key('bulk-purchase-error'))).data,
      AppStrings.t('purchase_version_conflict', 'en'),
    );
    expect(harness.receives, isEmpty);
    expect(harness.updates, isEmpty);
  });

  testWidgets('draft finalized elsewhere shows invalid state error', (
    tester,
  ) async {
    final harness = _Harness(
      putErrorCode: 'INVALID_PURCHASE_STATE',
      putErrorStatus: 409,
    );
    await _openDraft(tester, harness);
    await tester.tap(find.byKey(const Key('bulk-purchase-save-draft')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const Key('bulk-purchase-error'))).data,
      AppStrings.t('invalid_purchase_state', 'en'),
    );
    expect(harness.receives, isEmpty);
  });

  testWidgets('invalid purchase line error is surfaced, not swallowed', (
    tester,
  ) async {
    final harness = _Harness(
      putErrorCode: 'PURCHASE_LINE_INVALID',
      putErrorStatus: 422,
    );
    await _openDraft(tester, harness);
    await tester.tap(find.byKey(const Key('bulk-purchase-save-receive')));
    await tester.pumpAndSettle();
    // The partial-stock confirmation is the existing finalize workflow.
    await tester.tap(find.byKey(const Key('bulk-purchase-confirm-ok')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const Key('bulk-purchase-error'))).data,
      AppStrings.t('purchase_line_invalid', 'en'),
    );
    expect(harness.receives, isEmpty);
  });

  testWidgets('Arabic RTL restored draft renders without overflow', (
    tester,
  ) async {
    final harness = _Harness();
    await _openDraft(tester, harness, locale: AppLocale.ar);
    expect(find.byKey(const Key('bulk-purchase-dialog')), findsOneWidget);
    expect(
      find.byKey(const Key('bulk-purchase-editing-draft')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('normal new-purchase creation still uses POST create', (
    tester,
  ) async {
    final harness = _Harness();
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(dio: harness.dio)),
          credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
          localeProvider.overrideWith(
            (_) => LocaleNotifier()..setLocale(AppLocale.en),
          ),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                key: const Key('open-new'),
                onPressed: () => showBulkPurchaseDialog(context),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open-new')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('bulk-purchase-editing-draft')), findsNothing);
    await tester.tap(find.byKey(const Key('bulk-purchase-add-products')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-option-prod-3')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('purchase-product-multi-picker-confirm')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('bulk-purchase-line-qty-0')),
      '2',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('bulk-purchase-save-draft')));
    await tester.pumpAndSettle();
    expect(harness.creates, hasLength(1));
    expect(harness.updates, isEmpty);
    final payload = harness.creates.single;
    expect(payload['receive'], isFalse);
    expect(payload.containsKey('client_request_id'), isTrue);
    expect(payload.containsKey('expected_version'), isFalse);
  });
}
