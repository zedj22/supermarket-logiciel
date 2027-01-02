// Complete business backup (.kposbackup) screen tests.
//
// The screen under test talks only to `/api/v1/business-backups`.  Pickers
// and the local file writer are injected so no real file system or native
// dialog is touched.
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_models.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/business_backup/business_backup_models.dart';
import 'package:supermarket_pos/features/business_backup/business_backup_provider.dart';
import 'package:supermarket_pos/features/business_backup/business_backup_screen.dart';
import 'package:supermarket_pos/features/settings/backup_provider.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/network/api_client.dart';

import '../helpers/settings_fake_adapter.dart';

const _admin = AuthUser(
  id: 'u-1',
  fullName: 'Admin',
  isActive: true,
  roles: ['admin'],
  permissions: [backupRestoreScope],
);

const _cashier = AuthUser(
  id: 'u-2',
  fullName: 'Cashier',
  isActive: true,
  roles: ['cashier'],
  permissions: <String>[],
);

const Map<String, Object?> _summaryJson = <String, Object?>{
  'id': 7,
  'filename': 'kpos_backup_20261228_120000.kposbackup',
  'size': 2048,
  'created_at': '2026-12-28T12:00:00+00:00',
  'kind': 'backup',
  'description': 'Weekly',
  'app_version': '1.0.6',
  'schema_revision': 'head',
  'backup_format_version': 1,
  'encrypted': true,
  'asset_count': 2,
  'business_name': 'Supermarket Pro',
  'counts': <String, Object?>{
    'products': 12,
    'sales': 300,
    'purchases': 40,
    'customers': 25,
    'suppliers': 8,
  },
};

const Map<String, Object?> _inspectJson = <String, Object?>{
  'filename': 'kpos_backup_20261228_120000.kposbackup',
  'size': 2048,
  'password_required': true,
  'password_verified': true,
  'valid': true,
  'format_version': 1,
  'app_version': '1.0.6',
  'schema_revision': 'head',
  'current_schema_revision': 'head',
  'schema_compatible': true,
  'migration_required': false,
  'created_at': '2026-12-28T12:00:00+00:00',
  'business_name': 'Supermarket Pro',
  'asset_count': 2,
  'encrypted': true,
  'counts': <String, Object?>{
    'products': 12,
    'sales': 300,
    'purchases': 40,
    'customers': 25,
    'suppliers': 8,
  },
};

const Map<String, Object?> _restoreJson = <String, Object?>{
  'restored': true,
  'backup_filename': 'kpos_backup_20261228_120000.kposbackup',
  'schema_revision': 'head',
  'migration_applied': false,
  'safety_backup_id': 3,
  'safety_backup_filename': 'kpos_safety_20261228_120500_3.kposbackup',
  'previous_database': 'kpos_prev_abc123',
  'assets_restored': 2,
  'verification': <String, Object?>{'tables_checked': 44, 'foreign_key_violations': 0},
};

