import 'dart:async';
import 'dart:collection';
import 'dart:math';

import 'package:dio/dio.dart';
import '../core/constants.dart';

typedef OnUnauthorized = void Function();

/// Reports a device-guard rejection (`device_required`,
/// `device_not_paired`, `device_revoked`) to the connection layer.
/// The JWT is deliberately left untouched — the two identities are
/// independent layers (§9.3).
typedef OnDeviceError = void Function(String code);

/// Delivers the decoded body of every `GET /system/info` response to the
/// licensing layer (Phase L1-C). Fired from the shared Dio interceptor so
/// the heartbeat identity check, the About page and reconnect verification
/// all feed one state without an extra request.
typedef OnSystemInfo = void Function(Map<String, dynamic> data);

/// Fires the moment a response says "PostgreSQL is not available".  The
/// recovery layer reacts immediately instead of waiting for the next poll,
/// which is what keeps detection close to the 3 s target.
typedef OnDatabaseUnavailable = void Function();

/// Public authentication endpoints that never require a JWT.
///
/// A 401 on any of these paths is an ordinary API error (e.g. bad PIN) and
/// must NEVER trigger "session expired" handling.
const Set<String> publicAuthPaths = <String>{
  '/api/v1/auth/setup/check',
  '/api/v1/auth/setup',
  '/api/v1/auth/login',
  '/api/v1/auth/login-users',
  '/api/v1/auth/verify-token',
  '/api/v1/auth/logout',
  '/api/v1/auth/logout-token',
};

/// The Phase 16 machine-identity headers (§12.5).
///
/// Both are attached globally once the device has been paired; the server's
/// router-level guard reads them before the JWT is even considered.
const String deviceIdHeader = 'X-Device-ID';
const String deviceTokenHeader = 'X-Device-Token';

/// Codes the server's device guard raises when the machine identity is
/// missing (`device_required`, HTTP **401**), unknown / not approved /
/// bad credential (`device_not_paired`, HTTP **403**) or revoked
/// (`device_revoked`, HTTP **403**).
///
/// A guard rejection is NOT a session expiry — at any status: the user
/// session is perfectly valid, the *device link* is broken and must be
/// surfaced by the connection UI (`device_revoked` / `device_not_paired`
/// branch, §23.2).
const Set<String> deviceGuardErrorCodes = <String>{
  'device_required',
  'device_not_paired',
  'device_revoked',
};

/// True for [code] when it is one of the device-guard codes.
bool isDeviceGuardErrorCode(String? code) =>
    code != null && deviceGuardErrorCodes.contains(code);

/// Backend licensing codes (Phase L1 guard / future License Manager) mapped
/// to their user-facing localization keys.
///
/// A licensing rejection is NOT a connection failure and NOT a permission
/// problem: the HTTP response arrived (so `isConnectionError` is false) and
/// the operator must see a licensing message rather than `permission_denied`
/// or a raw backend sentence. The keys live in `core/strings.dart` and are
/// translated in every locale.
const Map<String, String> licenseErrorLocalizationKeys =
    <String, String>{
  'license_required': 'license_error_required',
  'trial_expired': 'license_error_expired',
  'trial_upload_forbidden': 'license_error_upload_forbidden',
  'trial_restore_forbidden': 'license_error_restore_forbidden',
  'license_invalid': 'license_error_invalid',
  'license_invalid_key': 'license_error_invalid_key',
  'license_bound_elsewhere': 'license_error_bound_elsewhere',
  'license_status_unavailable': 'license_error_status_unavailable',
};

/// True for [code] when it is one of the licensing codes.
bool isLicenseErrorCode(String? code) =>
    code != null && licenseErrorLocalizationKeys.containsKey(code);

/// Localization key for a licensing [code], or null when it is not one.
String? licenseErrorKey(String? code) => licenseErrorLocalizationKeys[code];

/// Localization key carried by [e]'s error envelope, or null when the
/// failure is not a licensing error.
String? licenseErrorKeyFrom(DioException e) =>
    licenseErrorKey(backendErrorCode(e));

