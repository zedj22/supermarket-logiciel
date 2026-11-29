// Multiple barcodes per product — Add / Edit Product form behaviour.
//
// The form's contract:
//   * the section is ALWAYS visible with one input per secondary barcode;
//   * the FIRST scanned code fills the MAIN barcode field (only while it is
//     still empty), every further unique code fills the first empty
//     secondary input or appends a new one;
//   * a repeat of an already registered code changes nothing — it never
//     duplicates a field and never clears or replaces an existing code;
//   * every secondary input can be typed into, edited and removed on its own;
//   * editing loads the product's existing main + additional barcodes and
//     submits the complete secondary set, so nothing is lost.
//
// The payload assertions are the point: the backend owns uniqueness and
// persistence, so the GUI's job is to send exactly the set the user sees.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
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

const _scopes = [
  'product_view',
  'product_create',
  'product_update',
  'inventory_adjust',
];

const _productsPath = '/api/v1/products';
const _mainBarcode = '613000000001';
const _extraTwo = '613000000002';
const _extraThree = '613000000003';
const _extraFour = '613000000004';

const _mainKey = Key('product-barcode-field');
const _sectionKey = Key('product-additional-barcodes');
const _addButtonKey = Key('product-add-barcode-button');

Map<String, dynamic> _productJson({String? barcode = _mainBarcode}) => {
  'id': '00000000-0000-0000-0000-0000000000p1',
  'name': 'Coca-Cola 1L',
  'barcode': barcode,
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
};

ProductModel _editProduct({String barcode = _mainBarcode}) => ProductModel(
  id: '00000000-0000-0000-0000-0000000000p1',
  name: 'Coca-Cola 1L',
  barcode: barcode,
  price: '100.0',
  cost: '60.0',
  quantity: '10.0',
);

/// A host with a button that opens the REAL dialog route, so pop, the
/// route-current scan gate and the form's own lifecycle behave as they do
/// in the app (the dialog is never mounted as the root route).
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

class _Harness {
  _Harness(this.dio);

  final MockDio dio;
  final List<Map<String, dynamic>> created = [];
  final List<Map<String, dynamic>> updated = [];
  final List<String> requestedBarcodes = [];

  /// When true the barcode collection answers 500 — the form must keep the
  /// set unsaved instead of submitting an empty ("clear all") list.
  bool failBarcodeLoad = false;

  Response<dynamic> _ok(String path, Object? data) => Response<dynamic>(
    requestOptions: RequestOptions(path: path),
    statusCode: 200,
    data: data,
  );

