// Purchase printing — preview must COMPLETE into the Windows print flow.
//
// Regression pin: before this fix the purchase detail and the purchase
// success toast opened `showPrintPreviewDialog` and dropped its result.
// The preview closed, no `printPdf` call was made, so the native Windows
// Print Setup dialog never opened and nothing printed.
//
// These tests drive the real PurchaseDetailDialog / purchase toast with
// the shared preview seam and a recording PrintService, and assert:
// 1. the purchase print action reaches `printPdf` (native dialog seam);
// 2. the SAME previewed bytes are printed;
// 3. original invoice and adjusted statement both work;
// 4. 80 mm and A4 are requested correctly;
// 5. ar / fr / en are sent to the renderer;
// 6. document-generation and printer failures are visible, never silent.
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/permission_helpers.dart';
import 'package:supermarket_pos/features/pos/pdf_preview.dart';
import 'package:supermarket_pos/features/pos/print_service.dart';
import 'package:supermarket_pos/features/purchases/purchase_detail_dialog.dart';
import 'package:supermarket_pos/features/purchases/purchase_success_toast.dart';
import 'package:supermarket_pos/features/purchases/purchases_providers.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/main.dart' show appLocalizationsDelegates;
import 'package:supermarket_pos/network/api_client.dart';

import '../helpers/settings_fake_adapter.dart';

class MockDio extends Mock implements Dio {}

Map<String, dynamic> _detailJson({bool withReturns = false}) => {
  'id': 'p-1',
  'invoice_number': 'PUR-20261211-101500-123-abc',
  'status': 'received',
  'supplier_id': 's-1',
  'supplier_name': 'SARL Alimentation',
  'subtotal': '1000.000',
  'discount': '0.000',
  'total': '1000.000',
  'paid': '400.000',
  'remaining': '600.000',
  'purchase_date': '2026-12-11T10:15:00Z',
  'received_at': '2026-12-11T10:16:00Z',
  'lines': [
    {
      'id': 'l-1',
      'product_id': 'prod-1',
      'product_name': 'Sugar 1kg',
      'product_unit': 'piece',
      'quantity': '10.000',
      'unit_cost': '100.000',
      'base_qty_equivalent': '10.000',
      'line_total': '1000.000',
      'original_line_total': '1000.000',
      'returned_quantity': withReturns ? '2.000' : '0.000',
      'remaining_returnable_quantity': withReturns ? '8.000' : '10.000',
      'returned_line_amount': withReturns ? '200.000' : '0.000',
      'net_line_total': withReturns ? '800.000' : '1000.000',
    },
  ],
  if (withReturns) ...{
    'returned_total': '200.000',
    'net_total': '800.000',
    'original_quantity_total': '10.000',
    'returned_quantity_total': '2.000',
    'remaining_quantity_total': '8.000',
    'applied_payable_reduction': '200.000',
    'unapplied_return_amount': '0.000',
    'net_remaining': '600.000',
    'returns': [
      {
        'id': 'r-1',
        'return_number': 'PRET-20261211-120000-001',
        'purchase_id': 'p-1',
        'invoice_number': 'PUR-20261211-101500-123-abc',
        'subtotal': '200.000',
        'total': '200.000',
        'payable_reduction': '200.000',
        'unapplied_amount': '0.000',
        'return_date': '2026-12-11T12:00:00Z',
        'lines': [],
      },
    ],
  },
};

class _FixedLocale extends LocaleNotifier {
  _FixedLocale(AppLocale appLocale) {
    state = LocaleState(locale: appLocale);
  }
}

class _FixedDetail extends PurchaseDetailNotifier {
  _FixedDetail(super.dio, super.id);
}

class _FakePdfPreview implements PdfPreviewBuilder {
  final List<Uint8List> received = <Uint8List>[];
  final List<String> papers = <String>[];
  final List<String> filenames = <String>[];

  @override
  Widget build(
    Uint8List bytes, {
    required String paper,
    required String filename,
  }) {
    received.add(bytes);
    papers.add(paper);
    filenames.add(filename);
    return Text('preview:${bytes.length}:$paper');
  }
}

class _RecordingPrintService implements PrintService {
  _RecordingPrintService({this.fail = false});

  final bool fail;
  final List<Uint8List> printedPdfs = <Uint8List>[];
  final List<String> printedPapers = <String>[];
  final List<String?> printedFilenames = <String?>[];

  @override
  Future<void> printPdf(
    Uint8List bytes, {
    required String paper,
    String? filename,
    double? pageWidthMm,
    double? pageHeightMm,
  }) async {
    if (fail) {
      throw const PrintServiceException('no printer available');
    }
    printedPdfs.add(bytes);
    printedPapers.add(paper);
    printedFilenames.add(filename);
  }

