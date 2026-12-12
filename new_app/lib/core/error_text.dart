// Centralized, localized user-facing error text.
//
// One rule for the whole app: the operator reads a sentence in THEIR
// language; the technical detail (backend envelope, exception text) never
// becomes the headline. Detail is either dropped or passed as a secondary
// line only when it is a human sentence — never a raw error code, a stack
// frame or a `DioException(...)` dump.
//
// This module is deliberately feature-agnostic. The POS keeps its own
// `posApiError` (it adds the DEBT_CEILING / PACK_* business mappings); it
// and everything else agree on the same string keys for the shared cases:
// network, session, permission, validation, conflict, database, not-found.
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../network/api_client.dart';
import 'strings.dart';

/// A localized headline plus an optional, already-sanitized detail line.
@immutable
class LocalizedFailure {
  const LocalizedFailure(this.message, [this.detail]);

  /// Always localized for the requested locale — safe to display.
  final String message;

  /// Human-readable secondary line (backend sentence), or null when the
  /// original text was technical and had to be dropped.
  final String? detail;

  @override
  String toString() => detail == null ? message : '$message ($detail)';
}

/// Map any thrown object to a localized [LocalizedFailure].
///
/// [fallbackKey] is the generic localized sentence used for statuses and
/// codes that carry no specific meaning for the operator.
LocalizedFailure localizedFailure(
  Object error,
  String loc, {
  String fallbackKey = 'api_error_retry',
}) {
  final fallback = AppStrings.t(fallbackKey, loc);
  if (error is! DioException) {
    final raw = sanitizeErrorDetail(error.toString());
    logUserFacingError(error);
    return LocalizedFailure(fallback, raw);
  }

  final detail = sanitizeErrorDetail(backendErrorMessage(error));
  logUserFacingError(error);

  if (isConnectionError(error)) {
    return LocalizedFailure(
      AppStrings.t('network_error_retry', loc),
      detail,
    );
  }

  // A stopped PostgreSQL instance is a temporary outage handled by the
  // backend watchdog: the operator sees the localized recovery sentence,
  // never the backend's English "database is temporarily unavailable"
  // detail line.
  if (isDatabaseUnavailable(error)) {
    return LocalizedFailure(AppStrings.t('db_recovery_running', loc));
  }

  // Envelope codes win over the HTTP status: a 403 TRIAL_EXPIRED or a
  // 409 DATABASE_CONSTRAINT is not what its status class suggests.
  final code = backendErrorCode(error);
  if (code == 'DATABASE_CONSTRAINT') {
    return LocalizedFailure(AppStrings.t('database_constraint', loc), detail);
  }
  final coded = localizedErrorCode(code, loc);
  if (coded != null) return LocalizedFailure(coded, detail);

  return LocalizedFailure(localizedStatusMessage(error.response?.statusCode, loc, fallbackKey: fallbackKey), detail);
}

/// Convenience: only the localized headline.
String localizedFailureMessage(
  Object error,
  String loc, {
  String fallbackKey = 'api_error_retry',
}) => localizedFailure(error, loc, fallbackKey: fallbackKey).message;

/// Localized sentence for an HTTP status, or [fallbackKey]'s value.
String localizedStatusMessage(
  int? status,
  String loc, {
  String fallbackKey = 'api_error_retry',
}) {
  switch (status) {
    case 400:
    case 422:
      return AppStrings.t('check_entered_data', loc);
    case 401:
      return AppStrings.t('session_expired_login', loc);
    case 403:
      return AppStrings.t('permission_denied', loc);
    case 404:
      return AppStrings.t('item_not_found', loc);
    case 409:
      return AppStrings.t('stock_conflict', loc);
    case 429:
      return AppStrings.t('api_error_retry', loc);
    default:
      return AppStrings.t(fallbackKey, loc);
  }
}

/// Localized sentence for a backend `error.code`, or null when the code has
/// no operator-facing meaning (the caller then falls back to the status).
String? localizedErrorCode(String? code, String loc) {
  if (code == null || code.isEmpty) return null;
  final upper = code.toUpperCase();

  if (upper.contains('DATABASE') || upper.contains('CONSTRAINT')) {
    return AppStrings.t('database_constraint', loc);
  }
  if (upper.contains('VALIDATION') || upper.contains('INVALID')) {
    return AppStrings.t('check_entered_data', loc);
  }
  if (upper.contains('UNAUTHORIZED') ||
      upper.contains('UNAUTHENTICATED') ||
      upper.contains('TOKEN') ||
      upper.contains('SESSION')) {
    return AppStrings.t('session_expired_login', loc);
  }
  if (upper.contains('FORBIDDEN') || upper.contains('PERMISSION')) {
    return AppStrings.t('permission_denied', loc);
  }
  if (upper.contains('NOT_FOUND') || upper.contains('MISSING')) {
    return AppStrings.t('item_not_found', loc);
  }
  if (upper.contains('EXISTS') ||
      upper.contains('DUPLICATE') ||
      upper.contains('ALREADY')) {
    return AppStrings.t('duplicate_product', loc);
  }
  if (upper.contains('CONFLICT') || upper.contains('STOCK')) {
    return AppStrings.t('stock_conflict', loc);
  }
  return null;
}

/// True when [text] is an error code / exception dump that must never be
/// shown to a cashier.
bool looksTechnical(String text) {
  final value = text.trim();
  if (value.isEmpty) return true;
  // A raw backend code: ALL_CAPS_WITH_UNDERSCORES.
  if (RegExp(r'^[A-Z][A-Z0-9_]{2,}$').hasMatch(value)) return true;
  // Framework / runtime noise.
  const markers = <String>[
    'Exception',
    'Error:',
    'StackTrace',
    '#0 ',
    'package:',
    '.dart:',
    'HandshakeException',
    'SocketException',
    'DioException',
    'Instance of',
    'null check operator',
    'Bad state',
    'StateError',
    'RangeError',
    'ArgumentError',
    'Assertion failed',
    'Unhandled',
    'type \'',
    '{"',
    '<html',
  ];
  for (final marker in markers) {
    if (value.contains(marker)) return true;
  }
  return false;
}

/// Keep a human sentence, drop everything technical.
///
/// Backend sentences ("Supplier name already used") are useful as the
/// secondary toast line; codes, JSON envelopes and exception dumps are not,
/// and become null so the caller shows only the localized headline.
String? sanitizeErrorDetail(String? detail) {
  if (detail == null) return null;
  var value = detail.trim();
  if (value.isEmpty) return null;
  // Strip a language prefix some backends add ("Exception: ...") before
  // deciding whether what is left is a sentence or a dump.
  value = value.replaceFirst(RegExp(r'^(Exception|Error):\s*'), '');
  if (value.isEmpty || looksTechnical(value)) return null;
  if (value.length > 240) value = '${value.substring(0, 237)}…';
  return value;
}

/// Diagnostics only: the full technical text goes to the debug console so a
/// developer can still see what happened, while the operator never does.
void logUserFacingError(Object error, {String scope = 'app'}) {
  if (!kDebugMode) return;
  debugPrint('[app-error:$scope] $error');
}
