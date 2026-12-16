// Purchase print preview — "Show expected benefit information" option.
//
// Contract covered:
// - purchase invoice and adjusted statement previews offer the option;
// - it defaults to ON (show_expected_benefit: true in the print request);
// - toggling OFF re-fetches the preview with show_expected_benefit: false
//   without touching stored purchase data;
// - switching paper keeps the current choice;
// - the previewed bytes (and the bytes handed to printing) are the ones
//   rendered with the selected option — preview matches print;
// - sale/other documents do not show the option.
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/pos/pdf_preview.dart';
import 'package:supermarket_pos/features/pos/print_flow.dart';
import 'package:supermarket_pos/features/pos/print_service.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/main.dart' show appLocalizationsDelegates;
import 'package:supermarket_pos/network/api_client.dart';

class MockDio extends Mock implements Dio {}

class _FixedLocale extends LocaleNotifier {
  _FixedLocale(AppLocale appLocale) {
    state = LocaleState(locale: appLocale);
  }
}

class _FakePreview implements PdfPreviewBuilder {
  final List<Uint8List> bytes = <Uint8List>[];
  final List<String> papers = <String>[];

  @override
  Widget build(
    Uint8List data, {
    required String paper,
    required String filename,
  }) {
    bytes.add(data);
    papers.add(paper);
    return Text('preview:${data.length}:$paper');
  }
}

class _RecordingPrinter implements PrintService {
  final List<Uint8List> printed = <Uint8List>[];
  final List<String> papers = <String>[];

  @override
  Future<void> printPdf(
    Uint8List bytes, {
    required String paper,
    String? filename,
    double? pageWidthMm,
    double? pageHeightMm,
  }) async {
    printed.add(bytes);
    papers.add(paper);
  }

  @override
  Future<void> printText(String text) async {}
}

class _Harness {
  _Harness({this.secondPrintGate}) {
    dio = MockDio();
    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(BaseOptions());
    when(
      () => dio.post<Uint8List>(
        any(),
        data: any(named: 'data'),
        options: any(named: 'options'),
      ),
    ).thenAnswer(_answer);
    when(
      () => dio.post<Uint8List>(any(), data: any(named: 'data')),
    ).thenAnswer(_answer);
  }

  final Completer<void>? secondPrintGate;
  final _FakePreview preview = _FakePreview();
  final _RecordingPrinter printer = _RecordingPrinter();
  final List<Map<String, dynamic>> requests = <Map<String, dynamic>>[];
  late final MockDio dio;

