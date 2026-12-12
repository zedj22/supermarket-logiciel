class AppConstants {
  /// Product name for surfaces Flutter owns outside `AppStrings` (the
  /// `MaterialApp` title). The localized wordmark is `app_name`.
  static const String appName = 'Klick POS';
  static const String appVersion = '1.0.0';

  static const int minPinLength = 4;
  static const int maxPinLength = 6;
  static const int maxPageItems = 25;
  static const int defaultPageSize = 25;
  static const int moneyDecimalPlaces = 2;

  static const Duration apiTimeout = Duration(seconds: 30);
  static const Duration sessionTimeout = Duration(hours: 8);

  /// Base URL used until the device has been paired with a LAN server
  /// (Phase 16 §8.3): the first-run / single-PC default, and the fallback
  /// the reconnect loop returns to when a remembered server is gone.
  static const String defaultServerBaseUrl = 'http://localhost:8000';

  /// Development-only override: `flutter run --dart-define=SERVER_BASE_URL=...`
  /// lets the dev build talk to a dev backend on another port without
  /// touching the installed service that owns localhost:8000. Empty in
  /// release builds, so packaged behaviour is unchanged.
  static const String serverBaseUrlOverride = String.fromEnvironment(
    'SERVER_BASE_URL',
  );

  /// Phase 16 discovery + heartbeat tuning (§11.1 / §14).
  static const Duration discoveryAttemptTimeout = Duration(milliseconds: 750);
  static const int discoveryAttempts = 3;
  static const Duration heartbeatInterval = Duration(seconds: 10);
  static const int heartbeatFailureThreshold = 2;
  static const Duration backoffCap = Duration(seconds: 30);

  /// Database outage recovery (automatic PostgreSQL supervision).
  ///
  /// The backend watchdog probes every 2 s while unhealthy, so the client
  /// polls on the same cadence to surface the localized indicator within
  /// roughly three seconds of the service stopping. Idle polling is slow
  /// (15 s) and only reads `/health`, which never touches the database
  /// beyond a single `SELECT 1`.
  static const Duration dbDegradedPollInterval = Duration(seconds: 2);
  static const Duration dbHealthyPollInterval = Duration(seconds: 15);
  static const Duration dbProbeTimeout = Duration(seconds: 4);

  /// Bounded retry for SAFE (idempotent) requests only: three attempts,
  /// 300 / 900 / 2700 ms. Mutations are never retried automatically.
  static const List<Duration> safeRetryDelays = <Duration>[
    Duration(milliseconds: 300),
    Duration(milliseconds: 900),
    Duration(milliseconds: 2700),
  ];
}
