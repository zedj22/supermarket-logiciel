// Reports → Sales Receipts providers and models.
//
// Covers: JSON parsing, shared date-range params, debounced search,
// pagination without duplicates, filter reset with stale-response guard,
// sort reset, and localized error mapping.
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/reports/report_models.dart';
import 'package:supermarket_pos/features/reports/reports_providers.dart';
import 'package:supermarket_pos/network/api_client.dart';

class MockDio extends Mock implements Dio {}

Map<String, dynamic> _rowJson(
  String id, {
  String invoice = 'INV-1',
  String? customer = 'Customer',
  String status = 'completed',
  String total = '200.000',
  String? grossProfit = '80.000',
  String? margin = '66.66',
  bool profitAvailable = true,
}) =>
    <String, dynamic>{
      'sale_id': id,
      'invoice_number': invoice,
      'sale_date': '2026-12-19T10:15:00Z',
      'status': status,
      'customer_id': null,
      'customer_name': customer,
      'customer_phone': '0555000111',
      'user_name': 'Admin',
      'payment_method': 'cash',
      'payment_status': 'paid',
      'device_id': 'POS-1',
      'product_count': 2,
      'total_quantity': '3.000',
      'subtotal': '200.000',
      'discounts': '0.000',
      'total': total,
      'paid': total,
      'change': '0.000',
      'debt': '0.000',
      'has_returns': false,
      'returns_count': 0,
      'returns_total': '0.000',
      'cogs': '120.000',
      'returns_cost': '0.000',
      'net_revenue': total,
      'gross_profit': profitAvailable ? grossProfit : null,
      'margin_pct': profitAvailable ? margin : null,
      'profit_available': profitAvailable,
      'profit_partial': false,
    };

Map<String, dynamic> _pageJson(
  List<Map<String, dynamic>> items, {
  int total = 0,
  int page = 1,
  int pages = 1,
  int pageSize = 50,
}) =>
    <String, dynamic>{
      'date_from': '2026-12-19',
      'date_to': '2026-12-19',
      'status': 'all',
      'items': items,
      'total': total == 0 ? items.length : total,
      'page': page,
      'page_size': pageSize,
      'pages': pages,
    };