FakeJsonAdapter _adapter({
  bool failCreate = false,
  bool failInspect = false,
  bool failRestore = false,
  bool incompatible = false,
  List<Map<String, Object?>> items = const <Map<String, Object?>>[],
}) {
  return FakeJsonAdapter((options) async {
    final path = options.path;
    final method = options.method;
    if (method == 'GET' && path == '/api/v1/business-backups') {
      return (
        statusCode: 200,
        body: <String, Object?>{'items': items, 'count': items.length},
      );
    }
    if (method == 'POST' && path == '/api/v1/business-backups') {
      if (failCreate) {
        return (
          statusCode: 500,
          body: <String, Object?>{
            'error': <String, Object?>{
              'code': 'BACKUP_FAILED',
              'message': 'disk full',
            },
          },
        );
      }
      return (statusCode: 201, body: _summaryJson);
    }
    if (method == 'GET' && path.endsWith('/download')) {
      return (
        statusCode: 200,
        body: <int>[75, 80, 79, 83, 1, 2, 3, 4],
      );
    }
    if (method == 'POST' && path == '/api/v1/business-backups/inspect') {
      if (failInspect) {
        return (
          statusCode: 422,
          body: <String, Object?>{
            'error': <String, Object?>{
              'code': 'BACKUP_PASSWORD_INVALID',
              'message': 'Invalid backup password.',
            },
          },
        );
      }
      final body = Map<String, Object?>.from(_inspectJson);
      if (incompatible) {
        body['schema_compatible'] = false;
        body['valid'] = true;
      }
      return (statusCode: 200, body: body);
    }
    if (method == 'POST' && path == '/api/v1/business-backups/restore') {
      if (failRestore) {
        return (
          statusCode: 422,
          body: <String, Object?>{
            'error': <String, Object?>{
              'code': 'RESTORE_PRIVILEGE_REQUIRED',
              'message': 'Restore requires an administrator database role.',
            },
          },
        );
      }
      return (statusCode: 200, body: _restoreJson);
    }
    return (statusCode: 404, body: <String, Object?>{'error': 'not found'});
  });
}

String? _formField(RequestOptions options, String name) {
  final data = options.data;
  if (data is! FormData) return null;
  for (final entry in data.fields) {
    if (entry.key == name) return entry.value;
  }
  return null;
}

class _Harness {
  _Harness(this.adapter, {this.picked, this.folder = r'C:\KposBackups'});

  final FakeJsonAdapter adapter;
  final PickedBackupFile? picked;
  final String? folder;
  final List<String> writtenPaths = <String>[];
  Uint8List? writtenBytes;
  String? writtenFileName;

