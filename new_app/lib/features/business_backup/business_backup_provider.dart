import 'dart:io';

import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/strings.dart';
import '../../l10n/locale_provider.dart';
import '../../network/api_client.dart';
import '../../network/byte_download.dart';
import '../auth/auth_provider.dart';
import 'business_backup_models.dart';

enum BusinessBackupStatus { idle, loading, loaded, error }

@immutable
class BusinessBackupState {
  const BusinessBackupState({
    this.status = BusinessBackupStatus.idle,
    this.items = const <BusinessBackupSummary>[],
    this.errorMessage,
    this.createBusy = false,
    this.inspectBusy = false,
    this.restoreBusy = false,
    this.created,
    this.inspect,
    this.restoreResult,
    this.lastErrorKey,
  });

  final BusinessBackupStatus status;
  final List<BusinessBackupSummary> items;
  final String? errorMessage;
  final bool createBusy;
  final bool inspectBusy;
  final bool restoreBusy;
  final CreatedBusinessBackup? created;
  final BusinessBackupInspect? inspect;
  final BusinessBackupRestoreResult? restoreResult;
  final String? lastErrorKey;

  bool get busy => createBusy || inspectBusy || restoreBusy;
  bool get isLoading => status == BusinessBackupStatus.loading;

  BusinessBackupState copyWith({
    BusinessBackupStatus? status,
    List<BusinessBackupSummary>? items,
    String? errorMessage,
    bool clearError = false,
    bool? createBusy,
    bool? inspectBusy,
    bool? restoreBusy,
    CreatedBusinessBackup? created,
    bool clearCreated = false,
    BusinessBackupInspect? inspect,
    bool clearInspect = false,
    BusinessBackupRestoreResult? restoreResult,
    bool clearRestoreResult = false,
    String? lastErrorKey,
    bool clearErrorKey = false,
  }) {
    return BusinessBackupState(
      status: status ?? this.status,
      items: items ?? this.items,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      createBusy: createBusy ?? this.createBusy,
      inspectBusy: inspectBusy ?? this.inspectBusy,
      restoreBusy: restoreBusy ?? this.restoreBusy,
      created: clearCreated ? null : (created ?? this.created),
      inspect: clearInspect ? null : (inspect ?? this.inspect),
      restoreResult: clearRestoreResult
          ? null
          : (restoreResult ?? this.restoreResult),
      lastErrorKey: clearErrorKey ? null : (lastErrorKey ?? this.lastErrorKey),
    );
  }
}

/// File picker / destination picker / writer seams, injectable in tests.
typedef BackupFilePicker = Future<PickedBackupFile?> Function(String dialogTitle);
typedef BackupDirectoryPicker = Future<String?> Function(String dialogTitle);
typedef BackupFileWriter = Future<String> Function({
  required String directory,
  required String fileName,
  required Uint8List bytes,
});

Future<PickedBackupFile?> defaultPickBackupFile(String dialogTitle) async {
  final result = await FilePicker.platform.pickFiles(
    dialogTitle: dialogTitle,
    type: FileType.custom,
    allowedExtensions: const <String>['kposbackup'],
    withData: false,
  );
  if (result == null || result.files.isEmpty) return null;
  final picked = result.files.first;
  final path = picked.path;
  final bytes = picked.bytes;
  return PickedBackupFile(name: picked.name, path: path, bytes: bytes);
}

Future<String?> defaultPickBackupDirectory(String dialogTitle) {
  return FilePicker.platform.getDirectoryPath(dialogTitle: dialogTitle);
}

Future<String> defaultWriteBackupFile({
  required String directory,
  required String fileName,
  required Uint8List bytes,
}) async {
  final separator = Platform.pathSeparator;
  final trimmed = directory.endsWith(separator) || directory.endsWith('/')
      ? directory.substring(0, directory.length - 1)
      : directory;
  final fullPath = '$trimmed$separator$fileName';
  final file = File(fullPath);
  await file.writeAsBytes(bytes, flush: true);
  return fullPath;
}

final backupFilePickerProvider = Provider<BackupFilePicker>((ref) {
  return defaultPickBackupFile;
});

final backupDirectoryPickerProvider = Provider<BackupDirectoryPicker>((ref) {
  return defaultPickBackupDirectory;
});

final backupFileWriterProvider = Provider<BackupFileWriter>((ref) {
  return defaultWriteBackupFile;
});

