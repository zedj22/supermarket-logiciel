import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/auth/login_screen.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/network/api_client.dart';

class MockDio extends Mock implements Dio {}

class NoSessionCredentialStorage extends SecureCredentialStorage {
  @override
  Future<bool> hasToken() async => false;

  @override
  Future<String?> readToken() async => null;

  @override
  Future<void> clearAll() async {}
}

/// The exact failure a service that is still starting produces: no HTTP
/// response at all (connection refused on the loopback address).
DioException _connectionRefused() {
  final options = RequestOptions(
    path: '/api/v1/auth/login-users',
    baseUrl: 'http://127.0.0.1:8000',
  );
  return DioException(
    requestOptions: options,
    type: DioExceptionType.connectionError,
    error: 'Connection refused',
  );
}

Response<dynamic> _usersResponse() => Response<dynamic>(
      requestOptions: RequestOptions(path: '/api/v1/auth/login-users'),
      data: {
        'items': [
          {
            'id': 'u1',
            'full_name': 'Admin',
            'is_active': true,
            'roles': [
              {'name': 'admin'},
            ],
          },
        ],
        'total': 1,
      },
      statusCode: 200,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void stubBootRequests(MockDio dio) {
    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(
      BaseOptions(baseUrl: 'http://127.0.0.1:8000'),
    );
    when(() => dio.get('/api/v1/auth/setup/check')).thenAnswer(
      (_) async => Response<dynamic>(
        requestOptions: RequestOptions(path: '/api/v1/auth/setup/check'),
        data: {'setup_needed': false},
        statusCode: 200,
      ),
    );
  }

  Widget buildApp(MockDio dio) {
    return ProviderScope(
      overrides: [
        // Pin English so the assertions below read the shipped copy instead of
        // depending on the device's default locale (Arabic).
        localeProvider.overrideWith((ref) {
          final notifier = LocaleNotifier();
          notifier.setLocale(AppLocale.en);
          return notifier;
        }),
        apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
        credentialStorageProvider
            .overrideWithValue(NoSessionCredentialStorage()),
      ],
      child: const MaterialApp(home: Scaffold(body: LoginScreen())),
    );
  }

  testWidgets(
      'a local backend that starts after the client is retried automatically '
      'every 2 s and the waiting state replaces the connection error',
      (tester) async {
    final dio = MockDio();
    stubBootRequests(dio);
    var calls = 0;
    when(() => dio.get('/api/v1/auth/login-users')).thenAnswer((_) async {
      calls++;
      if (calls < 3) throw _connectionRefused();
      return _usersResponse();
    });

    await tester.pumpWidget(buildApp(dio));
    await tester.pump();

    // First failure: "starting the service", never the error + Retry.
    expect(find.text('Starting Klick POS service, please wait…'), findsOneWidget);
    expect(find.byKey(const Key('login-service-wait-spinner')), findsOneWidget);
    expect(find.byKey(const Key('login-retry-button')), findsNothing);
    expect(find.textContaining('Erreur'), findsNothing);
    expect(calls, 1);

    // 2 s later: second attempt, still waiting.
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(calls, 2);
    expect(find.text('Starting Klick POS service, please wait…'), findsOneWidget);

    // 4 s: the third attempt succeeds — the user list appears on its own.
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(calls, 3);
    expect(find.text('Starting Klick POS service, please wait…'), findsNothing);
    expect(find.text('Admin'), findsOneWidget);

    // No timer is left behind once the service answered.
    await tester.pump(const Duration(seconds: 10));
    expect(calls, 3);
  });

  testWidgets(
      'a local backend that never answers stops after ~180 s with the '
      'existing error and a working Retry button', (tester) async {
    final dio = MockDio();
    stubBootRequests(dio);
    var calls = 0;
    when(() => dio.get('/api/v1/auth/login-users')).thenAnswer((_) async {
      calls++;
      if (calls <= 100) throw _connectionRefused();
      return _usersResponse();
    });

    await tester.pumpWidget(buildApp(dio));
    await tester.pump();
    expect(find.text('Starting Klick POS service, please wait…'), findsOneWidget);

    // Spend the 180 s budget in 2 s steps (90 attempts).
    for (var i = 0; i < 95; i++) {
      await tester.pump(kLocalServiceRetryInterval);
      await tester.pump();
      if (find.byKey(const Key('login-retry-button')).evaluate().isNotEmpty) {
        break;
      }
    }

    expect(find.text('Starting Klick POS service, please wait…'), findsNothing);
    expect(find.byKey(const Key('login-retry-button')), findsOneWidget);
    expect(find.text('Network error, please try again'), findsOneWidget);
    // The window is bounded: no further automatic attempt is made.
    final callsAtGiveUp = calls;
    await tester.pump(const Duration(seconds: 60));
    expect(calls, callsAtGiveUp);

    // Retry is still the operator's escape hatch (its endpoint re-resolution
    // path is unchanged and covered by test/widget/login_button_test.dart; it
    // touches the file system, which a widget test's fake clock cannot drive).
    final retryButton = tester.widget<ElevatedButton>(
      find.byKey(const Key('login-retry-button')),
    );
    expect(retryButton.onPressed, isNotNull);
  });

  testWidgets('a remote LAN backend keeps the immediate error and Retry',
      (tester) async {
    final dio = MockDio();
    stubBootRequests(dio);
    when(() => dio.get('/api/v1/auth/login-users')).thenAnswer(
      (_) async => throw DioException(
        requestOptions: RequestOptions(
          path: '/api/v1/auth/login-users',
          baseUrl: 'http://192.168.1.50:8000',
        ),
        type: DioExceptionType.connectionTimeout,
        error: 'timeout',
      ),
    );

    await tester.pumpWidget(buildApp(dio));
    await tester.pumpAndSettle();

    // No three-minute silence on a shop LAN: the operator sees the problem now.
    expect(find.text('Starting Klick POS service, please wait…'), findsNothing);
    expect(find.byKey(const Key('login-retry-button')), findsOneWidget);
  });
}
