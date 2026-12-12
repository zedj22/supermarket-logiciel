// One shared, bounded retry queue during a database outage: no retry storm,
// jittered backoff, hard attempt cap, and never a mutation.
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/network/api_client.dart';

DioException _error(String method, String path) => DioException(
      requestOptions: RequestOptions(path: path, method: method),
      type: DioExceptionType.connectionError,
    );

void main() {
  group('RetryScheduler', () {
    test('never runs more than maxConcurrent jobs at once', () async {
      final scheduler = RetryScheduler(
        maxConcurrent: 2,
        sleep: (_) async {},
        jitter: () => 0.5,
      );
      final gates = List<Completer<void>>.generate(10, (_) => Completer<void>());
      final futures = <Future<void>>[
        for (var i = 0; i < gates.length; i++) scheduler.schedule(() => gates[i].future),
      ];

      await Future<void>.delayed(Duration.zero);
      expect(scheduler.active, 2, reason: 'only two retries in flight');
      expect(scheduler.queued, 8);

      for (final gate in gates) {
        gate.complete();
        await Future<void>.delayed(Duration.zero);
      }
      await Future.wait(futures);

      expect(scheduler.peakActive, 2);
      expect(scheduler.completed, 10);
      expect(scheduler.active, 0);
      expect(scheduler.queued, 0);
    });

    test('a failing job does not leak a slot', () async {
      final scheduler = RetryScheduler(maxConcurrent: 1, sleep: (_) async {});
      await expectLater(
        scheduler.schedule(() async => throw StateError('boom')),
        throwsStateError,
      );
      expect(scheduler.active, 0);
      var ran = false;
      await scheduler.schedule(() async => ran = true);
      expect(ran, isTrue);
    });

    test('backoff is jittered but stays inside ±25 % of the schedule', () {
      final low = RetryScheduler(maxConcurrent: 1, jitter: () => 0);
      final high = RetryScheduler(maxConcurrent: 1, jitter: () => 1);
      for (var attempt = 1; attempt <= 3; attempt++) {
        final base = ApiRetryPolicy.delayFor(attempt).inMilliseconds;
        expect(low.backoffFor(attempt).inMilliseconds,
            closeTo(base * 0.75, 2));
        expect(high.backoffFor(attempt).inMilliseconds,
            closeTo(base * 1.25, 2));
      }
    });

    test('backoff is clamped for tiny or huge schedules', () {
      final scheduler = RetryScheduler(maxConcurrent: 1, jitter: () => 0);
      expect(scheduler.backoffFor(1).inMilliseconds, greaterThanOrEqualTo(100));
      expect(scheduler.backoffFor(99).inMilliseconds, lessThanOrEqualTo(8000));
    });
  });

  group('ApiRetryPolicy', () {
    test('GET and HEAD are retried, mutations never are', () {
      for (final method in <String>['POST', 'PUT', 'PATCH', 'DELETE']) {
        expect(
          ApiRetryPolicy.shouldRetry(
            method: method,
            path: '/api/v1/products',
            error: _error(method, '/api/v1/products'),
          ),
          isFalse,
          reason: '$method must never be replayed automatically',
        );
      }
      expect(
        ApiRetryPolicy.shouldRetry(
          method: 'GET',
          path: '/api/v1/products',
          error: _error('GET', '/api/v1/products'),
        ),
        isTrue,
      );
    });

    test('business documents are protected even if fetched with GET', () {
      for (final path in <String>[
        '/api/v1/sales',
        '/api/v1/sales/123',
        '/api/v1/payments',
        '/api/v1/purchases/9',
      ]) {
        expect(
          ApiRetryPolicy.shouldRetry(
            method: 'GET',
            path: path,
            error: _error('GET', path),
          ),
          isFalse,
          reason: path,
        );
      }
    });

    test('the attempt cap is a hard ceiling', () {
      expect(
        ApiRetryPolicy.shouldRetry(
          method: 'GET',
          path: '/api/v1/products',
          error: _error('GET', '/api/v1/products'),
          attempt: 3,
          maxAttempts: 3,
        ),
        isFalse,
      );
    });

    test('a request marked no_retry is never scheduled', () {
      final error = _error('GET', '/api/v1/health');
      error.requestOptions.extra['no_retry'] = true;
      expect(
        ApiRetryPolicy.shouldRetry(
          method: 'GET',
          path: '/api/v1/health',
          error: error,
        ),
        isFalse,
      );
    });
  });
}
