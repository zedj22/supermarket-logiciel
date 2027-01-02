import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/features/business_backup/business_backup_models.dart';

void main() {
  group('business backup models', () {
    test('summary parses counts and safe defaults', () {
      final summary = BusinessBackupSummary.fromJson(<String, dynamic>{
        'id': 4,
        'filename': 'a.kposbackup',
        'size': 100,
        'created_at': '2026-12-28T10:00:00+00:00',
        'counts': <String, dynamic>{'products': 5, 'sales': 9, 'missing': null},
        'asset_count': 3,
      });
      expect(summary.id, 4);
      expect(summary.counts['products'], 5);
      expect(summary.counts['sales'], 9);
      expect(summary.counts['missing'], isNull);
      expect(summary.assetCount, 3);
      expect(summary.encrypted, isTrue);
    });

    test('list parsing ignores malformed payloads', () {
      expect(parseBusinessBackupList(null), isEmpty);
      expect(parseBusinessBackupList(<String, dynamic>{'items': 'x'}), isEmpty);
      final list = parseBusinessBackupList(<String, dynamic>{
        'items': <dynamic>[
          <String, dynamic>{'id': 1, 'filename': 'x.kposbackup'},
          'junk',
        ],
      });
      expect(list, hasLength(1));
      expect(list.first.filename, 'x.kposbackup');
    });

    test('inspect canRestore requires valid, verified and compatible', () {
      BusinessBackupInspect build(Map<String, dynamic> overrides) {
        return BusinessBackupInspect.fromJson(<String, dynamic>{
          'valid': true,
          'password_verified': true,
          'schema_compatible': true,
          ...overrides,
        });
      }

      expect(build(const {}).canRestore, isTrue);
      expect(build(const {'valid': false}).canRestore, isFalse);
      expect(build(const {'password_verified': false}).canRestore, isFalse);
      expect(build(const {'schema_compatible': false}).canRestore, isFalse);
      expect(build(const {'schema_compatible': null}).canRestore, isFalse);
    });

    test('restore result parses safety backup and verification', () {
      final result = BusinessBackupRestoreResult.fromJson(<String, dynamic>{
        'restored': true,
        'backup_filename': 'a.kposbackup',
        'safety_backup_id': 2,
        'safety_backup_filename': 's.kposbackup',
        'previous_database': 'kpos_prev_x',
        'assets_restored': 1,
        'verification': <String, dynamic>{'fk': 0, 'tables': 44},
        'counts': <String, dynamic>{'products': 3},
      });
      expect(result.restored, isTrue);
      expect(result.safetyBackupId, 2);
      expect(result.verification['tables'], 44);
      expect(result.counts['products'], 3);
    });

    test('timestamp formatter is safe on invalid input', () {
      expect(formatBackupTimestamp(null), '—');
      expect(formatBackupTimestamp(''), '—');
      expect(formatBackupTimestamp('not-a-date'), 'not-a-date');
      expect(formatBackupTimestamp('2026-12-28T10:00:00Z'), contains('2026-12-28'));
      expect(formatBackupCount(null), '—');
      expect(formatBackupCount(7), '7');
    });
  });
}
