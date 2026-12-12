// Products → Export PDF dialog.
//
// Pins the three scopes the backend must receive:
//  * all      → scope=all (the backend walks the catalogue, not the page),
//  * selected → scope=selected + exactly the ticked product ids,
//  * category → scope=filtered + the picked category id.
// Also checks that an empty selection cannot be exported and that the
// caller's selection is untouched by the dialog.
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_models.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/products/models.dart';
import 'package:supermarket_pos/features/products/product_pdf_export_dialog.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/network/api_client.dart';

import '../helpers/settings_fake_adapter.dart';

class _FakeFilePicker extends FilePicker {
  final String? savedPath = 'C:/tmp/products.pdf';

  int saveCount = 0;
  String? lastFileName;
  Uint8List? lastBytes;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    saveCount++;
    lastFileName = fileName;
    lastBytes = bytes;
    return savedPath;
  }
}

const AuthUser _manager = AuthUser(
  id: 'u-1',
  fullName: 'Manager',
  isActive: true,
  roles: <String>['admin'],
  permissions: <String>['product_view', 'export_data', 'product_update'],
);

ProductModel _product(String id, String name) => ProductModel(
      id: id,
      name: name,
      barcode: '123$id',
      price: '100.000',
      cost: '80.000',
      quantity: '5.000',
      categoryId: 'c1',
      categoryName: 'Beverages',
    );

FakeJsonAdapter _adapter() {
  return FakeJsonAdapter((options) async {
    if (options.path == '/api/v1/categories') {
      return (
        statusCode: 200,
        body: <String, Object>{
          'items': <Object>[
            <String, Object?>{
              'id': 'c1',
              'name': 'Beverages',
              'parent_id': null,
              'sort_order': 0,
              'product_count': 1,
              'is_archived': false,
            },
          ],
          'total': 1,
        },
      );
    }
    if (options.path == '/api/v1/products/export') {
      return (statusCode: 200, body: 'pdf-bytes');
    }
    return (statusCode: 200, body: <String, Object>{});
  });
}

Future<void> _pump(
  WidgetTester tester, {
  required FakeJsonAdapter adapter,
  required List<ProductModel> selected,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        localeProvider.overrideWith(
          (ref) => LocaleNotifier()..setLocale(AppLocale.en),
        ),
        currentUserProvider.overrideWithValue(_manager),
        apiClientProvider.overrideWithValue(ApiClient(dio: fakeDio(adapter))),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Center(
            child: ProductPdfExportDialog(
              selected: selected,
              status: 'active',
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

RequestOptions _lastExport(FakeJsonAdapter adapter) => adapter.requests
    .lastWhere((r) => r.path == '/api/v1/products/export');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('all products exports scope=all and saves the bytes',
      (tester) async {
    final adapter = _adapter();
    final picker = _FakeFilePicker();
    FilePicker.platform = picker;
    addTearDown(() => FilePicker.platform = FilePickerIO());

    await _pump(tester, adapter: adapter, selected: const []);

    expect(find.byKey(const Key('product-pdf-dialog')), findsOneWidget);
    expect(find.text(AppStrings.t('pdf_mode_all', 'en')), findsOneWidget);
    // The scope is explicit: "all" means the current status filter.
    final statusLine =
        '${AppStrings.t('filter_status', 'en')}: '
        '${AppStrings.t('active', 'en')}';
    expect(find.text(statusLine), findsNWidgets(2));

    await _tap(tester, find.byKey(const Key('pdf-export-go')));

    final body = _lastExport(adapter).data as Map<String, dynamic>;
    expect(body['format'], 'pdf');
    expect(body['scope'], 'all');
    expect(body['status'], 'active');
    expect(body['locale'], 'en');
    expect(body.containsKey('product_ids'), isFalse);
    expect(body.containsKey('category_id'), isFalse);
    expect(picker.saveCount, 1);
    expect(picker.lastBytes, isNotNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('selected products sends exactly the ticked ids',
      (tester) async {
    final adapter = _adapter();
    final picker = _FakeFilePicker();
    FilePicker.platform = picker;
    addTearDown(() => FilePicker.platform = FilePickerIO());
    final selected = [_product('p1', 'Juice'), _product('p2', 'Water')];

    await _pump(tester, adapter: adapter, selected: selected);
    expect(
      find.text(
        AppStrings.t('pdf_selected_count', 'en').replaceAll('{count}', '2'),
      ),
      findsOneWidget,
    );
    await _tap(tester, find.byKey(const Key('pdf-mode-selected')));
    await _tap(tester, find.byKey(const Key('pdf-export-go')));

    final body = _lastExport(adapter).data as Map<String, dynamic>;
    expect(body['scope'], 'selected');
    expect(body['product_ids'], ['p1', 'p2']);
    // The dialog never clears the caller's list.
    expect(selected.map((p) => p.id), ['p1', 'p2']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an empty selection cannot be exported', (tester) async {
    final adapter = _adapter();
    final picker = _FakeFilePicker();
    FilePicker.platform = picker;
    addTearDown(() => FilePicker.platform = FilePickerIO());

    await _pump(tester, adapter: adapter, selected: const []);
    expect(find.text(AppStrings.t('pdf_selected_none', 'en')), findsOneWidget);

    // The radio tile is disabled, so the mode stays on "all".
    await _tap(tester, find.byKey(const Key('pdf-mode-selected')));
    await _tap(tester, find.byKey(const Key('pdf-export-go')));

    final body = _lastExport(adapter).data as Map<String, dynamic>;
    expect(body['scope'], 'all');
    expect(tester.takeException(), isNull);
  });

  testWidgets('category mode needs a category and sends its id',
      (tester) async {
    final adapter = _adapter();
    final picker = _FakeFilePicker();
    FilePicker.platform = picker;
    addTearDown(() => FilePicker.platform = FilePickerIO());

    await _pump(tester, adapter: adapter, selected: const []);
    await _tap(tester, find.byKey(const Key('pdf-mode-category')));

    // No category picked yet: the reason is visible and Export is off.
    expect(find.byKey(const Key('pdf-category-missing')), findsOneWidget);
    final button = tester.widget<FilledButton>(
      find.byKey(const Key('pdf-export-go')),
    );
    expect(button.onPressed, isNull);

    await _tap(tester, find.byKey(const ValueKey('pdf-category-null')));
    await _tap(tester, find.text('Beverages').last);
    await _tap(tester, find.byKey(const Key('pdf-export-go')));

    final body = _lastExport(adapter).data as Map<String, dynamic>;
    expect(body['scope'], 'filtered');
    expect(body['category_id'], 'c1');
    expect(picker.saveCount, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a server failure shows a localized toast and saves nothing',
      (tester) async {
    final adapter = FakeJsonAdapter((options) async {
      if (options.path == '/api/v1/categories') {
        return (statusCode: 200, body: <String, Object>{'items': <Object>[]});
      }
      return (
        statusCode: 500,
        body: <String, Object>{
          'error': <String, Object>{
            'code': 'EXPORT_RENDER_FAILED',
            'message': 'Export rendering failed',
          },
        },
      );
    });
    final picker = _FakeFilePicker();
    FilePicker.platform = picker;
    addTearDown(() => FilePicker.platform = FilePickerIO());

    await _pump(tester, adapter: adapter, selected: const []);
    await _tap(tester, find.byKey(const Key('pdf-export-go')));

    expect(picker.saveCount, 0);
    expect(find.byKey(const Key('product-pdf-export-toast')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
