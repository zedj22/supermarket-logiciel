import 'package:flutter/foundation.dart';

/// Client models for the complete business backup (.kposbackup) subsystem.
///
/// All parsing is defensive: a malformed or older server answer never
/// crashes the screen; missing fields become safe defaults.

const String businessBackupsPath = '/api/v1/business-backups';
const String backupFileExtension = '.kposbackup';
const int minBackupPasswordLength = 8;

/// A local file selected for verify/restore.
@immutable
class PickedBackupFile {
  const PickedBackupFile({required this.name, this.path, this.bytes});

  final String name;
  final String? path;
  final Uint8List? bytes;

  bool get usable => (bytes != null && bytes!.isNotEmpty) || (path ?? '').isNotEmpty;
}

@immutable
class BusinessBackupSummary {
  const BusinessBackupSummary({
    required this.id,
    required this.filename,
    required this.size,
    required this.createdAt,
    this.kind = 'backup',
    this.description = '',
    this.appVersion,
    this.schemaRevision,
    this.backupFormatVersion = 1,
    this.encrypted = true,
    this.sha256,
    this.assetCount = 0,
    this.businessName = '',
    this.counts = const <String, int?>{},
  });

  final int id;
  final String filename;
  final int size;
  final String createdAt;
  final String kind;
  final String description;
  final String? appVersion;
  final String? schemaRevision;
  final int backupFormatVersion;
  final bool encrypted;
  final String? sha256;
  final int assetCount;
  final String businessName;
  final Map<String, int?> counts;

  factory BusinessBackupSummary.fromJson(Map<String, dynamic> json) {
    return BusinessBackupSummary(
      id: (json['id'] as num?)?.toInt() ?? 0,
      filename: json['filename'] as String? ?? '',
      size: (json['size'] as num?)?.toInt() ?? 0,
      createdAt: json['created_at'] as String? ?? '',
      kind: json['kind'] as String? ?? 'backup',
      description: json['description'] as String? ?? '',
      appVersion: json['app_version'] as String?,
      schemaRevision: json['schema_revision'] as String?,
      backupFormatVersion: (json['backup_format_version'] as num?)?.toInt() ?? 1,
      encrypted: json['encrypted'] as bool? ?? true,
      sha256: json['sha256'] as String?,
      assetCount: (json['asset_count'] as num?)?.toInt() ?? 0,
      businessName: json['business_name'] as String? ?? '',
      counts: _parseCounts(json['counts']),
    );
  }
}

Map<String, int?> _parseCounts(dynamic raw) {
  if (raw is! Map) return const <String, int?>{};
  return raw.map<String, int?>(
    (key, value) => MapEntry(
      key.toString(),
      value is num ? value.toInt() : null,
    ),
  );
}

List<BusinessBackupSummary> parseBusinessBackupList(dynamic data) {
  if (data is! Map<String, dynamic>) return const <BusinessBackupSummary>[];
  final items = data['items'];
  if (items is! List) return const <BusinessBackupSummary>[];
  return items
      .whereType<Map<String, dynamic>>()
      .map(BusinessBackupSummary.fromJson)
      .toList(growable: false);
}

@immutable
class BusinessBackupInspect {
  const BusinessBackupInspect({
    required this.filename,
    required this.size,
    this.passwordRequired = false,
    this.passwordVerified = false,
    this.valid = false,
    this.formatVersion,
    this.appVersion,
    this.schemaRevision,
    this.currentSchemaRevision,
    this.schemaCompatible,
    this.migrationRequired = false,
    this.createdAt,
    this.sourceTimezone,
    this.businessName = '',
    this.description = '',
    this.kind = 'backup',
    this.assetCount = 0,
    this.encrypted = true,
    this.counts = const <String, int?>{},
    this.warnings = const <String>[],
  });

  final String filename;
  final int size;
  final bool passwordRequired;
  final bool passwordVerified;
  final bool valid;
  final int? formatVersion;
  final String? appVersion;
  final String? schemaRevision;
  final String? currentSchemaRevision;
  final bool? schemaCompatible;
  final bool migrationRequired;
  final String? createdAt;
  final String? sourceTimezone;
  final String businessName;
  final String description;
  final String kind;
  final int assetCount;
  final bool encrypted;
  final Map<String, int?> counts;
  final List<String> warnings;