/// Decides whether a 401 should be treated as session expiry.
///
/// Returns true only when ALL of these hold:
/// - the response status is 401
/// - the error is not a device-guard error (device link ≠ user session)
/// - the client currently holds a token (app is authenticated)
/// - the failing request is NOT a public authentication endpoint
///
/// This prevents session-expiry redirects on the login/setup flow, where
/// no token exists yet and public endpoints are still loading, and on the
/// LAN pairing/revocation flow, where logging the user out would hide the
/// real problem behind a login screen.
bool shouldHandleSessionExpiry(
  DioException err, {
  required bool hasToken,
}) {
  if (err.response?.statusCode != 401) return false;
  if (isDeviceGuardErrorCode(backendErrorCode(err))) return false;
  if (!hasToken) return false;
  if (publicAuthPaths.contains(err.requestOptions.path)) return false;
  return true;
}

/// True when the exception represents a connection failure (no HTTP response
/// received) rather than an HTTP error response from the server.
bool isConnectionError(DioException e) => e.response == null;

/// True when the server answered but its DATABASE is unavailable.
///
/// This is deliberately distinct from [isConnectionError]: the API process
/// is healthy and the network is fine — PostgreSQL is stopped or still
/// starting.  The backend reports it as **503** with `SERVICE_UNAVAILABLE`
/// (never the generic 500 "unexpected error"), so the UI can show a
/// transient, localized recovery strip and let the backend watchdog start
/// the service instead of painting a fatal error.
bool isDatabaseUnavailable(DioException e) {
  if (e.response == null) return false;
  final code = backendErrorCode(e);
  // A licensing 503 (`license_status_unavailable`) is not an outage: it has
  // its own message and must not be retried or shown as "recovering".
  if (isLicenseErrorCode(code)) return false;
  if (e.response?.statusCode == 503) return true;
  return code == 'SERVICE_UNAVAILABLE' || code == 'DATABASE_ERROR';
}

/// Bounded retry policy for SAFE requests only.
///
/// Only `GET`/`HEAD` are ever retried automatically.  A sale, payment,
/// purchase, return, debt command or expense is a mutation: re-issuing it
/// behind the operator's back risks a duplicate transaction, so those are
/// never retried here — not even with an idempotency key, because the
/// client cannot prove the server did not already commit it.
abstract final class ApiRetryPolicy {
  /// Hard ceiling for automatic retries of one safe request.
  static const int maxRetryAttempts = 3;

  static const Set<String> retryableMethods = <String>{'GET', 'HEAD'};

  /// Business documents that must never be replayed automatically, even if
  /// a future refactor turns one into a GET.
  static const List<String> protectedPaths = <String>[
    '/api/v1/sales',
    '/api/v1/pos',
    '/api/v1/purchases',
    '/api/v1/returns',
    '/api/v1/debts',
    '/api/v1/expenses',
    '/api/v1/payments',
  ];

  static bool isProtectedPath(String path) {
    for (final prefix in protectedPaths) {
      if (path == prefix || path.startsWith('$prefix/')) return true;
    }
    return false;
  }

  /// [attempt] is the number of retries already performed (0 on the first
  /// failure).  [maxAttempts] is the number of retries, not total requests.
  static bool shouldRetry({
    required String method,
    required String path,
    required DioException error,
    int attempt = 0,
    int maxAttempts = maxRetryAttempts,
  }) {
    if (attempt >= maxAttempts) return false;
    if (!retryableMethods.contains(method.toUpperCase())) return false;
    if (isProtectedPath(path)) return false;
    if (error.requestOptions.extra['no_retry'] == true) return false;
    if (isConnectionError(error)) return true;
    return isDatabaseUnavailable(error);
  }

  /// Exponential backoff with a fixed schedule (jitter is applied by the
  /// caller's connection layer, not here, so tests are deterministic).
  static Duration delayFor(int attempt) {
    final index = (attempt - 1).clamp(0, AppConstants.safeRetryDelays.length - 1);
    return AppConstants.safeRetryDelays[index];
  }
}