Map<String, dynamic> _detailJson() => <String, dynamic>{
      'sale_id': 'sale-1',
      'invoice_number': 'INV-1',
      'sale_date': '2026-12-19T10:15:00Z',
      'status': 'completed',
      'payment_method': 'cash',
      'payment_status': 'paid',
      'note': 'note',
      'customer_id': 'c-1',
      'customer_name': 'Customer',
      'customer_phone': '0555000111',
      'cashier_name': 'Admin',
      'device_id': 'POS-1',
      'lines': <Map<String, dynamic>>[
        {
          'id': 'line-1',
          'product_id': 'p-1',
          'pack_id': null,
          'variant_id': null,
          'kind': 'product',
          'product_name': 'Widget',
          'product_sku': 'SKU-1',
          'product_barcode': 'BAR-1',
          'product_unit': 'piece',
          'quantity': '2.000',
          'base_quantity': '2.000',
          'unit_price': '100.000',
          'unit_cost': '60.000',
          'line_discount': '0.000',
          'line_total': '200.000',
          'invoice_discount_share': '0.000',
          'returned_quantity': '0.000',
          'returned_amount': '0.000',
          'returned_cost': '0.000',
          'net_line_total': '200.000',
          'line_cost': '120.000',
          'line_gross_profit': '80.000',
          'line_margin_pct': '66.66',
        },
      ],
      'payments': <Map<String, dynamic>>[
        {'id': 'pay-1', 'method': 'cash', 'amount': '200.000'},
      ],
      'returns': <Map<String, dynamic>>[],
      'totals': <String, dynamic>{
        'subtotal': '200.000',
        'discount': '0.000',
        'discounts_total': '0.000',
        'total': '200.000',
        'paid': '200.000',
        'change': '0.000',
        'debt': '0.000',
        'payment_status': 'paid',
        'returns_count': 0,
        'returns_total': '0.000',
        'returns_cost': '0.000',
        'cogs': '120.000',
        'cogs_net': '120.000',
        'net_revenue': '200.000',
        'gross_profit': '80.000',
        'margin_pct': '66.66',
        'profit_available': true,
        'profit_partial': false,
      },
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    registerFallbackValue(<String, dynamic>{});
  });

  Response<dynamic> okResponse(String path, Object? data) =>
      Response<dynamic>(
        requestOptions: RequestOptions(path: path),
        data: data,
        statusCode: 200,
      );

  ProviderContainer makeContainer(MockDio dio, {List overrideExtra = const []}) {
    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(BaseOptions());
    return ProviderContainer(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
        ...overrideExtra.cast(),
      ],
    );
  }

  group('receipt models', () {
    test('parses list page and row profit fields', () {
      final page = ReceiptListPage.fromJson({
        'date_from': '2026-12-01',
        'date_to': '2026-12-31',
        'query': 'widget',
        'status': 'all',
        'items': [_rowJson('s1', grossProfit: '-5.000', margin: '-4.00')],
        'total': 7,
        'page': 2,
        'page_size': 5,
        'pages': 2,
      });
      expect(page.total, 7);
      expect(page.page, 2);
      expect(page.pages, 2);
      expect(page.items.single.saleId, 's1');
      expect(page.items.single.grossProfit, '-5.000');
      expect(page.items.single.marginPct, '-4.00');
      expect(page.items.single.profitAvailable, isTrue);
    });

    test('void row has unavailable profit', () {
      final row = ReceiptRow.fromJson(
        _rowJson('s2', status: 'void', profitAvailable: false),
      );
      expect(row.status, 'void');
      expect(row.profitAvailable, isFalse);
      expect(row.grossProfit, isNull);
      expect(row.marginPct, isNull);
    });

    test('parses receipt detail lines, returns and totals', () {
      final detail = ReceiptDetail.fromJson(_detailJson());
      expect(detail.invoiceNumber, 'INV-1');
      expect(detail.customerPhone, '0555000111');
      expect(detail.lines.single.productName, 'Widget');
      expect(detail.lines.single.lineGrossProfit, '80.000');
      expect(detail.payments.single.amount, '200.000');
      expect(detail.totals.grossProfit, '80.000');
      expect(detail.totals.marginPct, '66.66');
    });
  });

  group('receipts controller', () {
    test('load sends range + pagination and parses the page', () async {
      final dio = MockDio();
      Map<String, dynamic>? seen;
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        seen = Map<String, dynamic>.from(
          invocation.namedArguments[#queryParameters] as Map,
        );
        return okResponse(
          '/api/v1/reports/receipts',
          _pageJson([_rowJson('s1')], total: 1),
        );
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);

      await container.read(receiptsProvider.notifier).load();
      final state = container.read(receiptsProvider);
      expect(seen!['date_from'], reportDateParam(DateTime.now()));
      expect(seen!['date_to'], reportDateParam(DateTime.now()));
      expect(seen!['page'], 1);
      expect(seen!['page_size'], kReceiptsPageSize);
      expect(seen!.containsKey('q'), isFalse);
      expect(state.items.single.invoiceNumber, 'INV-1');
      expect(state.total, 1);
      expect(state.loading, isFalse);
      expect(state.error, isNull);
    });

    test('search is debounced and keeps the date range', () async {
      final dio = MockDio();
      final calls = <Map<String, dynamic>>[];
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        calls.add(Map<String, dynamic>.from(
          invocation.namedArguments[#queryParameters] as Map,
        ));
        return okResponse('/api/v1/reports/receipts', _pageJson([]));
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);
      await controller.load();
      expect(calls, hasLength(1));

      controller.setQuery('widget');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(calls, hasLength(1), reason: 'no request on every keystroke');

      await Future<void>.delayed(kReceiptsSearchDebounce);
      expect(calls, hasLength(2));
      expect(calls.last['q'], 'widget');
      expect(calls.last['date_from'], reportDateParam(DateTime.now()));
      expect(calls.last['page'], 1);
    });

    test('loadMore appends next page without duplicates', () async {
      final dio = MockDio();
      final pages = <int>[];
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        final params = invocation.namedArguments[#queryParameters] as Map;
        final page = params['page'] as int;
        pages.add(page);
        if (page == 1) {
          return okResponse(
            '/api/v1/reports/receipts',
            _pageJson(
              [_rowJson('s1'), _rowJson('s2')],
              total: 3,
              page: 1,
              pages: 2,
            ),
          );
        }
        return okResponse(
          '/api/v1/reports/receipts',
          _pageJson(
            [_rowJson('s2'), _rowJson('s3')],
            total: 3,
            page: 2,
            pages: 2,
          ),
        );
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);
      await controller.load();
      expect(container.read(receiptsProvider).hasMore, isTrue);

      await controller.loadMore();
      final state = container.read(receiptsProvider);
      expect(pages, [1, 2]);
      expect(state.items.map((r) => r.saleId).toList(), ['s1', 's2', 's3']);
      expect(state.hasMore, isFalse);
    });

    test('filter change resets the list and applies a pending query', () async {
      final dio = MockDio();
      final calls = <Map<String, dynamic>>[];
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        final params = Map<String, dynamic>.from(
          invocation.namedArguments[#queryParameters] as Map,
        );
        calls.add(params);
        if (params['date_from'] == reportDateParam(DateTime.now())) {
          return okResponse(
            '/api/v1/reports/receipts',
            _pageJson([_rowJson('old')], total: 1),
          );
        }
        return okResponse(
          '/api/v1/reports/receipts',
          _pageJson([_rowJson('new')], total: 1),
        );
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);
      await controller.load();
      expect(container.read(receiptsProvider).items.single.saleId, 'old');

      // Type a query (still debouncing), then change the date preset.
      controller.setQuery('abc');
      container.read(reportFilterProvider.notifier).setPreset('yesterday');
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final state = container.read(receiptsProvider);
      expect(calls.last['q'], 'abc');
      expect(calls.last['page'], 1);
      expect(calls.last['date_from'],
          reportDateParam(DateTime.now().subtract(const Duration(days: 1))));
      expect(state.items.single.saleId, 'new');
    });

    test('late response from an older filter state is dropped', () async {
      final dio = MockDio();
      final completers = <Completer<Response<dynamic>>>[];
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) {
        final completer = Completer<Response<dynamic>>();
        completers.add(completer);
        return completer.future;
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);

      final first = controller.load();
      final second = controller.load();
      expect(completers, hasLength(2));

      completers[1].complete(okResponse(
        '/api/v1/reports/receipts',
        _pageJson([_rowJson('NEW')]),
      ));
      await second;
      expect(container.read(receiptsProvider).items.single.saleId, 'NEW');

      completers[0].complete(okResponse(
        '/api/v1/reports/receipts',
        _pageJson([_rowJson('STALE')]),
      ));
      await first;
      expect(container.read(receiptsProvider).items.single.saleId, 'NEW');
    });

    test('sort change resets to page 1 with the chosen sort', () async {
      final dio = MockDio();
      final calls = <Map<String, dynamic>>[];
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        calls.add(Map<String, dynamic>.from(
          invocation.namedArguments[#queryParameters] as Map,
        ));
        return okResponse('/api/v1/reports/receipts', _pageJson([]));
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);
      await controller.load();
      await controller.setSort('date_asc');
      expect(calls.last['sort'], 'date_asc');
      expect(calls.last['page'], 1);
    });

    test('custom same-day range sends local calendar dates', () async {
      final dio = MockDio();
      final calls = <Map<String, dynamic>>[];
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        calls.add(Map<String, dynamic>.from(
          invocation.namedArguments[#queryParameters] as Map,
        ));
        return okResponse('/api/v1/reports/receipts', _pageJson([]));
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);
      await controller.load();

      final filterNotifier = container.read(reportFilterProvider.notifier);
      filterNotifier.setDateFrom(DateTime(2025, 12, 31));
      filterNotifier.setDateTo(DateTime(2025, 12, 31));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(calls.last['date_from'], '2025-12-31');
      expect(calls.last['date_to'], '2025-12-31');
      expect(calls.last['page'], 1);
      expect(container.read(reportFilterProvider).preset, 'custom');
    });

    test('range crossing month and year boundaries sends both dates', () async {
      final dio = MockDio();
      final calls = <Map<String, dynamic>>[];
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        calls.add(Map<String, dynamic>.from(
          invocation.namedArguments[#queryParameters] as Map,
        ));
        return okResponse('/api/v1/reports/receipts', _pageJson([]));
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);
      await controller.load();

      final filterNotifier = container.read(reportFilterProvider.notifier);
      filterNotifier.setDateFrom(DateTime(2025, 12, 15));
      filterNotifier.setDateTo(DateTime(2026, 1, 15));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(calls.last['date_from'], '2025-12-15');
      expect(calls.last['date_to'], '2026-01-15');
      expect(calls.last['page'], 1);
    });

    test('last_month preset crosses a year boundary correctly', () {
      final filter = ReportFilter.fromPreset(
        'last_month',
        now: DateTime(2026, 1, 15),
      );
      expect(filter.dateFrom, DateTime(2025, 12, 1));
      expect(filter.dateTo, DateTime(2025, 12, 31));
      expect(filter.rangeParams()['date_from'], '2025-12-01');
      expect(filter.rangeParams()['date_to'], '2025-12-31');
    });

    test('changing the date range resets pagination and totals', () async {
      final dio = MockDio();
      final calls = <Map<String, dynamic>>[];
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        final params = Map<String, dynamic>.from(
          invocation.namedArguments[#queryParameters] as Map,
        );
        calls.add(params);
        if (params['date_from'] == reportDateParam(DateTime.now())) {
          final page = params['page'] as int;
          if (page == 1) {
            return okResponse(
              '/api/v1/reports/receipts',
              _pageJson(
                [_rowJson('s1'), _rowJson('s2')],
                total: 3,
                page: 1,
                pages: 2,
              ),
            );
          }
          return okResponse(
            '/api/v1/reports/receipts',
            _pageJson([_rowJson('s3')], total: 3, page: 2, pages: 2),
          );
        }
        return okResponse(
          '/api/v1/reports/receipts',
          _pageJson([_rowJson('new')], total: 1),
        );
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);
      await controller.load();
      await controller.loadMore();
      expect(container.read(receiptsProvider).items, hasLength(3));
      expect(container.read(receiptsProvider).page, 2);

      container.read(reportFilterProvider.notifier).setPreset('yesterday');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final state = container.read(receiptsProvider);
      expect(calls.last['page'], 1);
      expect(
        calls.last['date_from'],
        reportDateParam(DateTime.now().subtract(const Duration(days: 1))),
      );
      expect(state.items.map((r) => r.saleId).toList(), ['new']);
      expect(state.total, 1);
      expect(state.pages, 1);
      expect(state.hasMore, isFalse);
    });

    test('search and date filter combine, and filter reset restores today',
        () async {
      final dio = MockDio();
      final calls = <Map<String, dynamic>>[];
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        calls.add(Map<String, dynamic>.from(
          invocation.namedArguments[#queryParameters] as Map,
        ));
        return okResponse('/api/v1/reports/receipts', _pageJson([]));
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);
      await controller.load();

      final filterNotifier = container.read(reportFilterProvider.notifier);
      filterNotifier.setPreset('yesterday');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      controller.setQuery('widget');
      await Future<void>.delayed(kReceiptsSearchDebounce + const Duration(milliseconds: 20));

      expect(calls.last['q'], 'widget');
      expect(
        calls.last['date_from'],
        reportDateParam(DateTime.now().subtract(const Duration(days: 1))),
      );
      expect(calls.last['page'], 1);

      await controller.clearQuery();
      expect(calls.last.containsKey('q'), isFalse);
      expect(
        calls.last['date_from'],
        reportDateParam(DateTime.now().subtract(const Duration(days: 1))),
      );

      filterNotifier.reset();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(calls.last['date_from'], reportDateParam(DateTime.now()));
      expect(calls.last['date_to'], reportDateParam(DateTime.now()));
      expect(calls.last.containsKey('q'), isFalse);
    });

    test('start date changes preserve the end date across multiple edits',
        () async {
      final dio = MockDio();
      final calls = <Map<String, dynamic>>[];
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        calls.add(Map<String, dynamic>.from(
          invocation.namedArguments[#queryParameters] as Map,
        ));
        return okResponse('/api/v1/reports/receipts', _pageJson([]));
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);
      await controller.load();

      final filterNotifier = container.read(reportFilterProvider.notifier);
      filterNotifier.setDateFrom(DateTime(2026, 12, 1));
      filterNotifier.setDateTo(DateTime(2026, 12, 20));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(reportFilterProvider).dateFrom, DateTime(2026, 12, 1));
      expect(container.read(reportFilterProvider).dateTo, DateTime(2026, 12, 20));

      // Changing the start again must never move the end date.
      filterNotifier.setDateFrom(DateTime(2026, 12, 5));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(reportFilterProvider).dateFrom, DateTime(2026, 12, 5));
      expect(container.read(reportFilterProvider).dateTo, DateTime(2026, 12, 20));
      expect(calls.last['date_from'], '2026-12-05');
      expect(calls.last['date_to'], '2026-12-20');
      expect(calls.last['page'], 1);

      filterNotifier.setDateFrom(DateTime(2026, 12, 10));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(reportFilterProvider).dateFrom, DateTime(2026, 12, 10));
      expect(container.read(reportFilterProvider).dateTo, DateTime(2026, 12, 20));
      expect(calls.last['date_from'], '2026-12-10');
      expect(calls.last['date_to'], '2026-12-20');
    });

    test('end date changes preserve the start date across multiple edits',
        () async {
      final dio = MockDio();
      final calls = <Map<String, dynamic>>[];
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        calls.add(Map<String, dynamic>.from(
          invocation.namedArguments[#queryParameters] as Map,
        ));
        return okResponse('/api/v1/reports/receipts', _pageJson([]));
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);
      await controller.load();

      final filterNotifier = container.read(reportFilterProvider.notifier);
      filterNotifier.setDateFrom(DateTime(2026, 12, 1));
      filterNotifier.setDateTo(DateTime(2026, 12, 20));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      filterNotifier.setDateTo(DateTime(2026, 12, 25));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(reportFilterProvider).dateFrom, DateTime(2026, 12, 1));
      expect(container.read(reportFilterProvider).dateTo, DateTime(2026, 12, 25));
      expect(calls.last['date_from'], '2026-12-01');
      expect(calls.last['date_to'], '2026-12-25');

      filterNotifier.setDateTo(DateTime(2026, 12, 30));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(reportFilterProvider).dateFrom, DateTime(2026, 12, 1));
      expect(container.read(reportFilterProvider).dateTo, DateTime(2026, 12, 30));
      expect(calls.last['date_from'], '2026-12-01');
      expect(calls.last['date_to'], '2026-12-30');
      expect(container.read(reportFilterProvider).preset, 'custom');
    });

    test('invalid range sends no request and recovers when corrected', () async {
      final dio = MockDio();
      final calls = <Map<String, dynamic>>[];
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        calls.add(Map<String, dynamic>.from(
          invocation.namedArguments[#queryParameters] as Map,
        ));
        return okResponse('/api/v1/reports/receipts', _pageJson([_rowJson('keep')]));
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);
      await controller.load();
      expect(calls, hasLength(1));

      final filterNotifier = container.read(reportFilterProvider.notifier);
      // Start is today; moving the end to an earlier date makes the range invalid.
      filterNotifier.setDateTo(DateTime(2026, 12, 1));
      filterNotifier.setDateFrom(DateTime(2026, 12, 10));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(reportFilterProvider).isValid, isFalse);
      expect(calls, hasLength(1),
          reason: 'invalid range must not reach the API');
      // Existing rows stay visible while the user fixes the range.
      expect(container.read(receiptsProvider).items.single.saleId, 'keep');

      // A refresh/load while invalid also sends nothing.
      await controller.refresh();
      expect(calls, hasLength(1));

      // Correcting the end date produces a valid range and a fresh request.
      filterNotifier.setDateTo(DateTime(2026, 12, 20));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(reportFilterProvider).isValid, isTrue);
      expect(calls, hasLength(2));
      expect(calls.last['date_from'], '2026-12-10');
      expect(calls.last['date_to'], '2026-12-20');
      expect(calls.last['page'], 1);
    });

    test('valid custom range change resets pagination after page 2', () async {
      final dio = MockDio();
      final calls = <Map<String, dynamic>>[];
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        final params = Map<String, dynamic>.from(
          invocation.namedArguments[#queryParameters] as Map,
        );
        calls.add(params);
        if (params['date_from'] != '2026-12-01') {
          final page = params['page'] as int;
          if (page == 1) {
            return okResponse(
              '/api/v1/reports/receipts',
              _pageJson([_rowJson('a'), _rowJson('b')],
                  total: 3, page: 1, pages: 2),
            );
          }
          return okResponse(
            '/api/v1/reports/receipts',
            _pageJson([_rowJson('c')], total: 3, page: 2, pages: 2),
          );
        }
        return okResponse(
          '/api/v1/reports/receipts',
          _pageJson([_rowJson('new')], total: 1),
        );
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);
      await controller.load();
      await controller.loadMore();
      expect(container.read(receiptsProvider).page, 2);

      final filterNotifier = container.read(reportFilterProvider.notifier);
      filterNotifier.setDateFrom(DateTime(2026, 12, 1));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(calls.last['date_from'], '2026-12-01');
      expect(calls.last['date_to'], '2026-12-20');
      expect(calls.last['page'], 1);
      final state = container.read(receiptsProvider);
      expect(state.items.map((r) => r.saleId).toList(), ['new']);
      expect(state.total, 1);
      expect(state.hasMore, isFalse);
    });

    test('preset still resolves both bounds after a custom range', () async {
      final dio = MockDio();
      final calls = <Map<String, dynamic>>[];
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        calls.add(Map<String, dynamic>.from(
          invocation.namedArguments[#queryParameters] as Map,
        ));
        return okResponse('/api/v1/reports/receipts', _pageJson([]));
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);
      await controller.load();

      final filterNotifier = container.read(reportFilterProvider.notifier);
      filterNotifier.setDateFrom(DateTime(2026, 12, 1));
      filterNotifier.setDateTo(DateTime(2026, 12, 20));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(reportFilterProvider).preset, 'custom');

      filterNotifier.setPreset('yesterday');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final yesterday = DateTime.now().subtract(const Duration(days: 1));
      expect(container.read(reportFilterProvider).preset, 'yesterday');
      expect(calls.last['date_from'], reportDateParam(yesterday));
      expect(calls.last['date_to'], reportDateParam(yesterday));
      expect(calls.last['page'], 1);
    });

    test('error mapping: 403 → localized permission_denied', () async {
      final dio = MockDio();
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenThrow(DioException(
        requestOptions: RequestOptions(path: '/api/v1/reports/receipts'),
        type: DioExceptionType.badResponse,
        response: Response<dynamic>(
          requestOptions: RequestOptions(path: '/api/v1/reports/receipts'),
          statusCode: 403,
          data: <String, dynamic>{
            'error': <String, dynamic>{
              'code': 'FORBIDDEN',
              'message': 'denied',
            },
          },
        ),
      ));
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      await container.read(receiptsProvider.notifier).load();
      final state = container.read(receiptsProvider);
      expect(state.items, isEmpty);
      expect(state.error, AppStrings.t('permission_denied', 'ar'));
    });

    test('loadMore failure keeps existing rows and exposes the error', () async {
      final dio = MockDio();
      var calls = 0;
      when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
          .thenAnswer((invocation) async {
        calls++;
        if (calls == 1) {
          return okResponse(
            '/api/v1/reports/receipts',
            _pageJson([_rowJson('s1')], total: 2, page: 1, pages: 2),
          );
        }
        throw DioException.connectionError(
          requestOptions: RequestOptions(path: '/api/v1/reports/receipts'),
          reason: 'down',
        );
      });
      final container = makeContainer(dio);
      addTearDown(container.dispose);
      final controller = container.read(receiptsProvider.notifier);
      await controller.load();
      await controller.loadMore();
      final state = container.read(receiptsProvider);
      expect(state.items.single.saleId, 's1');
      expect(state.error, AppStrings.t('network_error_retry', 'ar'));
      expect(state.loadingMore, isFalse);
    });
  });
}
