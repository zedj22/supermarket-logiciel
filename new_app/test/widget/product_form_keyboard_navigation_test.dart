// Keyboard navigation in the Add / Edit Product form.
//
// Contract under test:
//   * Down moves to the NEXT input in visual order, Up to the PREVIOUS one;
//   * Left / Right are never consumed — the caret keeps moving inside the
//     text field the user is typing in;
//   * hidden fields (a permission-gated one) and read-only ones (stock
//     without `inventory_adjust`) are skipped;
//   * dropdowns keep their own behaviour, including opening the menu and
//     choosing an item with the keyboard;
//   * a barcode scanner burst is still captured while the form navigates;
//   * Add and Edit windows both behave the same way.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_models.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/products/models.dart';
import 'package:supermarket_pos/features/products/product_form_dialog.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/main.dart';
import 'package:supermarket_pos/network/api_client.dart';

import '../helpers/wedge_scanner.dart';

class MockDio extends Mock implements Dio {}

class FakeCredentialStorage extends SecureCredentialStorage {
  String? _token;
  List<String> _roles = [];
  List<String> _permissions = [];

  @override
  Future<bool> hasToken() async => _token != null && _token!.isNotEmpty;

  @override
  Future<String?> readToken() async => _token;

  @override
  Future<void> saveToken(String token) async => _token = token;

  @override
  Future<void> saveUserId(String userId) async {}

  @override
  Future<void> saveUserName(String name) async {}

  @override
  Future<void> saveUserRoles(List<String> roles) async => _roles = roles;

  @override
  Future<void> saveUserPermissions(List<String> permissions) async =>
      _permissions = permissions;

  @override
  Future<List<String>> readUserRoles() async => _roles;

  @override
  Future<List<String>> readUserPermissions() async => _permissions;

  @override
  Future<void> clearAll() async {
    _token = null;
    _roles = [];
    _permissions = [];
  }
}

class _Host extends StatelessWidget {
  const _Host({this.product});

  final ProductModel? product;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: ElevatedButton(
          key: const Key('open-product-form'),
          onPressed: () => showProductFormDialog(context, product: product),
          child: const Text('open'),
        ),
      ),
    );
  }
}

const _mainBarcode = '613000000001';
const _nameKey = Key('product-name-field');
const _barcodeKey = Key('product-barcode-field');
const _skuKey = Key('product-sku-field');
const _unitKey = Key('product-unit-field');
const _priceKey = Key('product-price-field');
const _costKey = Key('product-cost-field');
const _quantityKey = Key('product-quantity-field');
const _thresholdKey = Key('product-threshold-field');
const _addBarcodeKey = Key('product-add-barcode-button');

ProductModel _editProduct() => const ProductModel(
      id: '00000000-0000-0000-0000-0000000000p1',
      name: 'Coca-Cola 1L',
      barcode: _mainBarcode,
      price: '100.0',
      cost: '60.0',
      quantity: '10.0',
    );

void _stub(MockDio dio, {required List<String> scopes}) {
  Response<dynamic> ok(String path, Object? data) => Response<dynamic>(
        requestOptions: RequestOptions(path: path),
        statusCode: 200,
        data: data,
      );

  when(() => dio.interceptors).thenReturn(Interceptors());
  when(() => dio.options).thenReturn(BaseOptions());

  Map<String, dynamic> emptyList(String path) => path.endsWith('/barcodes')
      ? {'items': <dynamic>[], 'total': 0}
      : {'items': <dynamic>[], 'total': 0, 'page': 1, 'page_size': 100, 'pages': 1};

  when(
    () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
  ).thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String;
    return ok(path, emptyList(path));
  });
  when(() => dio.get(any())).thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String;
    // The D: tree's auth restores the current user through GET /auth/me;
    // without it `hasPermissionProvider('product_update')` is false, the
    // cost field is hidden and the documented Price ↓ Cost order cannot
    // exist. The stub mirrors the real CurrentUserResponse.
    if (path.endsWith('/auth/me')) {
      return ok(path, {
        'id': '00000000-0000-0000-0000-0000000000a1',
        'full_name': 'Admin',
        'is_active': true,
        'permissions': scopes,
        'roles': ['admin'],
      });
    }
    return ok(path, emptyList(path));
  });

  when(() => dio.post(any(), data: any(named: 'data'))).thenAnswer((
    invocation,
  ) async {
    final path = invocation.positionalArguments.first as String;
    return ok(path, {
      'valid': true,
      'user': {
        'id': '00000000-0000-0000-0000-0000000000a1',
        'full_name': 'Admin',
        'is_active': true,
        'permissions': scopes,
        'roles': [
          {
            'name': 'admin',
            'permissions': [
              for (final scope in scopes) {'scope': scope},
            ],
          },
        ],
      },
    });
  });

  when(() => dio.put(any(), data: any(named: 'data'))).thenAnswer((
    invocation,
  ) async {
    final path = invocation.positionalArguments.first as String;
    return ok(path, {
      'id': '00000000-0000-0000-0000-0000000000p1',
      'name': 'Coca-Cola 1L',
      'barcode': _mainBarcode,
      'sku': null,
      'description': null,
      'unit': 'piece',
      'price': '100.0',
      'cost': '60.0',
      'quantity': '10.0',
      'low_stock_threshold': '5.0',
      'allow_negative_stock': false,
      'expiry_date': null,
      'image_path': null,
      'category_id': null,
      'category_name': null,
      'is_archived': false,
      'archived_at': null,
      'created_at': '2026-01-01T00:00:00Z',
      'updated_at': '2026-01-01T00:00:00Z',
    });
  });
}

