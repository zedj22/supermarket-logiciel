// Phase L2-D — the QR action on the Lifetime activation panel.
//
// Pins: the action appears only once a request code exists, it opens a
// centered square dialog whose symbol decodes back to the exact request code,
// Copy inside the dialog copies that same string, Save hands the request code
// and the default PNG name to the file picker (injected — no real dialog and
// no disk write), a failure is reported without closing the dialog, a
// cancelled save is neutral, Close dismisses, long codes are scanned whole,
// and the dialog is translated in Arabic with an RTL layout.
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:qr/qr.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/licensing/activation_panel.dart';
import 'package:supermarket_pos/features/licensing/request_code_qr.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/main.dart'
    show appLocalizationsDelegates, appSupportedLocales;
import 'package:supermarket_pos/network/api_client.dart';

import '../helpers/qr_decoder.dart';

class MockDio extends Mock implements Dio {}

/// Deterministic locale without touching SharedPreferences.
class _FixedLocaleNotifier extends LocaleNotifier {
  _FixedLocaleNotifier(AppLocale locale) {
    state = LocaleState(locale: locale);
  }
}

/// Records every Save call instead of opening a file dialog.
class _FakeExporter {
  _FakeExporter({this.path = 'C:/tmp/KlickPOS_Request_QR.png', this.error});

  final String? path;
  final Object? error;

  int calls = 0;
  String? requestCode;
  String? fileName;
  String? dialogTitle;

  Future<String?> call({
    required String requestCode,
    required String fileName,
    required String dialogTitle,
  }) async {
    calls++;
    this.requestCode = requestCode;
    this.fileName = fileName;
    this.dialogTitle = dialogTitle;
    if (error != null) throw error!;
    return path;
  }
}

const _statusPath = '/api/v1/license/status';
const _requestPath = '/api/v1/license/activation-request';
const _requestCode = 'SMPr1.TESTREQ';
const _fingerprintCode = 'ABCD-1234';

Map<String, dynamic> _statusPayload() => <String, dynamic>{
  'mode': 'trial',
  'status': 'active',
  'license_type': null,
  'license_id': null,
  'activated_at': null,
  'trial': <String, dynamic>{
    'mode': 'trial',
    'status': 'active',
    'trial_active': true,
    'trial_expired': false,
    'expires_at': '2099-01-01T00:00:00Z',
    'remaining_seconds': 777600,
    'trial_days': 10,
  },
};

Response<dynamic> _response(String path, Object? data) => Response<dynamic>(
  requestOptions: RequestOptions(path: path),
  statusCode: 200,
  data: data,
);

DioException _network(String path) => DioException.connectionError(
  requestOptions: RequestOptions(path: path),
  reason: 'connection refused',
);