  Future<void> pump(
    WidgetTester tester, {
    AuthUser user = _admin,
    AppLocale locale = AppLocale.en,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          localeProvider.overrideWith(
            (ref) => LocaleNotifier()..setLocale(locale),
          ),
          currentUserProvider.overrideWithValue(user),
          apiClientProvider.overrideWithValue(ApiClient(dio: fakeDio(adapter))),
          backupFilePickerProvider.overrideWithValue((_) async => picked),
          backupDirectoryPickerProvider.overrideWithValue((_) async => folder),
          backupFileWriterProvider.overrideWithValue(({
            required String directory,
            required String fileName,
            required Uint8List bytes,
          }) async {
            writtenBytes = bytes;
            writtenFileName = fileName;
            final path = '$directory\\$fileName';
            writtenPaths.add(path);
            return path;
          }),
        ],
        child: const MaterialApp(
          home: Scaffold(body: BusinessBackupScreen()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _enter(WidgetTester tester, String key, String text) async {
  final finder = find.byKey(Key(key));
  await tester.ensureVisible(finder);
  await tester.enterText(finder, text);
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('permission gate', () {
    testWidgets('a cashier sees denied and makes no backup request',
        (tester) async {
      final adapter = _adapter();
      final harness = _Harness(adapter);
      await harness.pump(tester, user: _cashier);

      expect(find.byKey(const Key('business-backup-denied')), findsOneWidget);
      expect(find.byKey(const Key('business-backup-screen')), findsNothing);
      expect(adapter.requests, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('an admin sees the screen and loads the catalogue',
        (tester) async {
      final adapter = _adapter(items: const [_summaryJson]);
      final harness = _Harness(adapter);
      await harness.pump(tester);

      expect(find.byKey(const Key('business-backup-screen')), findsOneWidget);
      expect(find.byKey(const Key('business-backup-item-7')), findsOneWidget);
      expect(
        adapter.requests.where((r) => r.path == '/api/v1/business-backups'),
        isNotEmpty,
      );
    });
  });

  group('create backup', () {
    testWidgets('rejects short password, mismatch and missing folder locally',
        (tester) async {
      final adapter = _adapter();
      final harness = _Harness(adapter, folder: null);
      await harness.pump(tester);

      await _enter(tester, 'business-backup-password', 'short');
      await _enter(tester, 'business-backup-password-confirm', 'short');
      await _tap(tester, find.byKey(const Key('business-backup-create')));
      expect(
        find.text(AppStrings.t('business_backup_password_too_short', 'en')),
        findsOneWidget,
      );

      await _enter(tester, 'business-backup-password', 'longenough1');
      await _enter(tester, 'business-backup-password-confirm', 'longenough2');
      await _tap(tester, find.byKey(const Key('business-backup-create')));
      expect(
        find.text(AppStrings.t('business_backup_password_mismatch', 'en')),
        findsOneWidget,
      );

      await _enter(tester, 'business-backup-password-confirm', 'longenough1');
      await _tap(tester, find.byKey(const Key('business-backup-create')));
      expect(
        find.text(AppStrings.t('business_backup_folder_required', 'en')),
        findsOneWidget,
      );

      expect(
        adapter.requests.where(
          (r) => r.method == 'POST' && r.path == '/api/v1/business-backups',
        ),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('creates, downloads and saves the file, then shows the result',
        (tester) async {
      final adapter = _adapter();
      final harness = _Harness(adapter);
      await harness.pump(tester);

      await _enter(tester, 'business-backup-description', 'Weekly');
      await _enter(tester, 'business-backup-password', 'longenough1');
      await _enter(tester, 'business-backup-password-confirm', 'longenough1');
      await _tap(tester, find.byKey(const Key('business-backup-choose-folder')));
      expect(
        find.textContaining(r'C:\KposBackups'),
        findsOneWidget,
      );
      await _tap(tester, find.byKey(const Key('business-backup-create')));

      expect(harness.writtenFileName, 'kpos_backup_20261228_120000.kposbackup');
      expect(harness.writtenBytes, isNotNull);
      expect(harness.writtenBytes!.length, 8);
      expect(find.byKey(const Key('business-backup-result')), findsOneWidget);
      expect(find.byKey(const Key('business-backup-integrity')), findsOneWidget);
      expect(
        find.textContaining(r'C:\KposBackups\kpos_backup_20261228_120000.kposbackup'),
        findsOneWidget,
      );
      final createRequest = adapter.requests.firstWhere(
        (r) => r.method == 'POST' && r.path == '/api/v1/business-backups',
      );
      expect(createRequest.data, <String, dynamic>{
        'password': 'longenough1',
        'description': 'Weekly',
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets('a server failure shows an error and no success result',
        (tester) async {
      final adapter = _adapter(failCreate: true);
      final harness = _Harness(adapter);
      await harness.pump(tester);

      await _enter(tester, 'business-backup-password', 'longenough1');
      await _enter(tester, 'business-backup-password-confirm', 'longenough1');
      await _tap(tester, find.byKey(const Key('business-backup-choose-folder')));
      await _tap(tester, find.byKey(const Key('business-backup-create')));

      expect(find.byKey(const Key('business-backup-result')), findsNothing);
      expect(find.byKey(const Key('business-backup-error')), findsOneWidget);
      expect(find.text('disk full'), findsOneWidget);
      expect(harness.writtenBytes, isNull);
      expect(tester.takeException(), isNull);
    });
  });

  group('restore backup', () {
    testWidgets('verify preview shows counts and requires explicit confirm',
        (tester) async {
      final adapter = _adapter();
      final harness = _Harness(
        adapter,
        picked: PickedBackupFile(
          name: 'kpos_backup_20261228_120000.kposbackup',
          bytes: Uint8List.fromList(<int>[1, 2, 3]),
        ),
      );
      await harness.pump(tester);

      await _tap(tester, find.byKey(const Key('business-restore-pick')));
      expect(
        find.text('kpos_backup_20261228_120000.kposbackup'),
        findsOneWidget,
      );
      await _enter(tester, 'business-restore-password', 'longenough1');
      await _tap(tester, find.byKey(const Key('business-restore-verify')));

      expect(find.byKey(const Key('business-restore-preview')), findsOneWidget);
      expect(find.text('1.0.6'), findsOneWidget);
      expect(find.text('Supermarket Pro'), findsOneWidget);
      expect(find.text('300'), findsOneWidget);
      expect(find.byKey(const Key('business-restore-warning')), findsOneWidget);
      expect(find.byKey(const Key('business-restore-impact')), findsOneWidget);

      final inspectRequest = adapter.requests.firstWhere(
        (r) => r.path == '/api/v1/business-backups/inspect',
      );
      expect(_formField(inspectRequest, 'password'), 'longenough1');
      final form = inspectRequest.data as FormData;
      expect(form.files, hasLength(1));
      expect(form.files.first.value.filename,
          'kpos_backup_20261228_120000.kposbackup');

      // Restore button stays disabled until the acknowledgement checkbox
      // is ticked: tapping it before that sends nothing.
      await _tap(tester, find.byKey(const Key('business-restore-confirm')));
      expect(
        adapter.requests.where(
          (r) => r.path == '/api/v1/business-backups/restore',
        ),
        isEmpty,
      );
      expect(find.byKey(const Key('business-restore-dialog')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('wrong password or corrupt file shows an error and no preview',
        (tester) async {
      final adapter = _adapter(failInspect: true);
      final harness = _Harness(
        adapter,
        picked: PickedBackupFile(
          name: 'bad.kposbackup',
          bytes: Uint8List.fromList(<int>[9, 9, 9]),
        ),
      );
      await harness.pump(tester);
      await _tap(tester, find.byKey(const Key('business-restore-pick')));
      await _enter(tester, 'business-restore-password', 'wrongpassword');
      await _tap(tester, find.byKey(const Key('business-restore-verify')));

      expect(find.byKey(const Key('business-restore-preview')), findsNothing);
      expect(find.byKey(const Key('business-restore-error')), findsOneWidget);
      expect(
        find.text(AppStrings.t('business_backup_invalid_file', 'en')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('Arabic UI shows the localized wrong-password message',
        (tester) async {
      final adapter = _adapter(failInspect: true);
      final harness = _Harness(
        adapter,
        picked: PickedBackupFile(
          name: 'backup.kposbackup',
          bytes: Uint8List.fromList(<int>[1, 2, 3]),
        ),
      );
      await harness.pump(tester, locale: AppLocale.ar);
      await _tap(tester, find.byKey(const Key('business-restore-pick')));
      await _enter(tester, 'business-restore-password', 'wrongpassword');
      await _tap(tester, find.byKey(const Key('business-restore-verify')));

      expect(
        find.text(AppStrings.t('business_backup_invalid_file', 'ar')),
        findsOneWidget,
      );
      expect(find.text('Invalid backup password.'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('incompatible schema is reported and blocks restore',
        (tester) async {
      final adapter = _adapter(incompatible: true);
      final harness = _Harness(
        adapter,
        picked: PickedBackupFile(
          name: 'newer.kposbackup',
          bytes: Uint8List.fromList(<int>[1, 2, 3]),
        ),
      );
      await harness.pump(tester);
      await _tap(tester, find.byKey(const Key('business-restore-pick')));
      await _enter(tester, 'business-restore-password', 'longenough1');
      await _tap(tester, find.byKey(const Key('business-restore-verify')));

      expect(
        find.text(AppStrings.t('business_backup_incompatible_schema', 'en')),
        findsOneWidget,
      );
      await _tap(tester, find.byKey(const Key('business-restore-ack')));
      await _tap(tester, find.byKey(const Key('business-restore-confirm')));
      expect(find.byKey(const Key('business-restore-dialog')), findsNothing);
      expect(
        adapter.requests.where(
          (r) => r.path == '/api/v1/business-backups/restore',
        ),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('cancel in the confirmation dialog sends no restore request',
        (tester) async {
      final adapter = _adapter();
      final harness = _Harness(
        adapter,
        picked: PickedBackupFile(
          name: 'backup.kposbackup',
          bytes: Uint8List.fromList(<int>[1, 2, 3]),
        ),
      );
      await harness.pump(tester);
      await _tap(tester, find.byKey(const Key('business-restore-pick')));
      await _enter(tester, 'business-restore-password', 'longenough1');
      await _tap(tester, find.byKey(const Key('business-restore-verify')));
      await _tap(tester, find.byKey(const Key('business-restore-ack')));
      await _tap(tester, find.byKey(const Key('business-restore-confirm')));

      expect(find.byKey(const Key('business-restore-dialog')), findsOneWidget);
      await _tap(tester, find.byKey(const Key('business-restore-dialog-cancel')));
      expect(find.byKey(const Key('business-restore-dialog')), findsNothing);
      expect(
        adapter.requests.where(
          (r) => r.path == '/api/v1/business-backups/restore',
        ),
        isEmpty,
      );
      expect(find.byKey(const Key('business-restore-result')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('confirmed restore sends confirm=true and shows the result',
        (tester) async {
      final adapter = _adapter();
      final harness = _Harness(
        adapter,
        picked: PickedBackupFile(
          name: 'backup.kposbackup',
          bytes: Uint8List.fromList(<int>[1, 2, 3]),
        ),
      );
      await harness.pump(tester);
      await _tap(tester, find.byKey(const Key('business-restore-pick')));
      await _enter(tester, 'business-restore-password', 'longenough1');
      await _tap(tester, find.byKey(const Key('business-restore-verify')));
      await _tap(tester, find.byKey(const Key('business-restore-ack')));
      await _tap(tester, find.byKey(const Key('business-restore-confirm')));
      await _tap(
        tester,
        find.byKey(const Key('business-restore-dialog-confirm')),
      );

      expect(find.byKey(const Key('business-restore-result')), findsOneWidget);
      expect(
        find.textContaining('kpos_safety_20261228_120500_3.kposbackup'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('business-restore-relogin')), findsOneWidget);
      final restoreRequest = adapter.requests.firstWhere(
        (r) => r.path == '/api/v1/business-backups/restore',
      );
      expect(_formField(restoreRequest, 'confirm'), 'true');
      expect(_formField(restoreRequest, 'password'), 'longenough1');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a failed restore shows an error and never a success card',
        (tester) async {
      final adapter = _adapter(failRestore: true);
      final harness = _Harness(
        adapter,
        picked: PickedBackupFile(
          name: 'backup.kposbackup',
          bytes: Uint8List.fromList(<int>[1, 2, 3]),
        ),
      );
      await harness.pump(tester);
      await _tap(tester, find.byKey(const Key('business-restore-pick')));
      await _enter(tester, 'business-restore-password', 'longenough1');
      await _tap(tester, find.byKey(const Key('business-restore-verify')));
      await _tap(tester, find.byKey(const Key('business-restore-ack')));
      await _tap(tester, find.byKey(const Key('business-restore-confirm')));
      await _tap(
        tester,
        find.byKey(const Key('business-restore-dialog-confirm')),
      );

      expect(find.byKey(const Key('business-restore-result')), findsNothing);
      expect(find.byKey(const Key('business-restore-error')), findsOneWidget);
      expect(
        find.text(AppStrings.t('business_backup_helper_unavailable', 'en')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('localization', () {
    testWidgets('Arabic labels render', (tester) async {
      final adapter = _adapter();
      final harness = _Harness(adapter);
      await harness.pump(tester, locale: AppLocale.ar);

      expect(
        find.text(AppStrings.t('business_backup_title', 'ar')),
        findsOneWidget,
      );
      expect(
        find.text(AppStrings.t('business_backup_create_button', 'ar')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('French labels render', (tester) async {
      final adapter = _adapter();
      final harness = _Harness(adapter);
      await harness.pump(tester, locale: AppLocale.fr);

      expect(
        find.text(AppStrings.t('business_backup_title', 'fr')),
        findsOneWidget,
      );
      expect(
        find.text(AppStrings.t('business_backup_verify', 'fr')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });
}
