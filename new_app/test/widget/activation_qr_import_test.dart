// Phase L2-E — importing a signed activation code from a QR image.
//
// Pins: a saved QR image fills the activation field with the exact code and
// is submitted only when the owner presses Activate (never automatically),
// the request goes to the existing endpoint with the exact decoded text, the
// existing backend errors still drive the failure sentences, images with no
// code / unreadable files / unsupported files are reported, a sheet with
// several codes asks which one to use, manual entry keeps working, and the
// labels are translated (including Arabic RTL).
//
// Every test that mounts a license card unmounts before returning: the trial
// card owns a one-minute refresh timer that must not outlive the test.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/licensing/activation_qr_import.dart';
import 'package:supermarket_pos/features/licensing/license_info.dart';
import 'package:supermarket_pos/features/licensing/license_providers.dart';
import 'package:supermarket_pos/features/licensing/license_snapshot.dart';
import 'package:supermarket_pos/features/licensing/licensing_screen.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/main.dart'
    show appLocalizationsDelegates, appSupportedLocales;
import 'package:supermarket_pos/network/api_client.dart';

import '../helpers/qr_image_fixtures.dart';

class MockDio extends Mock implements Dio {}

class _NoSessionCredentialStorage extends SecureCredentialStorage {
  @override
  Future<bool> hasToken() async => false;
  @override
  Future<String?> readToken() async => null;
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
  Future<List<String>> readUserRoles() async => const [];
  @override
  Future<List<String>> readUserPermissions() async => const [];
  @override
  Future<void> clearAll() async {}
}

/// Deterministic locale without touching SharedPreferences.
class _FixedLocaleNotifier extends LocaleNotifier {
  _FixedLocaleNotifier(AppLocale locale) {
    state = LocaleState(locale: locale);
  }
}

const _statusPath = '/api/v1/license/status';
const _requestPath = '/api/v1/license/activation-request';
const _activatePath = '/api/v1/license/activate';
const _setupCheckPath = '/api/v1/auth/setup/check';

const _requestCode = 'SMPr1.TESTREQ';
const _fingerprintCode = 'ABCD-1234';

/// A realistic signed activation code (payload + 64-byte signature).
final String _activationCode = 'SMP1.${'A' * 64}.${'B' * 103}';

Response<dynamic> _resp(String path, Object? data) => Response<dynamic>(
  requestOptions: RequestOptions(path: path),
  statusCode: 200,
  data: data,
);

DioException _envelope(int status, String code) => DioException(
  requestOptions: RequestOptions(path: _activatePath),
  type: DioExceptionType.badResponse,
  response: Response<dynamic>(
    requestOptions: RequestOptions(path: _activatePath),
    statusCode: status,
    data: {
      'error': {
        'code': code,
        'message': 'backend text for $code',
        'details': <String, dynamic>{},
      },
    },
  ),
);

Map<String, dynamic> _trialStatusPayload({String status = 'active'}) =>
    <String, dynamic>{
      'mode': status == 'active' ? 'trial' : 'trial_expired',
      'status': status,
      'license_type': null,
      'license_id': null,
      'activated_at': null,
      'trial': <String, dynamic>{
        'mode': status == 'active' ? 'trial' : 'trial_expired',
        'status': status,
        'trial_active': status == 'active',
        'trial_expired': status != 'active',
        'expires_at': status == 'active'
            ? '2099-01-01T00:00:00Z'
            : '2020-01-01T00:00:00Z',
        'remaining_seconds': status == 'active' ? 777600 : 0,
        'trial_days': 10,
      },
    };

Map<String, dynamic> _lifetimeStatusPayload() => <String, dynamic>{
  'mode': 'lifetime',
  'status': 'active',
  'license_type': 'lifetime',
  'license_id': 'LIC-42',
  'activated_at': '2026-11-03T09:30:00Z',
  'trial': _trialStatusPayload(status: 'expired')['trial'],
};