class BusinessBackupNotifier extends StateNotifier<BusinessBackupState> {
  BusinessBackupNotifier(this._dio, this._localeCode)
      : super(const BusinessBackupState());

  final Dio _dio;
  final String Function() _localeCode;

  Future<void> load() async {
    if (state.busy || state.status == BusinessBackupStatus.loading) return;
    state = state.copyWith(
      status: BusinessBackupStatus.loading,
      clearError: true,
      clearErrorKey: true,
    );
    try {
      final response = await _dio.get(businessBackupsPath);
      state = state.copyWith(
        status: BusinessBackupStatus.loaded,
        items: parseBusinessBackupList(response.data),
        clearError: true,
      );
    } on DioException catch (e) {
      state = state.copyWith(
        status: BusinessBackupStatus.error,
        errorMessage: _messageOf(e),
      );
    }
  }

  Future<CreatedBusinessBackup?> createBackup({
    required String password,
    String description = '',
  }) async {
    final loc = _localeCode();
    state = state.copyWith(
      createBusy: true,
      clearError: true,
      clearErrorKey: true,
      clearRestoreResult: true,
    );
    try {
      final response = await _dio.post(
        businessBackupsPath,
        data: <String, dynamic>{
          'password': password,
          'description': description,
        },
      );
      final data = response.data;
      if (data is! Map<String, dynamic>) {
        throw StateError('invalid create response');
      }
      final summary = BusinessBackupSummary.fromJson(data);
      final download = await _dio.get(
        '$businessBackupsPath/${summary.id}/download',
        options: Options(responseType: ResponseType.bytes),
      );
      final bytes = bytesOfResponse(download.data);
      final fallback = summary.filename.isEmpty
          ? 'kpos_backup_${summary.id}$backupFileExtension'
          : summary.filename;
      final filename = filenameFromDisposition(
        download.headers.value('content-disposition'),
        fallback,
      );
      final created = CreatedBusinessBackup(
        summary: summary,
        bytes: bytes,
        filename: filename,
      );
      await _refreshQuietly();
      state = state.copyWith(
        createBusy: false,
        created: created,
        clearError: true,
      );
      return created;
    } on DioException catch (e) {
      state = state.copyWith(
        createBusy: false,
        errorMessage: _messageOf(e),
        lastErrorKey: 'business_backup_create_failed',
      );
      return null;
    } on Object {
      state = state.copyWith(
        createBusy: false,
        errorMessage: AppStrings.t('business_backup_create_failed', loc),
        lastErrorKey: 'business_backup_create_failed',
      );
      return null;
    }
  }

  Future<bool> inspectFile({
    required PickedBackupFile file,
    required String password,
  }) async {
    state = state.copyWith(
      inspectBusy: true,
      clearError: true,
      clearErrorKey: true,
      clearInspect: true,
      clearRestoreResult: true,
    );
    try {
      final form = await _buildForm(file: file, password: password);
      final response = await _dio.post(
        '$businessBackupsPath/inspect',
        data: form,
      );
      final data = response.data;
      if (data is! Map<String, dynamic>) {
        throw StateError('invalid inspect response');
      }
      final preview = BusinessBackupInspect.fromJson(data);
      state = state.copyWith(
        inspectBusy: false,
        inspect: preview,
        clearError: true,
      );
      return preview.valid;
    } on DioException catch (e) {
      state = state.copyWith(
        inspectBusy: false,
        clearInspect: true,
        errorMessage: _messageOf(e),
        lastErrorKey: 'business_backup_invalid_file',
      );
      return false;
    } on Object {
      state = state.copyWith(
        inspectBusy: false,
        clearInspect: true,
        errorMessage: AppStrings.t('business_backup_invalid_file', _localeCode()),
        lastErrorKey: 'business_backup_invalid_file',
      );
      return false;
    }
  }

