// Automatic database recovery — client side.
//
// The backend owns the actual recovery (it starts the KPOS-managed
// PostgreSQL service and only reports ready after a real `SELECT 1`).  This
// layer exists to make that invisible to the operator:
//
//   * it watches `GET /api/v1/health` (2 s while degraded, 15 s when fine),
//   * it flips to "recovering" the instant any API response says the
//     database is unavailable — no waiting for the next poll,
//   * it publishes a recovery epoch so the current page can reload itself
//     without a restart and without the operator pressing Retry.
//
// It never starts a service, never asks for privilege and never retries a
// mutation: sales/purchases stay exactly as the cashier left them.
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants.dart';
import '../../network/api_client.dart';
import '../auth/auth_provider.dart';

/// Reasons that require an administrator instead of waiting for the
/// watchdog.  `unmanaged` is one of them: this installation does not own a
/// PostgreSQL service (a reused/shared server, or a development run), so no
/// automatic recovery is happening and the UI must not claim otherwise.
const Set<String> dbAdminReasons = <String>{
  'disabled',
  'failed',
  'unmanaged',
  'service_disabled',
  'service_not_found',
  'access_denied',
};

/// True when [reason] needs an administrator rather than a short wait.
bool dbNeedsAdministrator(String? reason) =>
    reason != null && dbAdminReasons.contains(reason);

/// Pure mapping of a `/health` answer to the indicator state.
DbAvailability dbAvailabilityFor({
  required String? database,
  required String? recoveryState,
}) {
  if (database == 'connected') return DbAvailability.online;
  if (dbNeedsAdministrator(recoveryState)) return DbAvailability.offline;
  return DbAvailability.recovering;
}

enum DbAvailability {
  /// No probe has completed yet.
  unknown,

  /// `/health` says `database: connected`.
  online,

  /// The outage was detected and the backend is expected to be recovering.
  recovering,

  /// The backend reports a failure that needs an administrator (service
  /// disabled, access denied, or the recovery budget is exhausted).
  offline,
}

@immutable
class DbStatusState {
  const DbStatusState({
    this.status = DbAvailability.unknown,
    this.attempts = 0,
    this.failure,
    this.recoveryEpoch = 0,
    this.showRecovered = false,
  });

  final DbAvailability status;

  /// Attempts recorded by the backend watchdog (`/health` → recovery.attempts).
  final int attempts;

  /// Typed backend reason (`service_disabled`, `access_denied`,
  /// `recovery_limit`, `not_ready`…), or null.
  final String? failure;

  /// Incremented once per completed recovery.  The shell listens to it to
  /// re-run the current page's safe refresh.
  final int recoveryEpoch;

  /// True for three seconds after a recovery, so the strip can confirm it.
  final bool showRecovered;

  DbStatusState copyWith({
    DbAvailability? status,
    int? attempts,
    String? failure,
    bool clearFailure = false,
    int? recoveryEpoch,
    bool? showRecovered,
  }) {
    return DbStatusState(
      status: status ?? this.status,
      attempts: attempts ?? this.attempts,
      failure: clearFailure ? null : (failure ?? this.failure),
      recoveryEpoch: recoveryEpoch ?? this.recoveryEpoch,
      showRecovered: showRecovered ?? this.showRecovered,
    );
  }
}

class DbStatusNotifier extends StateNotifier<DbStatusState> {
  DbStatusNotifier(this._api, {this.degradedInterval = AppConstants.dbDegradedPollInterval})
      : super(const DbStatusState()) {
    _api.setOnDatabaseUnavailable(noteUnavailable);
    // A short delay (not an immediate call) keeps construction side-effect
    // free for widget tests while still discovering a service that was
    // already stopped when the application started (decision D3).
    _schedule(const Duration(milliseconds: 400));
  }

  final ApiClient _api;

  /// Overridable for tests.
  final Duration degradedInterval;

  Timer? _timer;
  Timer? _recoveredTimer;
  bool _probing = false;
  bool _disposed = false;

  /// Called by the API client the moment a 503/database failure is seen.
  void noteUnavailable() {
    if (_disposed) return;
    if (state.status == DbAvailability.online ||
        state.status == DbAvailability.unknown) {
      state = state.copyWith(
        status: DbAvailability.recovering,
        clearFailure: true,
      );
      _schedule(degradedInterval);
    }
  }

  /// One `/health` probe. Never throws.
  Future<void> probe() async {
    if (_disposed || _probing) return;
    _probing = true;
    try {
      final response = await _api.dio.get<dynamic>(
        '/api/v1/health',
        options: Options(
          receiveTimeout: AppConstants.dbProbeTimeout,
          extra: const <String, dynamic>{'no_retry': true},
        ),
      );
      final data = response.data is Map
          ? Map<String, dynamic>.from(response.data as Map)
          : <String, dynamic>{};
      final database = data['database'];
      final recovery = data['recovery'];
      final attempts = recovery is Map && recovery['attempts'] is int
          ? recovery['attempts'] as int
          : 0;
      final recoveryState = recovery is Map && recovery['state'] is String
          ? recovery['state'] as String
          : null;
      final lastError = recovery is Map ? recovery['last_error'] : null;

      if (database == 'connected') {
        _markOnline();
        _schedule(AppConstants.dbHealthyPollInterval);
        return;
      }

      final needsAdmin = dbNeedsAdministrator(recoveryState);
      state = state.copyWith(
        status: dbAvailabilityFor(
          database: database is String ? database : null,
          recoveryState: recoveryState,
        ),
        attempts: attempts,
        // Keep a reason for the banner even when the backend only reports
        // the state (`unmanaged` carries no last_error): the strip must say
        // "needs an administrator", never "recovering automatically".
        failure: lastError is String
            ? lastError
            : (needsAdmin ? recoveryState : null),
        clearFailure: lastError == null && !needsAdmin,
        showRecovered: false,
      );
      _schedule(degradedInterval);
    } catch (_) {
      // A transport failure is the connection layer's concern; keep the
      // current status and try again shortly.
      _schedule(degradedInterval);
    } finally {
      _probing = false;
    }
  }

  void _markOnline() {
    final previous = state.status;
    final recovered = previous == DbAvailability.recovering ||
        previous == DbAvailability.offline;
    state = state.copyWith(
      status: DbAvailability.online,
      attempts: 0,
      clearFailure: true,
      recoveryEpoch: recovered ? state.recoveryEpoch + 1 : state.recoveryEpoch,
      showRecovered: recovered,
    );
    if (recovered) {
      _recoveredTimer?.cancel();
      _recoveredTimer = Timer(const Duration(seconds: 3), () {
        if (!_disposed) state = state.copyWith(showRecovered: false);
      });
    }
  }

  void _schedule(Duration delay) {
    if (_disposed) return;
    _timer?.cancel();
    _timer = Timer(delay, () {
      unawaited(probe());
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _recoveredTimer?.cancel();
    _api.setOnDatabaseUnavailable(null);
    super.dispose();
  }
}

final dbStatusProvider =
    StateNotifierProvider<DbStatusNotifier, DbStatusState>((ref) {
  final api = ref.watch(apiClientProvider);
  return DbStatusNotifier(api);
});
