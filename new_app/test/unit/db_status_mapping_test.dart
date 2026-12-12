// Regression (defect B): a backend that reports `unmanaged` owns no
// PostgreSQL service, so nothing is recovering.  The indicator must say so
// and reuse the existing administrator hint — without a new localization
// key or a parity-count change.
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/connectivity/db_status_provider.dart';

void main() {
  group('health → indicator mapping', () {
    test('a connected database is online regardless of the recovery state', () {
      expect(
        dbAvailabilityFor(database: 'connected', recoveryState: 'healthy'),
        DbAvailability.online,
      );
    });

    test('unmanaged is offline, never "recovering"', () {
      expect(
        dbAvailabilityFor(database: 'disconnected', recoveryState: 'unmanaged'),
        DbAvailability.offline,
      );
    });

    test('unmanaged counts as an administrator reason', () {
      expect(dbNeedsAdministrator('unmanaged'), isTrue);
      expect(dbNeedsAdministrator('disabled'), isTrue);
      expect(dbNeedsAdministrator('access_denied'), isTrue);
      expect(dbNeedsAdministrator('recovering'), isFalse);
      expect(dbNeedsAdministrator(null), isFalse);
    });

    test('a genuine recovery still reads as recovering', () {
      for (final state in <String>['degraded', 'recovering', 'unknown']) {
        expect(
          dbAvailabilityFor(database: 'disconnected', recoveryState: state),
          DbAvailability.recovering,
          reason: '$state is a temporary outage the watchdog is handling',
        );
      }
    });

    test('the unmanaged copy is the administrator hint, not the recovery one', () {
      for (final locale in <String>['ar', 'fr', 'en']) {
        final admin = AppStrings.t('db_recovery_admin_hint', locale);
        final running = AppStrings.t('db_recovery_running_hint', locale);
        expect(admin, isNot(running));
        expect(admin.toLowerCase(), isNot(contains('automat')));
      }
    });
  });
}