  Future<Response<Uint8List>> _answer(Invocation invocation) async {
    final path = invocation.positionalArguments.first as String? ?? '';
    final raw = invocation.namedArguments[#data];
    final data = raw is Map
        ? Map<String, dynamic>.from(raw)
        : <String, dynamic>{};
    if (path.contains('/api/v1/print')) {
      requests.add(data);
      if (requests.length == 2 && secondPrintGate != null) {
        await secondPrintGate!.future;
      }
    }
    // Distinct byte payloads per option so preview/print parity is visible.
    final show = data['show_expected_benefit'] != false;
    final body = show
        ? Uint8List.fromList(<int>[1, 2, 3])
        : Uint8List.fromList(<int>[4, 5, 6, 7]);
    return Response<Uint8List>(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: body,
      headers: Headers.fromMap({
        'content-disposition': <String>[
          'attachment; filename="${data['document_type'] ?? 'doc'}.pdf"',
        ],
      }),
    );
  }
}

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

Future<void> _pumpPreview(
  WidgetTester tester, {
  required _Harness harness,
  required String documentType,
}) async {
  tester.view.physicalSize = const Size(1600, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: harness.dio)),
        credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
        localeProvider.overrideWith((ref) => _FixedLocale(AppLocale.en)),
        pdfPreviewProvider.overrideWithValue(harness.preview),
        printServiceProvider.overrideWithValue(harness.printer),
      ],
      child: MaterialApp(
        locale: const Locale('en'),
        supportedLocales: const [Locale('ar'), Locale('fr'), Locale('en')],
        localizationsDelegates: appLocalizationsDelegates,
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              key: const Key('open-preview'),
              onPressed: () => showDocumentPrintFlow(
                context,
                documentType: documentType,
                documentId: 'p-1',
                initialPaper: 'A4',
                papers: const ['A4', '80mm'],
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.byKey(const Key('open-preview')));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => registerFallbackValue(<String, dynamic>{}));

  testWidgets('purchase preview defaults ON and toggle hides benefit in PDF', (
    tester,
  ) async {
    final harness = _Harness();
    await _pumpPreview(tester, harness: harness, documentType: 'purchase');
    expect(find.byKey(const Key('print-preview-dialog')), findsOneWidget);
    expect(
      find.byKey(const Key('print-show-expected-benefit')),
      findsOneWidget,
    );
    final toggle = tester.widget<CheckboxListTile>(
      find.byKey(const Key('print-show-expected-benefit')),
    );
    expect(toggle.value, isTrue);
    expect(harness.requests, hasLength(1));
    expect(harness.requests.first['paper'], 'A4');
    expect(harness.requests.first['show_expected_benefit'], isTrue);
    expect(harness.preview.bytes.last, Uint8List.fromList([1, 2, 3]));

    // Turn the option OFF: preview re-fetches without the benefit block.
    await tester.tap(find.byKey(const Key('print-show-expected-benefit')));
    await tester.pumpAndSettle();
    expect(harness.requests, hasLength(2));
    expect(harness.requests.last['show_expected_benefit'], isFalse);
    expect(harness.preview.bytes.last, Uint8List.fromList([4, 5, 6, 7]));

    // Switching paper keeps the current choice.
    await tester.tap(find.text(AppStrings.t('paper_80mm', 'en')));
    await tester.pumpAndSettle();
    expect(harness.requests, hasLength(3));
    expect(harness.requests.last['paper'], '80mm');
    expect(harness.requests.last['show_expected_benefit'], isFalse);
    expect(harness.preview.papers.last, '80mm');
    expect(harness.preview.bytes.last, Uint8List.fromList([4, 5, 6, 7]));

    // The exact previewed bytes are handed to printing.
    await tester.tap(find.byKey(const Key('print-preview-confirm')));
    await tester.pumpAndSettle();
    expect(harness.printer.printed, hasLength(1));
    expect(harness.printer.printed.single, Uint8List.fromList([4, 5, 6, 7]));
    expect(harness.printer.papers.single, '80mm');
  });

  testWidgets('preview output actions stay blocked while an option reloads', (
    tester,
  ) async {
    final gate = Completer<void>();
    final harness = _Harness(secondPrintGate: gate);
    await _pumpPreview(tester, harness: harness, documentType: 'purchase');
    await tester.tap(find.byKey(const Key('print-show-expected-benefit')));
    await tester.pump();
    expect(harness.requests, hasLength(2));
    expect(find.byKey(const Key('print-preview-loading')), findsOneWidget);
    final save = tester.widget<TextButton>(
      find.byKey(const Key('print-save-pdf')),
    );
    expect(save.onPressed, isNull);
    final confirm = tester.widget<ElevatedButton>(
      find.byKey(const Key('print-preview-confirm')),
    );
    expect(confirm.onPressed, isNull);
    gate.complete();
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextButton>(find.byKey(const Key('print-save-pdf')))
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('adjusted statement preview also offers the option', (
    tester,
  ) async {
    final harness = _Harness();
    await _pumpPreview(
      tester,
      harness: harness,
      documentType: 'purchase_statement',
    );
    expect(
      find.byKey(const Key('print-show-expected-benefit')),
      findsOneWidget,
    );
    expect(harness.requests.first['document_type'], 'purchase_statement');
    expect(harness.requests.first['show_expected_benefit'], isTrue);
    await tester.tap(find.byKey(const Key('print-show-expected-benefit')));
    await tester.pumpAndSettle();
    expect(harness.requests.last['show_expected_benefit'], isFalse);
  });

  testWidgets('non-purchase documents do not show the option', (tester) async {
    final harness = _Harness();
    await _pumpPreview(tester, harness: harness, documentType: 'sale');
    expect(find.byKey(const Key('print-show-expected-benefit')), findsNothing);
    expect(
      harness.requests.first.containsKey('show_expected_benefit'),
      isFalse,
    );
  });
}
