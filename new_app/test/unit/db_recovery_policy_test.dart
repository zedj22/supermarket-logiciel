// Automatic database recovery — client policy.
//
// These are the guarantees the outage UX rests on:
//   * a 503/database answer is classified separately from a dead network,
//   * only idempotent requests are ever retried,
//   * sales/payments/purchases are never replayed behind the operator,
//   * the indicator has a real translation in ar / fr / en.
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/network/api_client.dart';

DioException _failure({
  String method = 'GET',
  String path = '/api/v1/products',
  int? status,
  String? code,
  bool connection = false,
  Map<String, dynamic> extra = const <String, dynamic>{},
}) {
  final options = RequestOptions(path: path, method: method, extra: extra);
  return DioException(
    requestOptions: options,
    type: connection
        ? DioExceptionType.connectionError
        : DioExceptionType.badResponse,
    response: status == null
        ? null
        : Response<dynamic>(
            requestOptions: options,
            statusCode: status,
            data: code == null
                ? null
                : <String, dynamic>{
                    'error': <String, dynamic>{'code': code},
                  },
          ),
  );
}

void main() {
  group('database outage classification', () {
    test('503 is a database outage, not a connection failure', () {
      final error = _failure(status: 503, code: 'SERVICE_UNAVAILABLE');
      expect(isConnectionError(error), isFalse);
      expect(isDatabaseUnavailable(error), isTrue);
    });

    test('SERVICE_UNAVAILABLE / DATABASE_ERROR envelopes are recognized', () {
      expect(
        isDatabaseUnavailable(_failure(status: 500, code: 'SERVICE_UNAVAILABLE')),
        isTrue,
      );
      expect(
        isDatabaseUnavailable(_failure(status: 500, code: 'DATABASE_ERROR')),
        isTrue,
      );
    });

    test('a generic 500 is NOT treated as an outage', () {
      expect(
        isDatabaseUnavailable(_failure(status: 500, code: 'INTERNAL_ERROR')),
        isFalse,
      );
      expect(isDatabaseUnavailable(_failure(status: 403)), isFalse);
      expect(isDatabaseUnavailable(_failure(connection: true)), isFalse);
    });
  });

  group('safe request retry policy', () {
    test('GET retries on a connection failure and on a database outage', () {
      expect(
        ApiRetryPolicy.shouldRetry(
          method: 'GET',
          path: '/api/v1/products',
          error: _failure(connection: true),
        ),
        isTrue,
      );
      expect(
        ApiRetryPolicy.shouldRetry(
          method: 'GET',
          path: '/api/v1/health',
          error: _failure(status: 503, code: 'SERVICE_UNAVAILABLE'),
        ),
        isTrue,
      );
    });

    test('mutations are never retried automatically', () {
      for (final method in <String>['POST', 'PUT', 'PATCH', 'DELETE']) {
        expect(
          ApiRetryPolicy.shouldRetry(
            method: method,
            path: '/api/v1/products/123',
            error: _failure(connection: true, method: method),
          ),
          isFalse,
          reason: '$method must never be replayed behind the operator',
        );
      }
    });

    test('sales, payments and purchases are protected even as GET', () {
      for (final path in <String>[
        '/api/v1/sales',
        '/api/v1/sales/42',
        '/api/v1/pos/checkout',
        '/api/v1/purchases',
        '/api/v1/returns',
        '/api/v1/debts',
        '/api/v1/expenses',
        '/api/v1/payments',
      ]) {
        expect(
          ApiRetryPolicy.shouldRetry(
            method: 'GET',
            path: path,
            error: _failure(connection: true, path: path),
          ),
          isFalse,
          reason: '$path must never be retried automatically',
        );
      }
    });

    test('non-transient statuses are not retried', () {
      for (final status in <int>[400, 401, 403, 404, 409, 422, 500]) {
        expect(
          ApiRetryPolicy.shouldRetry(
            method: 'GET',
            path: '/api/v1/products',
            error: _failure(status: status),
          ),
          isFalse,
          reason: 'status $status is not a temporary outage',
        );
      }
    });

    test('retries are bounded and honour an explicit opt-out', () {
      expect(
        ApiRetryPolicy.shouldRetry(
          method: 'GET',
          path: '/api/v1/products',
          error: _failure(connection: true),
          attempt: 3,
        ),
        isFalse,
      );
      expect(
        ApiRetryPolicy.shouldRetry(
          method: 'GET',
          path: '/api/v1/health',
          error: _failure(
            connection: true,
            extra: const <String, dynamic>{'no_retry': true},
          ),
        ),
        isFalse,
      );
    });

    test('backoff grows 300 → 900 → 2700 ms and stays capped', () {
      expect(ApiRetryPolicy.delayFor(1).inMilliseconds, 300);
      expect(ApiRetryPolicy.delayFor(2).inMilliseconds, 900);
      expect(ApiRetryPolicy.delayFor(3).inMilliseconds, 2700);
      expect(ApiRetryPolicy.delayFor(9).inMilliseconds, 2700);
    });
  });

  group('recovery indicator localization', () {
    test('every recovery string exists in ar, fr and en', () {
      const keys = <String>[
        'db_recovery_running',
        'db_recovery_running_hint',
        'db_recovery_recovered',
        'db_recovery_recovered_hint',
        'db_recovery_offline',
        'db_recovery_offline_hint',
        'db_recovery_admin_hint',
      ];
      for (final locale in <String>['ar', 'fr', 'en']) {
        for (final key in keys) {
          final value = AppStrings.t(key, locale);
          expect(
            value,
            isNot(key),
            reason: '$key is missing or unresolved in $locale',
          );
          expect(value.trim(), isNotEmpty);
        }
      }
    });
  });
}