Future<void> _openForm(
  WidgetTester tester, {
  ProductModel? product,
  List<String> scopes = const [
    'product_view',
    'product_create',
    'product_update',
    'inventory_adjust',
  ],
}) async {
  final dio = MockDio();
  _stub(dio, scopes: scopes);

  final storage = FakeCredentialStorage();
  await storage.saveToken('tok');
  await storage.saveUserPermissions(scopes);
  await storage.saveUserRoles(const ['admin']);

  tester.view.physicalSize = const Size(1400, 1100);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
        credentialStorageProvider.overrideWithValue(storage),
        // This dialog is mounted directly (no router/auth bootstrap), so the
        // session user is supplied here: product_update gates the cost field
        // and the documented Price ↓ Cost order depends on it.
        currentUserProvider.overrideWithValue(
          AuthUser(
            id: 'admin',
            fullName: 'Admin',
            isActive: true,
            roles: const ['admin'],
            permissions: scopes,
          ),
        ),
        localeProvider.overrideWith((_) => LocaleNotifier()..setLocale(AppLocale.en)),
      ],
      child: MaterialApp(
        locale: const Locale('en'),
        supportedLocales: appSupportedLocales,
        localizationsDelegates: appLocalizationsDelegates,
        home: _Host(product: product),
      ),
    ),
  );
  await tester.pumpAndSettle();

  await tester.tap(find.byKey(const Key('open-product-form')));
  await tester.pumpAndSettle();
  expect(find.byKey(const Key('product-form-dialog')), findsOneWidget);
}

String? _focusedLabel() => FocusManager.instance.primaryFocus?.debugLabel;

Future<void> _press(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pumpAndSettle();
}

Future<void> _focusField(WidgetTester tester, Key key) async {
  await tester.ensureVisible(find.byKey(key));
  await tester.tap(find.byKey(key));
  await tester.pumpAndSettle();
}

