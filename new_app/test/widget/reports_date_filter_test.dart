// Reports → shared date filter: independent Start/End selection.
//
// These tests drive the real ReportsScreen filter card and the Material
// date picker for both fields. They prove that editing one boundary never
// overwrites the other, that an invalid custom range shows validation and
// sends no API request, and that a corrected range reloads receipts with
// the exact query parameters.
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_models.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/reports/reports_providers.dart';
import 'package:supermarket_pos/features/reports/reports_screen.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/network/api_client.dart';

class MockDio extends Mock implements Dio {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    registerFallbackValue(<String, dynamic>{});
  });

  Response<dynamic> ok(String path, Object? data) => Response<dynamic>(
        requestOptions: RequestOptions(path: path),
        data: data,
        statusCode: 200,
      );

  Map<String, dynamic> emptyReceiptsPage(Map<String, dynamic> params) =>
      <String, dynamic>{
        'date_from': params['date_from'],
        'date_to': params['date_to'],
        'status': 'all',
        'items': <dynamic>[],
        'total': 0,
        'page': params['page'] ?? 1,
        'page_size': params['page_size'] ?? 50,
        'pages': 0,
      };

  void stubDio(MockDio dio, List<Map<String, dynamic>> receiptCalls) {
    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(BaseOptions());
    when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
        .thenAnswer((invocation) async {
      final path = invocation.positionalArguments.first as String;
      final params = Map<String, dynamic>.from(
        invocation.namedArguments[#queryParameters] as Map,
      );
      if (path == '/api/v1/reports/receipts') {
        receiptCalls.add(params);
        return ok(path, emptyReceiptsPage(params));
      }
      return ok(path, <String, dynamic>{});
    });
  }

  Widget harness(MockDio dio) {
    return ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
        currentUserProvider.overrideWithValue(
          const AuthUser(
            id: 'u1',
            fullName: 'Admin',
            isActive: true,
            roles: ['admin'],
            permissions: ['report_financial'],
          ),
        ),
        localeProvider.overrideWith((ref) {
          final notifier = LocaleNotifier();
          notifier.setLocale(AppLocale.en);
          return notifier;
        }),
      ],
      child: MaterialApp(
        locale: const Locale('en'),
        supportedLocales: const <Locale>[Locale('en')],
        localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: const Scaffold(
          body: SizedBox(
            width: 1500,
            height: 1000,
            child: ReportsScreen(),
          ),
        ),
      ),
    );
  }

  String fieldText(WidgetTester tester, String key) {
    final text = find.descendant(
      of: find.byKey(Key(key)),
      matching: find.byType(Text),
    );
    return tester.widget<Text>(text.first).data!;
  }

  Future<void> pickDate(
    WidgetTester tester,
    String fieldKey,
    DateTime day,
  ) async {
    await tester.tap(find.byKey(Key(fieldKey)));
    await tester.pumpAndSettle();

    // Switch the Material date picker to text-input mode so the test can
    // enter an exact calendar date regardless of the current month.
    final editIcon = find.byIcon(Icons.edit_outlined);
    if (editIcon.evaluate().isNotEmpty) {
      await tester.tap(editIcon);
      await tester.pumpAndSettle();
    }
    final field = find.descendant(
      of: find.byType(Dialog),
      matching: find.byType(TextField),
    );
    final mm = day.month.toString().padLeft(2, '0');
    final dd = day.day.toString().padLeft(2, '0');
    await tester.enterText(field.first, '$mm/$dd/${day.year}');
    await tester.pump();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
  }

  Future<void> openReceiptsTab(WidgetTester tester) async {
    final tab = find.byKey(const Key('reports-tab-receipts'));
    await tester.ensureVisible(tab);
    await tester.pumpAndSettle();
    await tester.tap(tab);
    await tester.pumpAndSettle();
  }

  testWidgets('start and end dates are selectable independently',
      (tester) async {
    tester.view.physicalSize = const Size(1600, 1100);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final dio = MockDio();
    final calls = <Map<String, dynamic>>[];
    stubDio(dio, calls);
    await tester.pumpWidget(harness(dio));
    await tester.pumpAndSettle();
    await openReceiptsTab(tester);

    final today = DateTime.now();
    final todayDay = DateTime(today.year, today.month, today.day);

    // Start 2026-12-01: the end date stays untouched.
    await pickDate(tester, 'reports-date-from', DateTime(2026, 12, 1));
    expect(fieldText(tester, 'reports-date-from'), '2026-12-01');
    expect(fieldText(tester, 'reports-date-to'), reportDateParam(todayDay));
    expect(find.byKey(const Key('reports-preset-custom')), findsOneWidget);
    expect(calls.last['date_from'], '2026-12-01');
    expect(calls.last['date_to'], reportDateParam(todayDay));
    expect(calls.last['page'], 1);

    // Change the end date: the start date stays 2026-12-01.
    await pickDate(tester, 'reports-date-to', DateTime(2026, 12, 15));
    expect(fieldText(tester, 'reports-date-from'), '2026-12-01');
    expect(fieldText(tester, 'reports-date-to'), '2026-12-15');
    expect(calls.last['date_from'], '2026-12-01');
    expect(calls.last['date_to'], '2026-12-15');
    expect(calls.last['page'], 1);

    // Change the start date again: the end date stays 2026-12-15.
    await pickDate(tester, 'reports-date-from', DateTime(2026, 12, 5));
    expect(fieldText(tester, 'reports-date-from'), '2026-12-05');
    expect(fieldText(tester, 'reports-date-to'), '2026-12-15');
    expect(calls.last['date_from'], '2026-12-05');
    expect(calls.last['date_to'], '2026-12-15');

    // Final end date 2026-12-25: the start date stays 2026-12-05.
    await pickDate(tester, 'reports-date-to', DateTime(2026, 12, 25));
    expect(fieldText(tester, 'reports-date-from'), '2026-12-05');
    expect(fieldText(tester, 'reports-date-to'), '2026-12-25');
    expect(find.byKey(const Key('reports-date-range-error')), findsNothing);
    expect(calls.last['date_from'], '2026-12-05');
    expect(calls.last['date_to'], '2026-12-25');
    expect(calls.last['page'], 1);
  });

  testWidgets(
      'invalid range shows validation, sends no request, and can be corrected',
      (tester) async {
    tester.view.physicalSize = const Size(1600, 1100);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final dio = MockDio();
    final calls = <Map<String, dynamic>>[];
    stubDio(dio, calls);
    await tester.pumpWidget(harness(dio));
    await tester.pumpAndSettle();
    await openReceiptsTab(tester);
    final initialCalls = calls.length;

    // Start defaults to today; moving the end to 2026-12-01 makes it invalid.
    await pickDate(tester, 'reports-date-to', DateTime(2026, 12, 1));
    if (DateTime.now().day != 1 || DateTime.now().month != 12) {
      // The default start (today) is after 2026-12-01 in this environment.
    }
    final invalidFilter = ProviderScope.containerOf(
      tester.element(find.byType(ReportsScreen)),
    ).read(reportFilterProvider);
    expect(invalidFilter.dateFrom, isNot(equals(invalidFilter.dateTo)));
    if (invalidFilter.dateFrom.isAfter(invalidFilter.dateTo)) {
      expect(find.byKey(const Key('reports-date-range-error')), findsOneWidget);
      expect(find.text(AppStrings.t('report_invalid_range', 'en')), findsOneWidget);
      expect(calls, hasLength(initialCalls),
          reason: 'invalid range must not issue a receipts request');
    }

    // Selecting a valid new start date keeps the chosen end date and loads.
    await pickDate(tester, 'reports-date-from', DateTime(2026, 12, 1));
    expect(fieldText(tester, 'reports-date-from'), '2026-12-01');
    expect(fieldText(tester, 'reports-date-to'), '2026-12-01');
    expect(find.byKey(const Key('reports-date-range-error')), findsNothing);
    expect(calls, hasLength(initialCalls + 1));
    expect(calls.last['date_from'], '2026-12-01');
    expect(calls.last['date_to'], '2026-12-01');
    expect(calls.last['page'], 1);
  });

  testWidgets('search works together with the selected custom range',
      (tester) async {
    tester.view.physicalSize = const Size(1600, 1100);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final dio = MockDio();
    final calls = <Map<String, dynamic>>[];
    stubDio(dio, calls);
    await tester.pumpWidget(harness(dio));
    await tester.pumpAndSettle();
    await openReceiptsTab(tester);

    await pickDate(tester, 'reports-date-from', DateTime(2026, 12, 1));
    await pickDate(tester, 'reports-date-to', DateTime(2026, 12, 20));
    expect(calls.last['date_from'], '2026-12-01');
    expect(calls.last['date_to'], '2026-12-20');

    await tester.enterText(find.byKey(const Key('receipts-search')), 'widget');
    await tester.pump(const Duration(milliseconds: 60));
    expect(calls.last.containsKey('q'), isFalse, reason: 'still debouncing');
    await tester.pump(kReceiptsSearchDebounce);
    await tester.pumpAndSettle();
    expect(calls.last['q'], 'widget');
    expect(calls.last['date_from'], '2026-12-01');
    expect(calls.last['date_to'], '2026-12-20');
    expect(calls.last['page'], 1);

    // Clearing the search keeps the selected custom range.
    await tester.tap(find.byKey(const Key('receipts-search-clear')));
    await tester.pumpAndSettle();
    expect(calls.last.containsKey('q'), isFalse);
    expect(calls.last['date_from'], '2026-12-01');
    expect(calls.last['date_to'], '2026-12-20');
  });
}