/// Extracts the backend-provided message from an error response body.
///
/// Supports:
/// - Standard envelope: `{"error": {"message": "..."}}`
/// - Top-level `message`
/// - String `detail` (legacy)
/// - FastAPI default `detail: [{loc, msg, type}, ...]` list (Pydantic 422)
///
/// Returns null when there is no response or no usable message field.
String? backendErrorMessage(DioException e) {
  if (e.response == null) return null;
  final data = e.response?.data;
  if (data is Map) {
    final error = data['error'];
    if (error is Map) {
      final msg = error['message'];
      if (msg is String && msg.isNotEmpty) return msg;
    }
    final msg = data['message'];
    if (msg is String && msg.isNotEmpty) return msg;
    final detail = data['detail'];
    if (detail is String && detail.isNotEmpty) return detail;
    if (detail is List && detail.isNotEmpty) {
      final parts = <String>[];
      for (final item in detail) {
        if (item is Map) {
          final m = item['msg'];
          if (m is String && m.isNotEmpty) {
            final loc = item['loc'];
            if (loc is List && loc.length > 1) {
              final field = loc.skip(1).join('.');
              parts.add(field.isNotEmpty ? '$field: $m' : m);
            } else {
              parts.add(m);
            }
          }
        } else if (item is String && item.isNotEmpty) {
          parts.add(item);
        }
      }
      if (parts.isNotEmpty) return parts.join('; ');
    }
  }
  return null;
}

/// Extracts the structured envelope `error.code` from an error response.
///
/// Supports the standard envelope `{"error": {"code": "..."}}`. The code
/// is mapped FIRST (before the HTTP status) so business rules keep their
/// identity across the UI — e.g. `DEBT_CEILING_EXCEEDED` (422) must not
/// collapse into the generic `validation_error` headline.
///
/// Returns null when there is no response or no usable code field.
String? backendErrorCode(DioException e) {
  final data = e.response?.data;
  if (data is Map) {
    final error = data['error'];
    if (error is Map) {
      final code = error['code'];
      if (code is String && code.isNotEmpty) return code;
    }
  }
  return null;
}

class ApiClient {
  late final Dio _dio;
  OnUnauthorized? _onUnauthorized;
  OnDeviceError? _onDeviceError;
  OnSystemInfo? _onSystemInfo;
  OnDatabaseUnavailable? _onDatabaseUnavailable;

  /// Shared by every request from this client (one per application).
  final RetryScheduler retryScheduler = RetryScheduler();

  ApiClient({String? baseUrl, Dio? dio}) {
    _dio = dio ??
        Dio(
          BaseOptions(
            baseUrl: baseUrl ?? AppConstants.defaultServerBaseUrl,
            connectTimeout: AppConstants.apiTimeout,
            receiveTimeout: AppConstants.apiTimeout,
            headers: {
              'Content-Type': 'application/json',
              'Accept': 'application/json',
            },
          ),
        );

    // Order matters: the availability probe must see the FIRST failure
    // (before the retry delays) so the recovery strip appears promptly.
    _dio.interceptors.add(_DatabaseAvailabilityInterceptor(this));
    _dio.interceptors.add(_RetryInterceptor(_dio, retryScheduler));
    _dio.interceptors.add(_AuthInterceptor(this));
    _dio.interceptors.add(LogInterceptor(
      requestBody: true,
      responseBody: true,
      error: true,
      logPrint: (obj) {},
    ));
  }

  Dio get dio => _dio;

  /// The server this client currently talks to.
  String get baseUrl => _dio.options.baseUrl;

