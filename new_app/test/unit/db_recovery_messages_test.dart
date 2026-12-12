// A PostgreSQL outage must read as a temporary recovery, in the operator's
// language — never as the backend's English detail or a generic failure.
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/error_text.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/pos/pos_error_message.dart';
import 'package:supermarket_pos/network/api_client.dart';

DioException _dbFailure({String? code = 'SERVICE_UNAVAILABLE'}) {
  final options = RequestOptions(path: '/api/v1/products', method: 'GET');
  return DioException(
    requestOptions: options,
    type: DioExceptionType.badResponse,
    response: Response<dynamic>(
      requestOptions: options,
      statusCode: 503,
      data: <String, dynamic>{
        'error': <String, dynamic>{
          'code': code,
          'message': 'The database is temporarily unavailable',
        },
      },
    ),
  );
}

void main() {
  test('shared error text uses the localized recovery sentence', () {
    for (final locale in <String>['ar', 'fr', 'en']) {
      final failure = localizedFailure(_dbFailure(), locale);
      expect(failure.message, AppStrings.t('db_recovery_running', locale));
      // The backend's English detail is never appended.
      expect(failure.detail, isNull);
    }
  });

  test('POS errors never report a database outage as a failed sale', () {
    final error = posApiError(_dbFailure(), 'fr');
    expect(error.message, AppStrings.t('db_recovery_running', 'fr'));
  });

  test('a licensing 503 is not mistaken for a database outage', () {
    final licensing = _dbFailure(code: 'license_status_unavailable');
    expect(isDatabaseUnavailable(licensing), isFalse);
    expect(
      localizedFailure(licensing, 'en').message,
      isNot(AppStrings.t('db_recovery_running', 'en')),
    );
  });
}