  bool get canRestore =>
      valid && passwordVerified && schemaCompatible == true;

  factory BusinessBackupInspect.fromJson(Map<String, dynamic> json) {
    return BusinessBackupInspect(
      filename: json['filename'] as String? ?? '',
      size: (json['size'] as num?)?.toInt() ?? 0,
      passwordRequired: json['password_required'] as bool? ?? false,
      passwordVerified: json['password_verified'] as bool? ?? false,
      valid: json['valid'] as bool? ?? false,
      formatVersion: (json['format_version'] as num?)?.toInt(),
      appVersion: json['app_version'] as String?,
      schemaRevision: json['schema_revision'] as String?,
      currentSchemaRevision: json['current_schema_revision'] as String?,
      schemaCompatible: json['schema_compatible'] as bool?,
      migrationRequired: json['migration_required'] as bool? ?? false,
      createdAt: json['created_at'] as String?,
      sourceTimezone: json['source_timezone'] as String?,
      businessName: json['business_name'] as String? ?? '',
      description: json['description'] as String? ?? '',
      kind: json['kind'] as String? ?? 'backup',
      assetCount: (json['asset_count'] as num?)?.toInt() ?? 0,
      encrypted: json['encrypted'] as bool? ?? true,
      counts: _parseCounts(json['counts']),
      warnings: ((json['warnings'] as List?) ?? const [])
          .whereType<String>()
          .toList(growable: false),
    );
  }
}

@immutable
class BusinessBackupRestoreResult {
  const BusinessBackupRestoreResult({
    required this.restored,
    required this.backupFilename,
    this.schemaRevision,
    this.migrationApplied = false,
    this.safetyBackupId = 0,
    this.safetyBackupFilename = '',
    this.previousDatabase = '',
    this.previousAssetsDirectory,
    this.assetsRestored = 0,
    this.counts = const <String, int?>{},
    this.verification = const <String, int>{},
  });

  final bool restored;
  final String backupFilename;
  final String? schemaRevision;
  final bool migrationApplied;
  final int safetyBackupId;
  final String safetyBackupFilename;
  final String previousDatabase;
  final String? previousAssetsDirectory;
  final int assetsRestored;
  final Map<String, int?> counts;
  final Map<String, int> verification;

  factory BusinessBackupRestoreResult.fromJson(Map<String, dynamic> json) {
    final verification = <String, int>{};
    final rawVerification = json['verification'];
    if (rawVerification is Map) {
      rawVerification.forEach((key, value) {
        if (value is num) verification[key.toString()] = value.toInt();
      });
    }
    return BusinessBackupRestoreResult(
      restored: json['restored'] as bool? ?? false,
      backupFilename: json['backup_filename'] as String? ?? '',
      schemaRevision: json['schema_revision'] as String?,
      migrationApplied: json['migration_applied'] as bool? ?? false,
      safetyBackupId: (json['safety_backup_id'] as num?)?.toInt() ?? 0,
      safetyBackupFilename: json['safety_backup_filename'] as String? ?? '',
      previousDatabase: json['previous_database'] as String? ?? '',
      previousAssetsDirectory: json['previous_assets_directory'] as String?,
      assetsRestored: (json['assets_restored'] as num?)?.toInt() ?? 0,
      counts: _parseCounts(json['counts']),
      verification: verification,
    );
  }
}

/// A created backup downloaded from the server, ready to save locally.
@immutable
class CreatedBusinessBackup {
  const CreatedBusinessBackup({
    required this.summary,
    required this.bytes,
    required this.filename,
  });

  final BusinessBackupSummary summary;
  final Uint8List bytes;
  final String filename;
}

String formatBackupCount(int? value) => value == null ? '—' : '$value';

String formatBackupTimestamp(String? iso) {
  if (iso == null || iso.isEmpty) return '—';
  final parsed = DateTime.tryParse(iso);
  if (parsed == null) return iso;
  final local = parsed.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}