LicenseInfo _trialInfo({required bool expired}) => LicenseInfo(
  mode: expired ? LicenseMode.trialExpired : LicenseMode.trial,
  status: expired ? LicenseStatus.expired : LicenseStatus.active,
  trialActive: !expired,
  trialExpired: expired,
  remainingSeconds: expired ? 0 : 777600,
  firstLaunchAt: DateTime.now().subtract(const Duration(days: 1)),
  expiresAt: expired
      ? DateTime.now().subtract(const Duration(days: 1))
      : DateTime.now().add(const Duration(days: 8)),
  trialDays: 10,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MockDio dio;
  late Map<String, dynamic> statusBody;

  // The picker seam: tests assign what the file dialog would have returned
  // (`null` means the owner cancelled).
  PickedActivationQrImage? picked;

  setUp(() {
    dio = MockDio();
    picked = null;
    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(BaseOptions());
    statusBody = _trialStatusPayload();
    when(
      () => dio.get(_setupCheckPath),
    ).thenAnswer((_) async => _resp(_setupCheckPath, {'setup_needed': false}));
    when(
      () => dio.get(_statusPath),
    ).thenAnswer((_) async => _resp(_statusPath, statusBody));
    when(() => dio.post(_requestPath)).thenAnswer(
      (_) async => _resp(_requestPath, {
        'request_code': _requestCode,
        'fingerprint_display_code': _fingerprintCode,
      }),
    );
  });

  Future<void> pumpScreen(
    WidgetTester tester, {
    LicenseInfo? license,
    LicenseSnapshot? snapshot,
    AppLocale locale = AppLocale.en,
  }) async {
    tester.view.physicalSize = const Size(900, 1900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
          credentialStorageProvider.overrideWithValue(
            _NoSessionCredentialStorage(),
          ),
          activationQrImagePickerProvider.overrideWith(
            (ref) =>
                ({required String dialogTitle}) async => picked,
          ),
          localeProvider.overrideWith((ref) => _FixedLocaleNotifier(locale)),
          if (license != null)
            licenseStatusProvider.overrideWith((ref) => license),
          if (snapshot != null)
            licenseSnapshotProvider.overrideWith((ref) => snapshot),
        ],
        child: MaterialApp(
          locale: ui.Locale(locale.name),
          supportedLocales: appSupportedLocales,
          localizationsDelegates: appLocalizationsDelegates,
          home: const LicensingScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> unmount(WidgetTester tester) =>
      tester.pumpWidget(const SizedBox());

  // Rasterizing the fixture is an engine callback, so it runs outside the
  // fake-async zone — otherwise awaiting it deadlocks the test.
  Future<void> importImage(
    WidgetTester tester, {
    required String name,
    required FutureOr<Uint8List> bytes,
  }) async {
    final data = bytes is Uint8List
        ? bytes
        : await tester.runAsync(() => bytes);
    picked = PickedActivationQrImage(name: name, bytes: data!);
    await tester.tap(find.byKey(const Key('license-activation-import-qr')));
    await tester.pumpAndSettle();
  }

  Map<String, dynamic> capturedActivationBody(WidgetTester tester) {
    final captured = verify(
      () => dio.post(_activatePath, data: captureAny(named: 'data')),
    ).captured.single;
    return Map<String, dynamic>.from(captured as Map);
  }

  String fieldText(WidgetTester tester) => tester
      .widget<TextField>(find.byKey(const Key('license-activation-input')))
      .controller!
      .text;

  group('importing a saved activation QR image', () {
    testWidgets('fills the field with the exact code and activates it only on '
        'Activate', (tester) async {
      when(
        () => dio.post(_activatePath, data: any(named: 'data')),
      ).thenAnswer((_) async => _resp(_activatePath, _lifetimeStatusPayload()));
      statusBody = _lifetimeStatusPayload();

      await pumpScreen(tester, license: _trialInfo(expired: false));
      await importImage(
        tester,
        name: 'klickpos-activation.png',
        bytes: qrImagePng(_activationCode),
      );

      expect(
        fieldText(tester),
        _activationCode,
        reason: 'the decoded text is placed in the field unchanged',
      );
      expect(
        tester
            .widget<SelectableText>(
              find.byKey(const Key('license-activation-import-code')),
            )
            .data,
        _activationCode,
      );
      expect(
        find.text(AppStrings.t('license_activation_qr_import_ready', 'en')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('license-activation-qr-preview')),
        findsOneWidget,
      );
      verifyNever(() => dio.post(_activatePath, data: any(named: 'data')));

      await tester.tap(find.byKey(const Key('license-activation-submit')));
      await tester.pumpAndSettle();

      expect(
        capturedActivationBody(tester),
        <String, dynamic>{'activation_code': _activationCode},
        reason: 'the exact decoded text must reach the existing endpoint',
      );
      expect(
        find.byKey(const Key('license-activation-success')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('lifetime-card')), findsOneWidget);

      await unmount(tester);
    });

    testWidgets('typing over an imported code drops the imported badge', (
      tester,
    ) async {
      await pumpScreen(tester, license: _trialInfo(expired: false));
      await importImage(
        tester,
        name: 'klickpos-activation.png',
        bytes: qrImagePng(_activationCode),
      );
      expect(
        find.byKey(const Key('license-activation-import-code')),
        findsOneWidget,
      );

      await tester.enterText(
        find.byKey(const Key('license-activation-input')),
        'SMP1.TYPED',
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('license-activation-import-code')),
        findsNothing,
      );

      await unmount(tester);
    });

    testWidgets('a cancelled file dialog is neutral', (tester) async {
      await pumpScreen(tester, license: _trialInfo(expired: false));
      picked = null;

      await tester.tap(find.byKey(const Key('license-activation-import-qr')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('license-activation-import-status')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('license-activation-qr-preview')),
        findsNothing,
      );
      expect(fieldText(tester), isEmpty);

      await unmount(tester);
    });
  });

  group('images that cannot provide an activation code', () {
    testWidgets('a QR code that is not an activation code is refused', (
      tester,
    ) async {
      await pumpScreen(tester, license: _trialInfo(expired: false));
      await importImage(
        tester,
        name: 'shop-link.png',
        bytes: qrImagePng('https://example.com/shop'),
      );

      expect(
        find.text(
          AppStrings.t('license_activation_qr_import_not_activation', 'en'),
        ),
        findsOneWidget,
      );
      expect(fieldText(tester), isEmpty);
      expect(
        find.byKey(const Key('license-activation-import-code')),
        findsNothing,
      );
      verifyNever(() => dio.post(_activatePath, data: any(named: 'data')));

      await unmount(tester);
    });

    testWidgets('an image without a QR code is reported', (tester) async {
      await pumpScreen(tester, license: _trialInfo(expired: false));
      await importImage(tester, name: 'photo.png', bytes: blankImagePng());

      expect(
        find.text(AppStrings.t('license_activation_qr_import_no_code', 'en')),
        findsOneWidget,
      );
      expect(fieldText(tester), isEmpty);

      await unmount(tester);
    });

    testWidgets('a file that is not an image is reported as unreadable', (
      tester,
    ) async {
      await pumpScreen(tester, license: _trialInfo(expired: false));
      await importImage(
        tester,
        name: 'notes.png',
        bytes: Uint8List.fromList(utf8.encode('not an image at all')),
      );

      expect(
        find.text(
          AppStrings.t('license_activation_qr_import_unreadable', 'en'),
        ),
        findsOneWidget,
      );
      expect(fieldText(tester), isEmpty);

      await unmount(tester);
    });

    testWidgets('an unsupported extension is refused before decoding', (
      tester,
    ) async {
      await pumpScreen(tester, license: _trialInfo(expired: false));
      await importImage(
        tester,
        name: 'activation.gif',
        bytes: qrImagePng(_activationCode),
      );

      expect(
        find.text(
          AppStrings.t('license_activation_qr_import_unsupported', 'en'),
        ),
        findsOneWidget,
      );
      expect(fieldText(tester), isEmpty);
      expect(
        find.byKey(const Key('license-activation-import-code')),
        findsNothing,
      );

      await unmount(tester);
    });
  });

  group('several QR codes in one image', () {
    testWidgets('asks which activation code to use and never auto-activates', (
      tester,
    ) async {
      when(
        () => dio.post(_activatePath, data: any(named: 'data')),
      ).thenAnswer((_) async => _resp(_activatePath, _lifetimeStatusPayload()));

      await pumpScreen(tester, license: _trialInfo(expired: false));
      await importImage(
        tester,
        name: 'sheet.png',
        bytes: qrSheetPng(<String>['https://example.com', _activationCode]),
      );

      expect(
        find.byKey(const Key('license-activation-qr-choice')),
        findsOneWidget,
      );
      expect(
        fieldText(tester),
        isEmpty,
        reason: 'an ambiguous image never fills the field on its own',
      );
      verifyNever(() => dio.post(_activatePath, data: any(named: 'data')));

      // The activation code is the second symbol of the sheet.
      await tester.tap(
        find.byKey(const Key('license-activation-qr-choice-use-1')),
      );
      await tester.pumpAndSettle();

      expect(fieldText(tester), _activationCode);
      verifyNever(() => dio.post(_activatePath, data: any(named: 'data')));

      await tester.tap(find.byKey(const Key('license-activation-submit')));
      await tester.pumpAndSettle();

      expect(capturedActivationBody(tester), <String, dynamic>{
        'activation_code': _activationCode,
      });

      await unmount(tester);
    });
  });

  group('existing verification still decides', () {
    testWidgets(
      'a code signed for another machine is rejected by the backend',
      (tester) async {
        when(
          () => dio.post(_activatePath, data: any(named: 'data')),
        ).thenThrow(_envelope(403, 'license_bound_elsewhere'));

        await pumpScreen(tester, license: _trialInfo(expired: false));
        await importImage(
          tester,
          name: 'other-machine.png',
          bytes: qrImagePng(_activationCode),
        );
        await tester.tap(find.byKey(const Key('license-activation-submit')));
        await tester.pumpAndSettle();

        expect(
          find.text(AppStrings.t('license_error_bound_elsewhere', 'en')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('lifetime-card')), findsNothing);

        await unmount(tester);
      },
    );

    testWidgets('an invalid signature is rejected by the backend', (
      tester,
    ) async {
      when(
        () => dio.post(_activatePath, data: any(named: 'data')),
      ).thenThrow(_envelope(403, 'license_invalid'));

      await pumpScreen(tester, license: _trialInfo(expired: false));
      await importImage(
        tester,
        name: 'bad-signature.png',
        bytes: qrImagePng(_activationCode),
      );
      await tester.tap(find.byKey(const Key('license-activation-submit')));
      await tester.pumpAndSettle();

      expect(
        find.text(AppStrings.t('license_error_invalid', 'en')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('lifetime-card')), findsNothing);

      await unmount(tester);
    });
  });

  group('manual activation and localization', () {
    testWidgets('typing a code still activates exactly as before', (
      tester,
    ) async {
      when(
        () => dio.post(_activatePath, data: any(named: 'data')),
      ).thenAnswer((_) async => _resp(_activatePath, _lifetimeStatusPayload()));

      await pumpScreen(tester, license: _trialInfo(expired: false));
      expect(
        find.byKey(const Key('license-activation-import-qr')),
        findsOneWidget,
      );

      await tester.enterText(
        find.byKey(const Key('license-activation-input')),
        '  SMP1.TYPED.CODE  ',
      );
      await tester.tap(find.byKey(const Key('license-activation-submit')));
      await tester.pumpAndSettle();

      expect(
        capturedActivationBody(tester),
        <String, dynamic>{'activation_code': 'SMP1.TYPED.CODE'},
        reason: 'the existing trim-then-send contract is unchanged',
      );

      await unmount(tester);
    });

    testWidgets('Arabic renders the import surface RTL', (tester) async {
      await pumpScreen(
        tester,
        license: _trialInfo(expired: false),
        locale: AppLocale.ar,
      );

      expect(
        tester
            .widget<Directionality>(find.byType(Directionality))
            .textDirection,
        TextDirection.rtl,
      );
      expect(
        find.text(AppStrings.t('license_activation_qr_import', 'ar')),
        findsOneWidget,
      );
      expect(
        find.byTooltip(
          AppStrings.t('license_activation_qr_import_intro', 'ar'),
        ),
        findsOneWidget,
      );

      await importImage(
        tester,
        name: 'رابط.png',
        bytes: qrImagePng('https://example.com'),
      );

      expect(
        find.text(
          AppStrings.t('license_activation_qr_import_not_activation', 'ar'),
        ),
        findsOneWidget,
      );

      await unmount(tester);
    });

    testWidgets('French renders translated import labels', (tester) async {
      await pumpScreen(
        tester,
        license: _trialInfo(expired: false),
        locale: AppLocale.fr,
      );

      expect(
        find.text(AppStrings.t('license_activation_qr_import', 'fr')),
        findsOneWidget,
      );
      await importImage(
        tester,
        name: 'notes.png',
        bytes: Uint8List.fromList(utf8.encode('not an image at all')),
      );

      expect(
        find.text(
          AppStrings.t('license_activation_qr_import_unreadable', 'fr'),
        ),
        findsOneWidget,
        reason: 'the unreadable sentence is translated in French',
      );

      await unmount(tester);
    });
  });

  group('localized import outcomes', () {
    testWidgets('French reports a non-activation QR', (tester) async {
      await pumpScreen(
        tester,
        license: _trialInfo(expired: false),
        locale: AppLocale.fr,
      );
      await importImage(
        tester,
        name: 'lien.png',
        bytes: qrImagePng('https://example.com'),
      );

      expect(
        find.text(
          AppStrings.t('license_activation_qr_import_not_activation', 'fr'),
        ),
        findsOneWidget,
      );

      await unmount(tester);
    });
  });
}