  @override
  Future<void> printText(String text) async {}
}

Response<dynamic> _pdfResponse(String path, List<int> bytes) =>
    Response<dynamic>(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: Uint8List.fromList(bytes),
      headers: Headers.fromMap(<String, List<String>>{
        'content-disposition': <String>[
          'attachment; filename="purchase_PUR-1.pdf"',
        ],
      }),
    );

DioException _renderFailure(String path) => DioException(
  requestOptions: RequestOptions(path: path),
  type: DioExceptionType.badResponse,
  response: Response<dynamic>(
    requestOptions: RequestOptions(path: path),
    statusCode: 500,
    data: <String, dynamic>{
      'error': <String, dynamic>{
        'code': 'PRINT_RENDER_FAILED',
        'message': 'render failed',
      },
    },
  ),
);

/// Dio that serves the purchase detail GET and records every `/print` POST.
class _Harness {
  _Harness({this.failRender = false}) {
    requests = <Map<String, dynamic>>[];
    dio = MockDio();
    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(BaseOptions());

    Future<Response<Uint8List>> answer(Invocation invocation) async {
      final path = invocation.positionalArguments.first as String? ?? '';
      final raw = invocation.namedArguments[#data];
      final data = raw is Map
          ? Map<String, dynamic>.from(raw)
          : <String, dynamic>{};
      requests.add(data);
      final out = failRender
          ? throw _renderFailure(path)
          : _pdfResponse(path, <int>[37, 80, 68, 70]);
      return Response<Uint8List>(
        requestOptions: out.requestOptions,
        statusCode: out.statusCode,
        data: out.data as Uint8List?,
        headers: out.headers,
      );
    }

    when(
      () => dio.post<Uint8List>(
        any(),
        data: any(named: 'data'),
        options: any(named: 'options'),
      ),
    ).thenAnswer(answer);
    when(
      () => dio.post<Uint8List>(any(), data: any(named: 'data')),
    ).thenAnswer(answer);
  }

  final bool failRender;
  late final MockDio dio;
  late final List<Map<String, dynamic>> requests;
  final _FakePdfPreview preview = _FakePdfPreview();
}

Dio _detailDio(Map<String, dynamic> json) =>
    fakeDio(FakeJsonAdapter((options) async => (statusCode: 200, body: json)));

Future<void> _pumpDetail(
  WidgetTester tester, {
  required _Harness harness,
  required PrintService printer,
  AppLocale locale = AppLocale.en,
  bool withReturns = false,
}) async {
  tester.view.physicalSize = const Size(1600, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final json = _detailJson(withReturns: withReturns);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        localeProvider.overrideWith((ref) => _FixedLocale(locale)),
        apiClientProvider.overrideWithValue(ApiClient(dio: harness.dio)),
        purchaseDetailProvider(
          'p-1',
        ).overrideWith((ref) => _FixedDetail(_detailDio(json), 'p-1')),
        hasPermissionProvider.overrideWith((ref, scope) => true),
        pdfPreviewProvider.overrideWithValue(harness.preview),
        printServiceProvider.overrideWithValue(printer),
      ],
      child: MaterialApp(
        locale: Locale(locale.name),
        supportedLocales: const [Locale('ar'), Locale('fr'), Locale('en')],
        localizationsDelegates: appLocalizationsDelegates,
        home: const Scaffold(
          body: Center(child: PurchaseDetailDialog(purchaseId: 'p-1')),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
}

Future<void> _openPreview(
  WidgetTester tester, {
  required Key button,
  String? paperLabel,
}) async {
  await tester.tap(find.byKey(button));
  await tester.pumpAndSettle();
  if (paperLabel != null) {
    await tester.tap(find.text(paperLabel));
    await tester.pumpAndSettle();
  }
  expect(find.byKey(const Key('print-preview-dialog')), findsOneWidget);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() => registerFallbackValue(<String, dynamic>{}));

  testWidgets('original purchase invoice prints the previewed A4 bytes '
      'through the Windows print service', (tester) async {
    final harness = _Harness();
    final printer = _RecordingPrintService();
    await _pumpDetail(tester, harness: harness, printer: printer);

    await _openPreview(tester, button: const Key('purchase-detail-print'));

    // The document was generated by the shared purchase endpoint.
    expect(harness.requests, hasLength(1));
    expect(harness.requests.single['document_type'], 'purchase');
    expect(harness.requests.single['document_id'], 'p-1');
    expect(harness.requests.single['paper'], 'A4');

    // Confirm → the POS print mechanism (native Windows dialog seam).
    await tester.tap(find.byKey(const Key('print-preview-confirm')));
    await tester.pumpAndSettle();

    expect(printer.printedPdfs, hasLength(1));
    expect(printer.printedPdfs.single, harness.preview.received.single);
    expect(printer.printedPapers, ['A4']);
    expect(printer.printedFilenames.single, 'purchase_PUR-1.pdf');
    expect(find.byKey(const Key('print-failed-toast')), findsNothing);
  });

  testWidgets('80 mm continuous-roll purchase receipt is fetched and printed '
      'as 80mm', (tester) async {
    final harness = _Harness();
    final printer = _RecordingPrintService();
    await _pumpDetail(tester, harness: harness, printer: printer);

    await _openPreview(
      tester,
      button: const Key('purchase-detail-print'),
      paperLabel: AppStrings.t('paper_80mm', 'en'),
    );

    expect(harness.requests.last['paper'], '80mm');
    expect(harness.preview.papers.last, '80mm');

    await tester.tap(find.byKey(const Key('print-preview-confirm')));
    await tester.pumpAndSettle();

    expect(printer.printedPapers, ['80mm']);
    expect(printer.printedPdfs.single, harness.preview.received.last);
  });

  testWidgets('adjusted purchase statement prints via the same flow', (
    tester,
  ) async {
    final harness = _Harness();
    final printer = _RecordingPrintService();
    await _pumpDetail(
      tester,
      harness: harness,
      printer: printer,
      withReturns: true,
    );

    await _openPreview(
      tester,
      button: const Key('purchase-detail-print-statement'),
    );
    expect(harness.requests.last['document_type'], 'purchase_statement');

    await tester.tap(find.byKey(const Key('print-preview-confirm')));
    await tester.pumpAndSettle();

    expect(printer.printedPdfs, hasLength(1));
    expect(printer.printedPapers, ['A4']);
  });

  testWidgets('purchase print sends the active ar / fr / en locale', (
    tester,
  ) async {
    for (final locale in AppLocale.values) {
      final harness = _Harness();
      await _pumpDetail(
        tester,
        harness: harness,
        printer: _RecordingPrintService(),
        locale: locale,
      );
      await _openPreview(tester, button: const Key('purchase-detail-print'));
      expect(harness.requests.single['locale'], locale.name);
      await tester.tap(find.byKey(const Key('print-preview-cancel')));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('document-generation failure is visible and prints nothing', (
    tester,
  ) async {
    final harness = _Harness(failRender: true);
    final printer = _RecordingPrintService();
    await _pumpDetail(tester, harness: harness, printer: printer);

    await tester.tap(find.byKey(const Key('purchase-detail-print')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('print-preview-error')), findsOneWidget);
    expect(
      find.text(AppStrings.t('print_render_failed', 'en')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<ElevatedButton>(
            find.byKey(const Key('print-preview-confirm')),
          )
          .onPressed,
      isNull,
    );
    expect(printer.printedPdfs, isEmpty);
  });

  testWidgets('printer failure shows a visible error toast, never success', (
    tester,
  ) async {
    final harness = _Harness();
    final printer = _RecordingPrintService(fail: true);
    await _pumpDetail(tester, harness: harness, printer: printer);

    await _openPreview(tester, button: const Key('purchase-detail-print'));
    await tester.tap(find.byKey(const Key('print-preview-confirm')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('print-failed-toast')), findsOneWidget);
    expect(
      find.textContaining(AppStrings.t('print_failed', 'en')),
      findsOneWidget,
    );
    expect(printer.printedPdfs, isEmpty);
  });

  testWidgets('the purchase success toast Print action also reaches printPdf', (
    tester,
  ) async {
    final harness = _Harness();
    final printer = _RecordingPrintService();
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          localeProvider.overrideWith((ref) => _FixedLocale(AppLocale.en)),
          apiClientProvider.overrideWithValue(ApiClient(dio: harness.dio)),
          pdfPreviewProvider.overrideWithValue(harness.preview),
          printServiceProvider.overrideWithValue(printer),
        ],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                key: const Key('show-toast'),
                onPressed: () => showPurchaseSuccessToast(
                  context,
                  message: 'Purchase received',
                  loc: 'en',
                  toastKey: const Key('purchase-toast'),
                  printActionKey: const Key('purchase-toast-print'),
                  invoiceNumber: 'PUR-1',
                  purchaseId: 'p-1',
                ),
                child: const Text('show'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.byKey(const Key('show-toast')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('purchase-toast-print')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('print-preview-dialog')), findsOneWidget);
    expect(harness.requests.single['document_type'], 'purchase');

    await tester.tap(find.byKey(const Key('print-preview-confirm')));
    await tester.pumpAndSettle();

    expect(printer.printedPdfs, hasLength(1));
    expect(printer.printedPapers, ['A4']);
  });
}