  /// Point the client at a different server (post-pair switch, or a
  /// reconnect that found the store's LAN address has changed).
  ///
  /// Blank/whitespace input is ignored so a failed lookup can never wipe a
  /// working URL.
  void setBaseUrl(String url) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return;
    _dio.options.baseUrl = trimmed;
  }

  /// Attach or detach the Phase 16 machine-identity headers (§12.5).
  ///
  /// Both headers must be present together — passing a null/empty value
  /// removes that header. The token itself is never logged or persisted in
  /// plain SharedPreferences; it lives in `flutter_secure_storage`.
  void setDeviceIdentity({
    required String? deviceId,
    required String? deviceToken,
  }) {
    _setHeader(deviceIdHeader, deviceId);
    _setHeader(deviceTokenHeader, deviceToken);
  }

  /// True when both device-guard headers are currently attached.
  bool get hasDeviceIdentity =>
      _dio.options.headers.containsKey(deviceIdHeader) &&
      _dio.options.headers.containsKey(deviceTokenHeader);

  /// True when an `Authorization` Bearer token is currently attached.
  bool get hasToken => _dio.options.headers.containsKey('Authorization');

  void setToken(String token) {
    _dio.options.headers['Authorization'] = 'Bearer $token';
  }

  void clearToken() {
    _dio.options.headers.remove('Authorization');
  }

  void setOnUnauthorized(OnUnauthorized callback) {
    _onUnauthorized = callback;
  }

  /// Registers the device-link failure callback (device ≠ session).
  void setOnDeviceError(OnDeviceError callback) {
    _onDeviceError = callback;
  }

  /// Registers (or, with null, clears) the system-info ingestion callback
  /// used by the licensing layer (Phase L1-C).
  void setOnSystemInfo(OnSystemInfo? callback) {
    _onSystemInfo = callback;
  }

  /// Registers (or, with null, clears) the database-outage callback used by
  /// the recovery indicator.
  void setOnDatabaseUnavailable(OnDatabaseUnavailable? callback) {
    _onDatabaseUnavailable = callback;
  }

  void _setHeader(String name, String? value) {
    if (value == null || value.isEmpty) {
      _dio.options.headers.remove(name);
    } else {
      _dio.options.headers[name] = value;
    }
  }

  void _handleUnauthorized() {
    clearToken();
    _onUnauthorized?.call();
  }

  void _handleDeviceError(String code) {
    _onDeviceError?.call(code);
  }

  void _handleSystemInfo(Map<String, dynamic> data) {
    _onSystemInfo?.call(data);
  }

  void _handleDatabaseUnavailable() {
    _onDatabaseUnavailable?.call();
  }
}

/// Notifies the recovery layer as soon as a response proves the database is
/// down.  It never changes the error: the caller still receives the 503.
class _DatabaseAvailabilityInterceptor extends Interceptor {
  final ApiClient _client;

  _DatabaseAvailabilityInterceptor(this._client);

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    if (isDatabaseUnavailable(err)) _client._handleDatabaseUnavailable();
    handler.next(err);
  }
}

/// ONE bounded queue shared by every safe request.
///
/// In an outage, dozens of page providers fail at once.  Retrying each one
/// in its own timer created a storm; this scheduler caps how many retries are
/// in flight, applies a jittered backoff and a hard attempt cap.  Mutations
/// are never scheduled here (`ApiRetryPolicy` decides).
class RetryScheduler {
  RetryScheduler({
    this.maxConcurrent = 2,
    Future<void> Function(Duration)? sleep,
    double Function()? jitter,
  })  : _sleep = sleep ?? Future<void>.delayed,
        _jitter = jitter ?? _defaultJitter;

  /// Retries allowed to run at the same time (hard ceiling, never 0).
  final int maxConcurrent;
  final Future<void> Function(Duration) _sleep;
  final double Function() _jitter;
  final Queue<Future<void> Function()> _pending =
      Queue<Future<void> Function()>();

  int _active = 0;
  int _peak = 0;
  int _completed = 0;

  int get active => _active;
  int get queued => _pending.length;
  int get peakActive => _peak;
  int get completed => _completed;

  /// Runs [job] when a slot is free.  Completes when [job] finishes.
  Future<void> schedule(Future<void> Function() job) {
    final done = Completer<void>();
    _pending.add(() async {
      _active++;
      if (_active > _peak) _peak = _active;
      try {
        await job();
        if (!done.isCompleted) done.complete();
      } catch (error, stack) {
        if (!done.isCompleted) done.completeError(error, stack);
      } finally {
        _active--;
        _completed++;
        _pump();
      }
    });
    _pump();
    return done.future;
  }