/// Focus a dropdown WITHOUT opening its menu (a tap opens it).
///
/// Several Focus widgets sit inside a dropdown (the internal ones carry no
/// app node); the form's own node is the one with [label].
void _focusDropdown(WidgetTester tester, Key key, String label) {
  final nodes = tester
      .widgetList<Focus>(
        find.descendant(of: find.byKey(key), matching: find.byType(Focus)),
      )
      .map((focus) => focus.focusNode)
      .whereType<FocusNode>();
  nodes.firstWhere((node) => node.debugLabel == label).requestFocus();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Add Product — Up / Down field traversal', () {
    testWidgets('Down walks the form in visual order', (tester) async {
      await _openForm(tester);

      expect(_focusedLabel(), 'product-name');

      const expected = [
        'product-barcode',
        'product-sku',
        'product-extra-barcode-1',
        'product-unit',
        'product-category',
        'product-price',
        'product-cost',
        'product-quantity',
        'product-threshold',
        'product-wholesale-price',
        'product-wholesale-min',
        'product-vat',
        'product-description',
        'product-expiry',
      ];
      for (final label in expected) {
        await _press(tester, LogicalKeyboardKey.arrowDown);
        expect(_focusedLabel(), label);
      }
      // The last field absorbs Down (nothing below it).
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_focusedLabel(), 'product-expiry');
      expect(tester.takeException(), isNull);
    });

    testWidgets('Up walks back to the first field and stops there',
        (tester) async {
      await _openForm(tester);

      for (var i = 0; i < 14; i++) {
        await _press(tester, LogicalKeyboardKey.arrowDown);
      }
      expect(_focusedLabel(), 'product-expiry');

      const expected = [
        'product-description',
        'product-vat',
        'product-wholesale-min',
        'product-wholesale-price',
        'product-threshold',
        'product-quantity',
        'product-cost',
        'product-price',
        'product-category',
        'product-unit',
        'product-extra-barcode-1',
        'product-sku',
        'product-barcode',
        'product-name',
      ];
      for (final label in expected) {
        await _press(tester, LogicalKeyboardKey.arrowUp);
        expect(_focusedLabel(), label);
      }
      await _press(tester, LogicalKeyboardKey.arrowUp);
      expect(_focusedLabel(), 'product-name');
      expect(tester.takeException(), isNull);
    });

    testWidgets('Left / Right keep focus and move the caret', (tester) async {
      await _openForm(tester);
      await tester.enterText(find.byKey(_nameKey), 'Coca-Cola');
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_focusedLabel(), 'product-barcode');

      await tester.enterText(find.byKey(_barcodeKey), '123456');
      await tester.pump();
      final controller =
          tester.widget<TextField>(find.byKey(_barcodeKey)).controller!;
      expect(controller.selection.baseOffset, 6);

      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_focusedLabel(), 'product-barcode');
      expect(controller.selection.baseOffset, 5);

      await _press(tester, LogicalKeyboardKey.arrowLeft);
      expect(controller.selection.baseOffset, 4);

      await _press(tester, LogicalKeyboardKey.arrowRight);
      expect(controller.selection.baseOffset, 5);
      expect(_focusedLabel(), 'product-barcode');
      expect(controller.text, '123456');
      expect(tester.takeException(), isNull);
    });

    testWidgets('Shift / Ctrl + arrow never move the field', (tester) async {
      await _openForm(tester);
      await tester.enterText(find.byKey(_nameKey), 'Coca-Cola');
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_focusedLabel(), 'product-barcode');

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await _press(tester, LogicalKeyboardKey.arrowDown);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      expect(_focusedLabel(), 'product-barcode');

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await _press(tester, LogicalKeyboardKey.arrowDown);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(_focusedLabel(), 'product-barcode');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a mouse click can still focus any field directly',
        (tester) async {
      await _openForm(tester);
      await _focusField(tester, _thresholdKey);
      expect(_focusedLabel(), 'product-threshold');

      await _press(tester, LogicalKeyboardKey.arrowUp);
      expect(_focusedLabel(), 'product-quantity');
      expect(tester.takeException(), isNull);
    });
  });

  group('Add Product — secondary barcode inputs take part in navigation', () {
    testWidgets('each secondary input is its own Up / Down stop',
        (tester) async {
      await _openForm(tester);

      await _focusField(tester, _skuKey);
      expect(_focusedLabel(), 'product-sku');
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_focusedLabel(), 'product-extra-barcode-1');
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_focusedLabel(), 'product-unit');
      await _press(tester, LogicalKeyboardKey.arrowUp);
      expect(_focusedLabel(), 'product-extra-barcode-1');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a dynamically added input joins the order and takes focus',
        (tester) async {
      await _openForm(tester);

      await tester.ensureVisible(find.byKey(_addBarcodeKey));
      await tester.tap(find.byKey(_addBarcodeKey));
      await tester.pumpAndSettle();
      expect(
        _focusedLabel(),
        'product-extra-barcode-2',
        reason: 'the new input is focused for typing',
      );

      await _focusField(tester, _skuKey);
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_focusedLabel(), 'product-extra-barcode-1');
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_focusedLabel(), 'product-extra-barcode-2');
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_focusedLabel(), 'product-unit');
      await _press(tester, LogicalKeyboardKey.arrowUp);
      await _press(tester, LogicalKeyboardKey.arrowUp);
      expect(_focusedLabel(), 'product-extra-barcode-1');
      expect(tester.takeException(), isNull);
    });

    testWidgets('removing an input keeps focus and the order consistent',
        (tester) async {
      await _openForm(tester);

      await tester.ensureVisible(find.byKey(_addBarcodeKey));
      await tester.tap(find.byKey(_addBarcodeKey));
      await tester.pumpAndSettle();
      expect(_focusedLabel(), 'product-extra-barcode-2');

      // The focused (second) input is removed: focus moves to the nearest
      // remaining secondary input, and that input still navigates forward.
      final removes = find.descendant(
        of: find.byKey(const Key('product-additional-barcodes')),
        matching: find.byType(IconButton),
      );
      await tester.ensureVisible(removes.at(1));
      await tester.tap(removes.at(1));
      await tester.pumpAndSettle();

      expect(_focusedLabel(), 'product-extra-barcode-1');
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_focusedLabel(), 'product-unit');
      expect(tester.takeException(), isNull);
    });
  });

  group('Add Product — dropdowns keep their own behaviour', () {
    testWidgets('Down from a closed dropdown moves on to the next field',
        (tester) async {
      await _openForm(tester);
      // A TAP opens the menu, so focus the closed dropdown directly — the
      // node the widget was given is what the form navigates from.
      _focusDropdown(tester, _unitKey, 'product-unit');
      await tester.pumpAndSettle();
      expect(_focusedLabel(), 'product-unit');

      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_focusedLabel(), 'product-category');
      expect(tester.takeException(), isNull);
    });

    testWidgets('the open menu still accepts arrow keys and Enter',
        (tester) async {
      await _openForm(tester);

      // Piece is the initial value; open the menu and step to the next unit.
      await tester.tap(find.byKey(_unitKey));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      // The next unit in kProductUnits is kg.
      expect(
        find.text(AppStrings.unitLabel('kg', 'en')),
        findsOneWidget,
        reason: 'the menu selection reached the form',
      );
      expect(find.byKey(const Key('product-form-dialog')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a dropdown can still be changed by tapping an item',
        (tester) async {
      await _openForm(tester);

      await tester.tap(find.byKey(_unitKey));
      await tester.pumpAndSettle();
      await tester.tap(find.text(AppStrings.unitLabel('pack', 'en')).last);
      await tester.pumpAndSettle();

      expect(
        find.text(AppStrings.unitLabel('pack', 'en')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('conditional fields', () {
    testWidgets('a hidden cost field is skipped (no product_update)',
        (tester) async {
      await _openForm(
        tester,
        scopes: const ['product_view', 'product_create'],
      );

      expect(find.byKey(_costKey), findsNothing);
      await _focusField(tester, _priceKey);
      expect(_focusedLabel(), 'product-price');

      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_focusedLabel(), 'product-quantity');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a read-only quantity field is skipped while editing',
        (tester) async {
      await _openForm(
        tester,
        product: _editProduct(),
        scopes: const ['product_view', 'product_update'],
      );

      final quantity = tester.widget<TextField>(find.byKey(_quantityKey));
      expect(quantity.readOnly, isTrue);
      expect(find.byKey(const Key('product-quantity-open-stock')), findsOneWidget);

      await _focusField(tester, _costKey);
      expect(_focusedLabel(), 'product-cost');

      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_focusedLabel(), 'product-threshold');
      expect(tester.takeException(), isNull);
    });
  });

  group('Edit Product', () {
    testWidgets('the same Up / Down order works on an existing product',
        (tester) async {
      await _openForm(tester, product: _editProduct());

      expect(_focusedLabel(), 'product-name');
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_focusedLabel(), 'product-barcode');
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expect(_focusedLabel(), 'product-sku');

      await _press(tester, LogicalKeyboardKey.arrowUp);
      await _press(tester, LogicalKeyboardKey.arrowUp);
      expect(_focusedLabel(), 'product-name');
      expect(tester.takeException(), isNull);
    });

    testWidgets('keyboard navigation never disturbs the loaded barcode value',
        (tester) async {
      await _openForm(tester, product: _editProduct());

      for (var i = 0; i < 6; i++) {
        await _press(tester, LogicalKeyboardKey.arrowDown);
      }
      final barcode =
          tester.widget<TextField>(find.byKey(_barcodeKey)).controller!.text;
      expect(barcode, _mainBarcode);
      expect(tester.takeException(), isNull);
    });
  });

  group('scanner and text entry', () {
    testWidgets('a scan still lands while the form navigates', (tester) async {
      await _openForm(tester);
      await tester.enterText(find.byKey(_nameKey), 'Coca-Cola 1L');

      // Focus the price field, then scan: the burst belongs to the scanner,
      // not to the arrow-key navigation.
      await _focusField(tester, _priceKey);
      await sendWedgeScan(tester, _mainBarcode);
      await tester.pumpAndSettle();

      final barcode =
          tester.widget<TextField>(find.byKey(_barcodeKey)).controller!.text;
      expect(barcode, _mainBarcode);
      expect(
        tester.widget<TextField>(find.byKey(_nameKey)).controller!.text,
        'Coca-Cola 1L',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('typing and selection are untouched by the navigation scope',
        (tester) async {
      await _openForm(tester);
      await tester.enterText(find.byKey(_skuKey), 'SKU-42');
      await tester.pump();

      final controller =
          tester.widget<TextField>(find.byKey(_skuKey)).controller!;
      expect(controller.text, 'SKU-42');
      controller.selection = const TextSelection(baseOffset: 0, extentOffset: 3);
      await tester.pump();

      await _press(tester, LogicalKeyboardKey.arrowRight);
      expect(controller.selection.baseOffset, 3);
      expect(controller.text, 'SKU-42');
      expect(tester.takeException(), isNull);
    });
  });
}