  void stub({List<String> existingBarcodes = const []}) {
    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(BaseOptions());

    Map<String, dynamic> byPath(String path) {
      if (path.endsWith('/barcodes')) {
        requestedBarcodes.add(path);
        return {
          'items': [
            for (final code in existingBarcodes)
              {
                'id': 'bc-$code',
                'product_id': '00000000-0000-0000-0000-0000000000p1',
                'barcode': code,
                'created_at': '2026-01-01T00:00:00Z',
                'updated_at': '2026-01-01T00:00:00Z',
              },
          ],
          'total': existingBarcodes.length,
        };
      }
      if (path.endsWith('/variants') ||
          path.endsWith('/selling-units') ||
          path.endsWith('/purchase-units')) {
        return {'items': <dynamic>[], 'total': 0};
      }
      return {
        'items': <dynamic>[],
        'total': 0,
        'page': 1,
        'page_size': 100,
        'pages': 1,
      };
    }

    when(
      () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
    ).thenAnswer((invocation) async {
      final path = invocation.positionalArguments.first as String;
      if (failBarcodeLoad && path.endsWith('/barcodes')) {
        // MockDio bypasses Dio's status validation, so a real failure has to
        // arrive as the same DioException the pipeline would raise.
        final options = RequestOptions(path: path);
        throw DioException(
          requestOptions: options,
          response: Response<dynamic>(
            requestOptions: options,
            statusCode: 500,
            data: {
              'error': {'message': 'boom'},
            },
          ),
        );
      }
      return _ok(path, byPath(path));
    });
    when(() => dio.get(any())).thenAnswer((invocation) async {
      final path = invocation.positionalArguments.first as String;
      if (path.endsWith('/auth/me')) {
        return _ok(path, {
          'id': '00000000-0000-0000-0000-0000000000a1',
          'full_name': 'Admin',
          'is_active': true,
          'permissions': _scopes,
          'roles': ['admin'],
        });
      }
      if (failBarcodeLoad && path.endsWith('/barcodes')) {
        final options = RequestOptions(path: path);
        throw DioException(
          requestOptions: options,
          response: Response<dynamic>(
            requestOptions: options,
            statusCode: 500,
            data: {
              'error': {'message': 'boom'},
            },
          ),
        );
      }
      return _ok(path, byPath(path));
    });

    when(() => dio.post(any(), data: any(named: 'data'))).thenAnswer((
      invocation,
    ) async {
      final path = invocation.positionalArguments.first as String;
      final data = invocation.namedArguments[#data];
      if (path == _productsPath) {
        if (data is Map<String, dynamic>) {
          created.add(Map<String, dynamic>.from(data));
        }
        return _ok(path, _productJson());
      }
      // Session restore (permission gates) answers every other POST.
      return _ok(path, {
        'valid': true,
        'user': {
          'id': '00000000-0000-0000-0000-0000000000a1',
          'full_name': 'Admin',
          'is_active': true,
          'permissions': _scopes,
          'roles': [
            {
              'name': 'admin',
              'permissions': [
                for (final scope in _scopes) {'scope': scope},
              ],
            },
          ],
        },
      });
    });

    when(
      () => dio.put(any(), data: any(named: 'data')),
    ).thenAnswer((invocation) async {
      final path = invocation.positionalArguments.first as String;
      final data = invocation.namedArguments[#data];
      if (data is Map<String, dynamic>) {
        updated.add(Map<String, dynamic>.from(data));
      }
      return _ok(path, _productJson());
    });
  }
}

Future<void> _openForm(
  WidgetTester tester,
  _Harness harness, {
  ProductModel? product,
}) async {
  final storage = FakeCredentialStorage();
  await storage.saveToken('tok');
  await storage.saveUserPermissions(_scopes);
  await storage.saveUserRoles(const ['admin']);

  tester.view.physicalSize = const Size(1200, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: harness.dio)),
        credentialStorageProvider.overrideWithValue(storage),
        currentUserProvider.overrideWithValue(
          const AuthUser(
            id: 'admin',
            fullName: 'Admin',
            isActive: true,
            roles: ['admin'],
            permissions: _scopes,
          ),
        ),
        localeProvider.overrideWith(
          (_) => LocaleNotifier()..setLocale(AppLocale.en),
        ),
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

String _fieldText(WidgetTester tester, Key key) =>
    tester.widget<TextField>(find.byKey(key)).controller?.text ?? '';

Finder _extraInputs() => find.descendant(
  of: find.byKey(_sectionKey),
  matching: find.byType(TextField),
);

Finder _removeButtons() => find.descendant(
  of: find.byKey(_sectionKey),
  matching: find.byType(IconButton),
);

/// Every secondary input's text, in display order (drafts included).
List<String> _extras(WidgetTester tester) => [
  for (final field in tester.widgetList<TextField>(_extraInputs()))
    field.controller?.text ?? '',
];

/// Only the registered codes (non-empty inputs), in display order.
List<String> _filledExtras(WidgetTester tester) =>
    _extras(tester).where((code) => code.isNotEmpty).toList();

Future<void> _scan(WidgetTester tester, String code) async {
  await sendWedgeScan(tester, code);
  await tester.pumpAndSettle();
}

Future<void> _enterExtra(WidgetTester tester, int index, String code) async {
  await tester.ensureVisible(_extraInputs().at(index));
  await tester.enterText(_extraInputs().at(index), code);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Add Product — the additional barcode section is visible', () {
    testWidgets('the section and its own input are shown before any scan',
        (tester) async {
      final harness = _Harness(MockDio())..stub();
      await _openForm(tester, harness);

      expect(find.byKey(_sectionKey), findsOneWidget);
      expect(find.text('Additional Barcodes'), findsOneWidget);
      expect(
        _extraInputs(),
        findsOneWidget,
        reason: 'a secondary barcode input must be visible immediately',
      );
      expect(_extras(tester), ['']);
      expect(find.byKey(_addButtonKey), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Add Product — scanning barcodes', () {
    testWidgets('the first scan fills the empty main barcode field',
        (tester) async {
      final harness = _Harness(MockDio())..stub();
      await _openForm(tester, harness);

      expect(_fieldText(tester, _mainKey), isEmpty);

      await _scan(tester, _mainBarcode);

      expect(_fieldText(tester, _mainKey), _mainBarcode);
      expect(_filledExtras(tester), isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('scanning the same main barcode twice never duplicates it',
        (tester) async {
      final harness = _Harness(MockDio())..stub();
      await _openForm(tester, harness);

      await _scan(tester, _mainBarcode);
      await _scan(tester, _mainBarcode);

      expect(_fieldText(tester, _mainKey), _mainBarcode);
      expect(_filledExtras(tester), isEmpty);
      expect(_extraInputs(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a different scan fills the first secondary input and the '
        'main barcode is left untouched', (tester) async {
      final harness = _Harness(MockDio())..stub();
      await _openForm(tester, harness);

      await _scan(tester, _mainBarcode);
      await _scan(tester, _extraTwo);

      expect(_fieldText(tester, _mainKey), _mainBarcode);
      expect(_filledExtras(tester), [_extraTwo]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('every further unique scan gets its own input; repeats are '
        'ignored', (tester) async {
      final harness = _Harness(MockDio())..stub();
      await _openForm(tester, harness);

      await _scan(tester, _mainBarcode);
      await _scan(tester, _extraTwo);
      await _scan(tester, _extraThree);
      await _scan(tester, _extraThree);
      await _scan(tester, _extraFour);

      expect(_fieldText(tester, _mainKey), _mainBarcode);
      expect(_filledExtras(tester), [_extraTwo, _extraThree, _extraFour]);
      expect(
        _extraInputs(),
        findsNWidgets(3),
        reason: 'each registered code has exactly one input',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('a scan while typing in another field still registers the '
        'code (scanner input is not interrupted)', (tester) async {
      final harness = _Harness(MockDio())..stub();
      await _openForm(tester, harness);

      await tester.enterText(
        find.byKey(const Key('product-name-field')),
        'Coca-Cola 1L',
      );
      await _scan(tester, _mainBarcode);
      await _scan(tester, _extraTwo);

      expect(_fieldText(tester, _mainKey), _mainBarcode);
      expect(_filledExtras(tester), [_extraTwo]);
      expect(
        _fieldText(tester, const Key('product-name-field')),
        'Coca-Cola 1L',
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('Add Product — manual entry, removal and payload', () {
    testWidgets('+ Add Barcode appends an empty input that can be typed into',
        (tester) async {
      final harness = _Harness(MockDio())..stub();
      await _openForm(tester, harness);

      await tester.enterText(find.byKey(_mainKey), _mainBarcode);
      await tester.ensureVisible(find.byKey(_addButtonKey));
      await tester.tap(find.byKey(_addButtonKey));
      await tester.pumpAndSettle();

      expect(_extraInputs(), findsNWidgets(2));
      await _enterExtra(tester, 1, _extraTwo);

      expect(_filledExtras(tester), [_extraTwo]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('typing the main barcode into a secondary input is refused on '
        'save (never a duplicate)', (tester) async {
      final harness = _Harness(MockDio())..stub();
      await _openForm(tester, harness);

      await tester.enterText(
        find.byKey(const Key('product-name-field')),
        'Coca-Cola 1L',
      );
      await tester.enterText(
        find.byKey(const Key('product-price-field')),
        '100',
      );
      await tester.enterText(find.byKey(_mainKey), _mainBarcode);
      await _enterExtra(tester, 0, _mainBarcode);

      await tester.tap(find.byKey(const Key('product-form-submit')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('product-form-error')), findsOneWidget);
      expect(harness.created, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('removing one input keeps the others and the main barcode',
        (tester) async {
      final harness = _Harness(MockDio())..stub();
      await _openForm(tester, harness);

      await _scan(tester, _mainBarcode);
      await _scan(tester, _extraTwo);
      await _scan(tester, _extraThree);
      expect(_filledExtras(tester), [_extraTwo, _extraThree]);

      await tester.ensureVisible(_removeButtons().at(0));
      await tester.tap(_removeButtons().at(0));
      await tester.pumpAndSettle();

      expect(_filledExtras(tester), [_extraThree]);
      expect(_fieldText(tester, _mainKey), _mainBarcode);
      expect(tester.takeException(), isNull);
    });

    testWidgets('create submits the main barcode plus the complete additional '
        'set', (tester) async {
      final harness = _Harness(MockDio())..stub();
      await _openForm(tester, harness);

      await tester.enterText(
        find.byKey(const Key('product-name-field')),
        'Coca-Cola 1L',
      );
      await tester.enterText(
        find.byKey(const Key('product-price-field')),
        '100',
      );
      await _scan(tester, _mainBarcode);
      await _scan(tester, _extraTwo);
      await _scan(tester, _extraThree);

      await tester.tap(find.byKey(const Key('product-form-submit')));
      await tester.pumpAndSettle();

      expect(harness.created, hasLength(1));
      final payload = harness.created.single;
      expect(payload['barcode'], _mainBarcode);
      expect(payload['barcodes'], [_extraTwo, _extraThree]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('an over-long barcode is refused with visible feedback',
        (tester) async {
      final harness = _Harness(MockDio())..stub();
      await _openForm(tester, harness);

      await tester.enterText(find.byKey(_mainKey), '5' * 60);
      await _scan(tester, _extraTwo);

      // The scan still lands (it is a valid code), but saving is blocked by
      // the over-long MAIN barcode with a message the user can see.
      expect(_fieldText(tester, _mainKey), '5' * 60);
      await tester.enterText(
        find.byKey(const Key('product-name-field')),
        'Broken',
      );
      await tester.enterText(find.byKey(const Key('product-price-field')), '1');
      await tester.tap(find.byKey(const Key('product-form-submit')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('product-form-error')), findsOneWidget);
      expect(harness.created, isEmpty);
      expect(tester.takeException(), isNull);
    });
  });

  group('Edit Product — existing barcodes are preserved', () {
    testWidgets('each existing secondary barcode is loaded into its own input',
        (tester) async {
      final harness = _Harness(MockDio())
        ..stub(existingBarcodes: [_extraTwo, _extraThree]);
      await _openForm(tester, harness, product: _editProduct());

      expect(_fieldText(tester, _mainKey), _mainBarcode);
      expect(_filledExtras(tester), [_extraTwo, _extraThree]);
      expect(_extraInputs(), findsNWidgets(2));
      expect(
        harness.requestedBarcodes.last,
        '/api/v1/products/00000000-0000-0000-0000-0000000000p1/barcodes',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('a loaded secondary barcode can be edited in place',
        (tester) async {
      final harness = _Harness(MockDio())
        ..stub(existingBarcodes: [_extraTwo, _extraThree]);
      await _openForm(tester, harness, product: _editProduct());

      await _enterExtra(tester, 0, '613000000077');
      await tester.tap(find.byKey(const Key('product-form-submit')));
      await tester.pumpAndSettle();

      expect(harness.updated, hasLength(1));
      expect(harness.updated.single['barcodes'], [
        '613000000077',
        _extraThree,
      ]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a new scan is appended and the main barcode is never replaced',
        (tester) async {
      final harness = _Harness(MockDio())
        ..stub(existingBarcodes: [_extraTwo]);
      await _openForm(tester, harness, product: _editProduct());

      await _scan(tester, _mainBarcode);
      await _scan(tester, _extraThree);

      expect(_fieldText(tester, _mainKey), _mainBarcode);
      expect(_filledExtras(tester), [_extraTwo, _extraThree]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('saving submits every remaining additional barcode exactly '
        'once', (tester) async {
      final harness = _Harness(MockDio())
        ..stub(existingBarcodes: [_extraTwo, _extraThree, _extraFour]);
      await _openForm(tester, harness, product: _editProduct());

      // Remove the middle code, add a new one by scan, then save.
      await tester.ensureVisible(_removeButtons().at(1));
      await tester.tap(_removeButtons().at(1));
      await tester.pumpAndSettle();
      await _scan(tester, '613000000009');
      await tester.tap(find.byKey(const Key('product-form-submit')));
      await tester.pumpAndSettle();

      expect(harness.updated, hasLength(1));
      final payload = harness.updated.single;
      expect(
        payload['barcode'],
        _mainBarcode,
        reason: 'the loaded main barcode is sent unchanged, never replaced',
      );
      expect(payload['barcodes'], [_extraTwo, _extraFour, '613000000009']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('an edit without barcode changes still sends the loaded set',
        (tester) async {
      final harness = _Harness(MockDio())
        ..stub(existingBarcodes: [_extraTwo, _extraThree]);
      await _openForm(tester, harness, product: _editProduct());

      await tester.tap(find.byKey(const Key('product-form-submit')));
      await tester.pumpAndSettle();

      expect(harness.updated, hasLength(1));
      expect(harness.updated.single['barcodes'], [_extraTwo, _extraThree]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a failed barcode load is never submitted as an empty set',
        (tester) async {
      final harness = _Harness(MockDio())
        ..stub(existingBarcodes: [_extraTwo])
        ..failBarcodeLoad = true;
      await _openForm(tester, harness, product: _editProduct());

      await tester.tap(find.byKey(const Key('product-form-submit')));
      await tester.pumpAndSettle();

      expect(harness.updated, hasLength(1));
      expect(
        harness.updated.single.containsKey('barcodes'),
        isFalse,
        reason: 'an unloaded set must never be sent as "clear all"',
      );
      expect(tester.takeException(), isNull);
    });
  });
}
