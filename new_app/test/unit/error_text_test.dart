// Centralized error text: every failure becomes a localized sentence and no
// raw backend code / exception dump ever reaches the operator.
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/error_text.dart';
import 'package:supermarket_pos/core/strings.dart';

DioException _http(int status, {Object? data}) {
  final options = RequestOptions(path: '/products');
  return DioException(
    requestOptions: options,
    response: Response<Object?>(
      requestOptions: options,
      statusCode: status,
      data: data,
    ),
  );
}

DioException _offline() => DioException(
  requestOptions: RequestOptions(path: '/products'),
  type: DioExceptionType.connectionError,
);

Map<String, Object?> _envelope(String code, {String? message}) {
  final error = <String, Object?>{'code': code};
  if (message != null) error['message'] = message;
  return <String, Object?>{'error': error};
}

void main() {
  group('localizedFailure — status mapping', () {
    test('400 / 422 ask the operator to review the data', () {
      for (final status in [400, 422]) {
        for (final locale in ['ar', 'fr', 'en']) {
          expect(
            localizedFailure(_http(status), locale).message,
            AppStrings.t('check_entered_data', locale),
          );
        }
      }
    });

    test('401 asks to sign in again', () {
      expect(
        localizedFailure(_http(401), 'en').message,
        AppStrings.t('session_expired_login', 'en'),
      );
    });

    test('403 is a permission denial', () {
      expect(
        localizedFailure(_http(403), 'fr').message,
        AppStrings.t('permission_denied', 'fr'),
      );
    });

    test('404 is a localized "not found"', () {
      expect(
        localizedFailure(_http(404), 'ar').message,
        AppStrings.t('item_not_found', 'ar'),
      );
    });

    test('409 keeps its stock-conflict identity', () {
      expect(
        localizedFailure(_http(409), 'en').message,
        AppStrings.t('stock_conflict', 'en'),
      );
    });

    test('a connection failure never blames the server', () {
      expect(
        localizedFailure(_offline(), 'en').message,
        AppStrings.t('network_error_retry', 'en'),
      );
    });

    test('unmapped status uses the caller fallback key', () {
      expect(
        localizedFailure(_http(500), 'en').message,
        AppStrings.t('api_error_retry', 'en'),
      );
      expect(
        localizedFailure(_http(500), 'en', fallbackKey: 'save_failed').message,
        AppStrings.t('save_failed', 'en'),
      );
    });
  });

  group('localizedFailure — backend envelope codes', () {
    test('DATABASE_CONSTRAINT is decided before the HTTP status', () {
      final failure = localizedFailure(
        _http(409, data: _envelope('DATABASE_CONSTRAINT')),
        'en',
      );
      expect(failure.message, AppStrings.t('database_constraint', 'en'));
    });

    test('VALIDATION_ERROR asks to review the data', () {
      expect(
        localizedFailure(
          _http(422, data: _envelope('VALIDATION_ERROR')),
          'en',
        ).message,
        AppStrings.t('check_entered_data', 'en'),
      );
    });

    test('UNAUTHORIZED / TOKEN_EXPIRED mean re-login', () {
      for (final code in ['UNAUTHORIZED', 'TOKEN_EXPIRED', 'SESSION_EXPIRED']) {
        expect(
          localizedFailure(_http(400, data: _envelope(code)), 'en').message,
          AppStrings.t('session_expired_login', 'en'),
        );
      }
    });

    test('*_EXISTS means a duplicate', () {
      expect(
        localizedFailure(
          _http(409, data: _envelope('PRODUCT_ALREADY_EXISTS')),
          'en',
        ).message,
        AppStrings.t('duplicate_product', 'en'),
      );
    });

    test('an unknown code falls back to the localized generic', () {
      expect(
        localizedFailure(_http(418, data: _envelope('WEIRD_LEGACY_CODE')), 'en')
            .message,
        AppStrings.t('api_error_retry', 'en'),
      );
    });
  });

  group('technical text never reaches the user', () {
    test('codes, exceptions and payloads are rejected', () {
      expect(looksTechnical('DATABASE_CONSTRAINT'), isTrue);
      expect(looksTechnical('DioException [bad response]'), isTrue);
      expect(looksTechnical('Exception: boom'), isTrue);
      expect(looksTechnical('#0 main (package:app/main.dart:1:1)'), isTrue);
      expect(looksTechnical('{"error":{"code":"X"}}'), isTrue);
      expect(looksTechnical('Instance of PosApiError'), isTrue);
      expect(looksTechnical('   '), isTrue);
    });

    test('a human backend sentence is kept', () {
      expect(looksTechnical('Supplier name already used'), isFalse);
      expect(sanitizeErrorDetail('Supplier name already used'), isNotNull);
    });

    test('sanitize drops the technical detail and keeps the sentence', () {
      expect(sanitizeErrorDetail(null), isNull);
      expect(sanitizeErrorDetail('PRODUCT_NOT_FOUND'), isNull);
      expect(
        sanitizeErrorDetail('Exception: capacity exceeded for this pack'),
        'capacity exceeded for this pack',
      );
    });

    test('a raw exception object never becomes the headline', () {
      final failure = localizedFailure(
        StateError('_dependents.isEmpty'),
        'en',
        fallbackKey: 'unexpected_error',
      );
      expect(failure.message, AppStrings.t('unexpected_error', 'en'));
      // `StateError` text is not a user sentence → no detail line either.
      expect(failure.detail, isNull);
    });
  });
}
