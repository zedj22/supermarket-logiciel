// Products → Excel import / export dialog.
//
// What the dialog must never get wrong:
//  * the preview shows the real backend counters and the field-level
//    previous → new changes before anything is written;
//  * applying is a separate, confirmed request with dry_run=false;
//  * the error report is only offered when the file has problems and it
//    posts the same workbook back to the report endpoint.
import 'dart:convert';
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
import 'package:supermarket_pos/features/products/product_transfer_dialog.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/network/api_client.dart';

import '../helpers/settings_fake_adapter.dart';

const Map<String, Object> _preview = <String, Object>{
  'dry_run': true,
  'applied': false,
  'filename': 'products.xlsx',
  'format': 'xlsx',
  'total_rows': 3,
  'created': 1,
  'updated': 1,
  'skipped': 0,
  'failed': 1,
  'unchanged': 0,
  'duplicates': 0,
  'invalid': 1,
  'mapping': <String, Object>{'name': 0},
  'unmapped_columns': <Object>[],
  'ignored_fields': <Object>['current_stock'],
  'blank_rows_ignored': 0,
  'rows': <Object>[
    <String, Object>{
      'row': 2,
      'action': 'update',
      'name': 'Ancien nom',
      'barcode': '123',
      'product_id': 'p-1',
      'duplicate': false,
      'changes': <Object>[
        <String, Object>{
          'field': 'sale_price',
          'previous': '100',
          'new': '150',
        },
      ],
      'messages': <Object>[],
    },
    <String, Object>{
      'row': 3,
      'action': 'create',
      'name': 'Nouveau produit',
      'barcode': '456',
      'duplicate': false,
      'changes': <Object>[],
      'messages': <Object>[],
    },
    <String, Object>{
      'row': 4,
      'action': 'failed',
      'name': 'Ligne invalide',
      'barcode': '789',
      'duplicate': false,
      'changes': <Object>[],
      'messages': <Object>['sale_price: must be >= 0'],
    },
  ],
  'warnings': <Object>[],
};

FakeJsonAdapter _adapter() {
  return FakeJsonAdapter((options) async {
    if (options.path == '/api/v1/products/import') {
      var dryRun = true;
      final data = options.data;
      if (data is FormData) {
        for (final field in data.fields) {
          if (field.key == 'dry_run') dryRun = field.value == 'true';
        }
      }
      return (
        statusCode: 200,
        body: <String, Object>{
          ..._preview,
          'dry_run': dryRun,
          'applied': !dryRun,
          if (!dryRun) 'failed': 0,
        },
      );
    }
    if (options.path == '/api/v1/products/import/error-report') {
      return (statusCode: 200, body: 'errors-bytes');
    }
    if (options.path == '/api/v1/products/export') {
      return (statusCode: 200, body: 'workbook-bytes');
    }
    return (statusCode: 200, body: <String, Object>{});
  });
}

const AuthUser _manager = AuthUser(
  id: 'u-1',
  fullName: 'Manager',
  isActive: true,
  roles: <String>['admin'],
  permissions: <String>[
    'product_view',
    'export_data',
    'product_create',
    'product_update',
  ],
);

class _FakeFilePicker extends FilePicker {
  _FakeFilePicker({this.pickResult, this.savedPath});

  final FilePickerResult? pickResult;
  final String? savedPath;

  int pickCount = 0;
  int saveCount = 0;
  List<String>? lastExtensions;
  String? lastFileName;
  Uint8List? lastBytes;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    pickCount++;
    lastExtensions = allowedExtensions;
    return pickResult;
  }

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

FilePickerResult _xlsxPick() => FilePickerResult(<PlatformFile>[
      PlatformFile(
        name: 'products.xlsx',
        size: 42,
        bytes: Uint8List.fromList(utf8.encode('PK-fake-workbook')),
      ),
    ]);

/// A CSV a user could still reach by typing the name in the picker.
FilePickerResult _csvPick() => FilePickerResult(<PlatformFile>[
      PlatformFile(
        name: 'catalog.csv',
        size: 21,
        bytes: Uint8List.fromList(utf8.encode('name,barcode\nWidget,1\n')),
      ),
    ]);