  Future<bool> restoreFile({
    required PickedBackupFile file,
    required String password,
  }) async {
    state = state.copyWith(
      restoreBusy: true,
      clearError: true,
      clearErrorKey: true,
      clearRestoreResult: true,
    );
    try {
      final form = await _buildForm(
        file: file,
        password: password,
        extra: const <String, dynamic>{'confirm': 'true'},
      );
      final response = await _dio.post(
        '$businessBackupsPath/restore',
        data: form,
        options: Options(
          sendTimeout: const Duration(minutes: 30),
          receiveTimeout: const Duration(minutes: 30),
        ),
      );
      final data = response.data;
      if (data is! Map<String, dynamic>) {
        throw StateError('invalid restore response');
      }
      final result = BusinessBackupRestoreResult.fromJson(data);
      if (!result.restored) {
        throw StateError('restore was not confirmed by the server');
      }
      state = state.copyWith(
        restoreBusy: false,
        restoreResult: result,
        clearError: true,
      );
      return true;
    } on DioException catch (e) {
      state = state.copyWith(
        restoreBusy: false,
        errorMessage: _messageOf(e),
        lastErrorKey: 'business_backup_restore_failed',
      );
      return false;
    } on Object {
      state = state.copyWith(
        restoreBusy: false,
        errorMessage: AppStrings.t(
          'business_backup_restore_failed',
          _localeCode(),
        ),
        lastErrorKey: 'business_backup_restore_failed',
      );
      return false;
    }
  }

  Future<FormData> _buildForm({
    required PickedBackupFile file,
    required String password,
    Map<String, dynamic>? extra,
  }) async {
    MultipartFile multipart;
    if (file.bytes != null && file.bytes!.isNotEmpty) {
      multipart = MultipartFile.fromBytes(file.bytes!, filename: file.name);
    } else if ((file.path ?? '').isNotEmpty) {
      multipart = await MultipartFile.fromFile(file.path!, filename: file.name);
    } else {
      throw StateError('no backup file selected');
    }
    final fields = <String, dynamic>{
      'file': multipart,
      'password': password,
      ...?extra,
    };
    return FormData.fromMap(fields);
  }

  /// Clears the previous verify preview/result when a new file is picked.
  void resetPreview() {
    state = state.copyWith(
      clearInspect: true,
      clearRestoreResult: true,
      clearError: true,
      clearErrorKey: true,
    );
  }

  Future<void> _refreshQuietly() async {
    try {
      final response = await _dio.get(businessBackupsPath);
      state = state.copyWith(
        status: BusinessBackupStatus.loaded,
        items: parseBusinessBackupList(response.data),
      );
    } on DioException {
      // A catalogue refresh failure never turns a confirmed backup into
      // a failed one; the operator can refresh manually.
    }
  }

  String _messageOf(DioException e) {
    final loc = _localeCode();
    if (isConnectionError(e)) {
      return AppStrings.t('network_error_retry', loc);
    }
    final licenseKey = licenseErrorKeyFrom(e);
    if (licenseKey != null) return AppStrings.t(licenseKey, loc);
    // Map stable backend error codes to localized strings so an Arabic
    // restore screen never shows an English backend sentence.
    switch (backendErrorCode(e)) {
      case 'BACKUP_PASSWORD_INVALID':
      case 'BACKUP_ARCHIVE_CORRUPT':
      case 'BACKUP_FORMAT_UNSUPPORTED':
      case 'BACKUP_PASSWORD_REQUIRED':
        return AppStrings.t('business_backup_invalid_file', loc);
      case 'BACKUP_SCHEMA_UNSUPPORTED':
        return AppStrings.t('business_backup_incompatible_schema', loc);
      case 'RESTORE_HELPER_UNAVAILABLE':
      case 'RESTORE_PRIVILEGE_REQUIRED':
        return AppStrings.t('business_backup_helper_unavailable', loc);
      case 'RESTORE_ACTIVE_TRANSACTIONS':
      case 'RESTORE_IN_PROGRESS':
        return AppStrings.t('business_backup_create_failed', loc);
      case 'MAINTENANCE_MODE':
      case 'RESTORE_RECOVERY_REQUIRED':
        return AppStrings.t('business_backup_error_generic', loc);
    }
    final backendMessage = backendErrorMessage(e);
    if (backendMessage != null) return backendMessage;
    final statusCode = e.response?.statusCode;
    if (statusCode == 401) return AppStrings.t('authentication_failed', loc);
    if (statusCode == 403) return AppStrings.t('permission_denied', loc);
    if (statusCode == 404) return AppStrings.t('not_found', loc);
    if (statusCode == 422) return AppStrings.t('validation_error', loc);
    return AppStrings.t('business_backup_error_generic', loc);
  }
}

final businessBackupProvider =
    StateNotifierProvider<BusinessBackupNotifier, BusinessBackupState>((ref) {
  final dio = ref.watch(apiClientProvider).dio;
  return BusinessBackupNotifier(
    dio,
    () => ref.read(localeProvider).flutterLocale.languageCode,
  );
});