  void _pump() {
    while (_active < maxConcurrent && _pending.isNotEmpty) {
      unawaited(_pending.removeFirst()());
    }
  }

  /// Jittered exponential backoff in `[0.75x, 1.25x]` of the base schedule.
  Duration backoffFor(int attempt) {
    final base = ApiRetryPolicy.delayFor(attempt).inMilliseconds;
    final factor = 0.75 + _jitter().clamp(0.0, 1.0) * 0.5;
    final ms = (base * factor).round().clamp(100, 8000);
    return Duration(milliseconds: ms);
  }

  Future<void> sleepFor(Duration duration) => _sleep(duration);

  static double _defaultJitter() => Random().nextDouble();
}

/// Retries SAFE requests only ([ApiRetryPolicy]) through one shared queue.
class _RetryInterceptor extends Interceptor {
  _RetryInterceptor(this._dio, this._scheduler);

  final Dio _dio;
  final RetryScheduler _scheduler;
  final int maxAttempts = ApiRetryPolicy.maxRetryAttempts;

  @override
  Future<void> onError(
    DioException err,
    ErrorInterceptorHandler handler,
  ) async {
    final attempt = (err.requestOptions.extra['retry_attempt'] as int?) ?? 0;
    if (!ApiRetryPolicy.shouldRetry(
      method: err.requestOptions.method,
      path: err.requestOptions.path,
      error: err,
      attempt: attempt,
      maxAttempts: maxAttempts,
    )) {
      handler.next(err);
      return;
    }

    // A single job owns the whole retry loop for this request, so a failed
    // retry cannot schedule another one behind our back.
    unawaited(_scheduler.schedule(() async {
      var current = err;
      var next = attempt;
      try {
        while (next < maxAttempts) {
        next += 1;
        await _scheduler.sleepFor(_scheduler.backoffFor(next));
        final options = err.requestOptions.copyWith(
          extra: <String, dynamic>{
            ...err.requestOptions.extra,
            'retry_attempt': next,
            // The inner fetch must not re-enter this interceptor.
            'no_retry': true,
          },
        );
          try {
            handler.resolve(await _dio.fetch<dynamic>(options));
            return;
          } on DioException catch (e) {
            current = e;
            if (!ApiRetryPolicy.shouldRetry(
              method: options.method,
              path: options.path,
              error: e,
              attempt: next,
              maxAttempts: maxAttempts,
            )) {
              break;
            }
          }
        }
        handler.next(current);
      } catch (_) {
        // An unexpected failure must still answer the request.
        handler.next(current);
      }
    }));
  }
}

class _AuthInterceptor extends Interceptor {
  final ApiClient _client;

  _AuthInterceptor(this._client);

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    // Phase L1-C: every /system/info body is handed to the licensing layer
    // (heartbeat identity check, About page, reconnect verification) so the
    // license state refreshes wherever the endpoint is already fetched.
    if (response.requestOptions.path.endsWith('/system/info')) {
      final data = response.data;
      if (data is Map) {
        _client._handleSystemInfo(Map<String, dynamic>.from(data));
      }
    }
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    final code = backendErrorCode(err);
    if (isDeviceGuardErrorCode(code)) {
      // The device link is broken, not the user session. Keep the JWT, hand
      // the code to the connection layer, and let the caller render the
      // dedicated revoked / not-paired UI.
      _client._handleDeviceError(code!);
      handler.next(err);
      return;
    }
    if (shouldHandleSessionExpiry(err, hasToken: _client.hasToken)) {
      _client._handleUnauthorized();
      handler.reject(DioException(
        requestOptions: err.requestOptions,
        response: err.response,
        type: DioExceptionType.badResponse,
        error: 'Unauthorized',
      ));
      return;
    }
    handler.next(err);
  }
}