void main() {
  late MockDio dio;
  late String requestCode;
  late List<MethodCall> clipboard;

  setUp(() {
    dio = MockDio();
    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(BaseOptions());
    requestCode = _requestCode;
    when(
      () => dio.get(_statusPath),
    ).thenAnswer((_) async => _response(_statusPath, _statusPayload()));
    when(() => dio.post(_requestPath)).thenAnswer(
      (_) async => _response(_requestPath, {
        'request_code': requestCode,
        'fingerprint_display_code': _fingerprintCode,
      }),
    );
  });

  Future<void> pumpPanel(
    WidgetTester tester, {
    RequestQrExporter? exporter,
    AppLocale locale = AppLocale.en,
    bool captureClipboard = false,
  }) async {
    tester.view.physicalSize = const Size(1000, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    clipboard = <MethodCall>[];
    if (captureClipboard) {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          clipboard.add(call);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
    }

    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
          localeProvider.overrideWith((ref) => _FixedLocaleNotifier(locale)),
          if (exporter != null)
            requestQrExporterProvider.overrideWithValue(exporter),
        ],
        child: MaterialApp(
          locale: ui.Locale(locale.name),
          supportedLocales: appSupportedLocales,
          localizationsDelegates: appLocalizationsDelegates,
          home: const Scaffold(
            body: Center(
              child: SizedBox(
                width: 560,
                child: ActivationPanel(licensed: false),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openQr(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('license-activation-qr-button')));
    await tester.pumpAndSettle();
  }

  QrImage dialogQrImage(WidgetTester tester) {
    final paint = tester.widget<CustomPaint>(
      find
          .descendant(
            of: find.byKey(const Key('request-qr-symbol')),
            matching: find.byType(CustomPaint),
          )
          .first,
    );
    return (paint.painter! as RequestQrPainter).image;
  }

  group('the QR action', () {
    testWidgets('opens a centered square dialog that decodes to the exact '
        'request code', (tester) async {
      await pumpPanel(tester);
      expect(
        find.byKey(const Key('license-activation-qr-button')),
        findsOneWidget,
      );

      await openQr(tester);

      expect(find.byKey(const Key('request-qr-dialog')), findsOneWidget);
      expect(
        find.text(AppStrings.t('license_activation_qr_instruction', 'en')),
        findsOneWidget,
      );
      // Centered in the 1000px-wide window and fully inside it.
      final symbol = tester.getRect(find.byKey(const Key('request-qr-symbol')));
      expect((symbol.center.dx - 500).abs(), lessThan(1));
      expect(symbol.left, greaterThan(0));
      expect(symbol.right, lessThan(1000));
      expect(symbol.top, greaterThan(0));
      expect(symbol.bottom, lessThan(1400));

      // Square, and the symbol reads back to the panel's exact code.
      expect(symbol.width, symbol.height);
      expect(decodeQrPayload(dialogQrImage(tester)), _requestCode);
    });

    testWidgets('is not offered when the request itself failed', (
      tester,
    ) async {
      when(() => dio.post(_requestPath)).thenThrow(_network(_requestPath));

      await pumpPanel(tester);

      expect(find.byKey(const Key('license-activation-error')), findsOneWidget);
      expect(
        find.byKey(const Key('license-activation-qr-button')),
        findsNothing,
      );
    });
  });

  group('dialog actions', () {
    testWidgets('Copy copies the same request code and keeps the dialog open', (
      tester,
    ) async {
      await pumpPanel(tester, captureClipboard: true);
      await openQr(tester);

      await tester.tap(find.byKey(const Key('request-qr-copy')));
      await tester.pumpAndSettle();

      final copied = clipboard
          .where((call) => call.method == 'Clipboard.setData')
          .toList();
      expect(copied, hasLength(1));
      expect((copied.single.arguments as Map)['text'], _requestCode);
      expect(
        find.text(AppStrings.t('license_activation_copied', 'en')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('request-qr-dialog')), findsOneWidget);
    });

    testWidgets('Save hands the code and the default PNG name to the picker', (
      tester,
    ) async {
      final exporter = _FakeExporter();
      await pumpPanel(tester, exporter: exporter.call);
      await openQr(tester);

      await tester.tap(find.byKey(const Key('request-qr-save')));
      await tester.pumpAndSettle();

      expect(exporter.calls, 1);
      expect(exporter.requestCode, _requestCode);
      expect(exporter.fileName, 'KlickPOS_Request_QR.png');
      expect(exporter.dialogTitle, isNotEmpty);
      expect(
        find.text(AppStrings.t('license_activation_qr_saved', 'en')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('request-qr-dialog')), findsOneWidget);
    });

    testWidgets('a failing save is reported and the dialog stays', (
      tester,
    ) async {
      final exporter = _FakeExporter(error: StateError('disk unavailable'));
      await pumpPanel(tester, exporter: exporter.call);
      await openQr(tester);

      await tester.tap(find.byKey(const Key('request-qr-save')));
      await tester.pumpAndSettle();

      expect(
        find.text(AppStrings.t('license_activation_qr_failed', 'en')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('request-qr-dialog')), findsOneWidget);
    });

    testWidgets('a cancelled file dialog is neutral', (tester) async {
      final exporter = _FakeExporter(path: null);
      await pumpPanel(tester, exporter: exporter.call);
      await openQr(tester);

      await tester.tap(find.byKey(const Key('request-qr-save')));
      await tester.pumpAndSettle();

      expect(exporter.calls, 1);
      expect(find.byKey(const Key('request-qr-status')), findsNothing);
      expect(find.byKey(const Key('request-qr-dialog')), findsOneWidget);
    });

    testWidgets('Close dismisses the dialog', (tester) async {
      await pumpPanel(tester);
      await openQr(tester);

      await tester.tap(find.byKey(const Key('request-qr-close')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('request-qr-dialog')), findsNothing);
      expect(
        find.byKey(const Key('license-activation-qr-button')),
        findsOneWidget,
      );
    });
  });

  group('long codes and localization', () {
    testWidgets('a long request code is scanned whole', (tester) async {
      requestCode = 'SMPr1.${'B' * 200}';
      await pumpPanel(tester);
      await openQr(tester);

      final image = dialogQrImage(tester);
      expect(image.typeNumber, greaterThan(1));
      final decoded = decodeQrPayload(image);
      expect(decoded, requestCode);
      expect(decoded, hasLength(requestCode.length));
    });

    testWidgets('Arabic renders translated labels in RTL', (tester) async {
      await pumpPanel(tester, locale: AppLocale.ar);
      await openQr(tester);

      expect(
        tester
            .widget<Directionality>(find.byType(Directionality))
            .textDirection,
        TextDirection.rtl,
      );
      expect(
        find.text(AppStrings.t('license_activation_qr_title', 'ar')),
        findsOneWidget,
      );
      expect(
        find.text(AppStrings.t('license_activation_qr_instruction', 'ar')),
        findsOneWidget,
      );
      expect(
        find.text(AppStrings.t('license_activation_qr_save', 'ar')),
        findsOneWidget,
      );
      expect(
        find.text(AppStrings.t('license_activation_qr_close', 'ar')),
        findsOneWidget,
      );
      expect(decodeQrPayload(dialogQrImage(tester)), requestCode);
    });
  });
}