Future<void> _pump(
  WidgetTester tester, {
  required FakeJsonAdapter adapter,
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
      child: const MaterialApp(
        home: Scaffold(
          body: Center(child: ProductTransferDialog()),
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('preview shows counters and previous → new changes',
      (tester) async {
    final adapter = _adapter();
    final picker = _FakeFilePicker(pickResult: _xlsxPick());
    FilePicker.platform = picker;
    addTearDown(() => FilePicker.platform = FilePickerIO());

    await _pump(tester, adapter: adapter);
    await _tap(tester, find.byKey(const Key('product-transfer-tab-import')));
    await _tap(tester, find.byKey(const Key('product-transfer-pick')));

    final imports = adapter.requests
        .where((r) => r.path == '/api/v1/products/import')
        .toList();
    expect(imports, hasLength(1), reason: 'picking a file previews it');
    final form = imports.single.data as FormData;
    expect(
      form.fields.firstWhere((f) => f.key == 'dry_run').value,
      'true',
    );
    expect(
      form.fields.firstWhere((f) => f.key == 'on_conflict').value,
      'update',
    );

    expect(find.text(AppStrings.t('pt_to_update', 'en')), findsOneWidget);
    expect(find.text(AppStrings.t('pt_to_create', 'en')), findsOneWidget);
    expect(find.text(AppStrings.t('pt_invalid', 'en')), findsOneWidget);
    expect(find.byKey(const Key('product-transfer-preview-chip')),
        findsOneWidget);

    // Field-level diff: localized field label plus both values.
    expect(find.text('Ancien nom'), findsWidgets);
    expect(find.text('Selling price'), findsWidgets);
    expect(find.text('100'), findsWidgets);
    expect(find.text('150'), findsWidgets);

    // The problems section sits below the change table; the ListView is
    // lazy, so scroll it into view before asserting.
    await tester.scrollUntilVisible(
      find.byKey(const Key('product-transfer-problem-4')),
      200,
      scrollable: find.descendant(
        of: find.byKey(const Key('product-transfer-report')),
        matching: find.byType(Scrollable),
      ),
    );
    expect(find.byKey(const Key('product-transfer-problem-4')),
        findsOneWidget);
    expect(find.byKey(const Key('product-transfer-errors')), findsOneWidget);
    expect(find.byKey(const Key('product-transfer-apply')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('applying requires confirmation and sends dry_run=false',
      (tester) async {
    final adapter = _adapter();
    final picker = _FakeFilePicker(pickResult: _xlsxPick());
    FilePicker.platform = picker;
    addTearDown(() => FilePicker.platform = FilePickerIO());

    await _pump(tester, adapter: adapter);
    await _tap(tester, find.byKey(const Key('product-transfer-tab-import')));
    await _tap(tester, find.byKey(const Key('product-transfer-pick')));
    await _tap(tester, find.byKey(const Key('product-transfer-apply')));

    // Nothing is written until the confirmation is accepted.
    var imports = adapter.requests
        .where((r) => r.path == '/api/v1/products/import')
        .toList();
    expect(imports, hasLength(1));

    await _tap(
      tester,
      find.byKey(const Key('product-transfer-confirm-apply')),
    );

    imports = adapter.requests
        .where((r) => r.path == '/api/v1/products/import')
        .toList();
    expect(imports, hasLength(2));
    final form = imports.last.data as FormData;
    expect(
      form.fields.firstWhere((f) => f.key == 'dry_run').value,
      'false',
    );
    expect(find.byKey(const Key('product-transfer-applied-chip')),
        findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the error report posts the workbook back and saves bytes',
      (tester) async {
    final adapter = _adapter();
    final picker = _FakeFilePicker(
      pickResult: _xlsxPick(),
      savedPath: 'C:/tmp/errors.xlsx',
    );
    FilePicker.platform = picker;
    addTearDown(() => FilePicker.platform = FilePickerIO());

    await _pump(tester, adapter: adapter);
    await _tap(tester, find.byKey(const Key('product-transfer-tab-import')));
    await _tap(tester, find.byKey(const Key('product-transfer-pick')));
    await _tap(tester, find.byKey(const Key('product-transfer-errors')));

    final reports = adapter.requests
        .where((r) => r.path == '/api/v1/products/import/error-report')
        .toList();
    expect(reports, hasLength(1));
    expect(picker.saveCount, 1);
    expect(picker.lastBytes, isNotNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an undecodable CSV keeps a visible fix and blocks Apply',
      (tester) async {
    final adapter = FakeJsonAdapter((options) async {
      if (options.path == '/api/v1/products/import') {
        return (
          statusCode: 422,
          body: <String, Object>{
            'error': <String, Object>{
              'code': 'IMPORT_ENCODING_UNSUPPORTED',
              'message': 'The file could not be decoded.',
            },
          },
        );
      }
      return (statusCode: 200, body: <String, Object>{});
    });
    final picker = _FakeFilePicker(pickResult: _xlsxPick());
    FilePicker.platform = picker;
    addTearDown(() => FilePicker.platform = FilePickerIO());

    await _pump(tester, adapter: adapter);
    await _tap(tester, find.byKey(const Key('product-transfer-tab-import')));
    await _tap(tester, find.byKey(const Key('product-transfer-pick')));

    // The picked file is named, the failure stays on screen (not only in a
    // toast) and the localized fix recommends XLSX.
    expect(find.text('products.xlsx'), findsWidgets);
    expect(
      find.byKey(const Key('product-transfer-error')),
      findsOneWidget,
    );
    expect(
      find.text(AppStrings.t('pt_encoding_help', 'en')),
      findsWidgets,
    );

    // No successful preview → Apply is disabled.
    final apply = tester.widget<FilledButton>(
      find.byKey(const Key('product-transfer-apply')),
    );
    expect(apply.onPressed, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a user without export/import permissions sees no tabs',
      (tester) async {
    const viewer = AuthUser(
      id: 'u-9',
      fullName: 'Viewer',
      isActive: true,
      roles: <String>['cashier'],
      permissions: <String>['product_view'],
    );
    final adapter = _adapter();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          localeProvider.overrideWith(
            (ref) => LocaleNotifier()..setLocale(AppLocale.en),
          ),
          currentUserProvider.overrideWithValue(viewer),
          apiClientProvider
              .overrideWithValue(ApiClient(dio: fakeDio(adapter))),
        ],
        child: const MaterialApp(
          home: Scaffold(body: Center(child: ProductTransferDialog())),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('product-transfer-tab-export')), findsNothing);
    expect(find.byKey(const Key('product-transfer-tab-import')), findsNothing);
    expect(adapter.requests, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the export format is fixed to XLSX and the picker accepts '
      '.xlsx only', (tester) async {
    final adapter = _adapter();
    final picker = _FakeFilePicker(pickResult: _xlsxPick());
    FilePicker.platform = picker;
    addTearDown(() => FilePicker.platform = FilePickerIO());

    await _pump(tester, adapter: adapter);

    expect(find.byKey(const Key('pt-format-xlsx')), findsOneWidget);
    expect(find.text(AppStrings.t('dt_format_xlsx', 'en')), findsOneWidget);
    expect(find.text(AppStrings.t('export_csv', 'en')), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const Key('pt-format')),
        matching: find.byType(DropdownButtonFormField<String>),
      ),
      findsNothing,
      reason: 'the format is read-only: there is nothing to choose',
    );

    await _tap(tester, find.byKey(const Key('product-transfer-tab-import')));
    await _tap(tester, find.byKey(const Key('product-transfer-pick')));
    expect(
      picker.lastExtensions,
      <String>['xlsx'],
      reason: 'the file picker must filter CSV out',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a CSV picked by name is explained and never uploaded',
      (tester) async {
    final adapter = _adapter();
    final picker = _FakeFilePicker(pickResult: _csvPick());
    FilePicker.platform = picker;
    addTearDown(() => FilePicker.platform = FilePickerIO());

    await _pump(tester, adapter: adapter);
    await _tap(tester, find.byKey(const Key('product-transfer-tab-import')));
    await _tap(tester, find.byKey(const Key('product-transfer-pick')));

    expect(find.text(AppStrings.t('dt_xlsx_only', 'en')), findsOneWidget);
    expect(find.text('catalog.csv'), findsNothing);
    expect(
      adapter.requests.where((r) => r.path == '/api/v1/products/import'),
      isEmpty,
      reason: 'a CSV must never reach the importer',
    );
    final apply = tester.widget<FilledButton>(
      find.byKey(const Key('product-transfer-apply')),
    );
    expect(apply.onPressed, isNull);
    expect(tester.takeException(), isNull);
  });
}
