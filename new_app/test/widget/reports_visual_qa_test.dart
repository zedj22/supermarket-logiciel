// Visual QA harness (not a contract test): renders the real report/dashboard
// widgets in the three locales at two window sizes, saves a PNG per shot to
// the system temp folder, and fails on any layout overflow / build error.
//
// Run with:  flutter test test/widget/reports_visual_qa_test.dart
// Images land in: <system temp>/klickpos_qa/*.png
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/permission_helpers.dart';
import 'package:supermarket_pos/features/dashboard/dashboard_screen.dart';
import 'package:supermarket_pos/features/reports/report_tabs.dart';
import 'package:supermarket_pos/features/purchases/purchase_multi_picker.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/main.dart';
import 'package:supermarket_pos/network/api_client.dart';

class MockDio extends Mock implements Dio {}

const _boundaryKey = Key('qa-boundary');

Map<String, dynamic> _totals() => {
  'gross_sales': '1200.000',
  'discounts_total': '15.000',
  'sales_after_discounts': '1185.000',
  'returns_count': 2,
  'returns_total': '150.000',
  'return_activity_count': 1,
  'return_activity_total': '40.000',
  'net_sales': '1035.000',
  'cogs': '600.000',
  'returns_cost': '45.000',
  'cogs_net': '555.000',
  'gross_profit': '480.000',
  'expenses_total': '100.000',
  'net_profit': '380.000',
  'invoice_count': 9,
  'items_sold': '30',
};

Map<String, dynamic> _financialJson() => {
  'date_from': '2026-09-01',
  'date_to': '2026-09-30',
  ..._totals(),
  'line_discounts': '10.000',
  'invoice_discounts': '5.000',
  'expenses_drawer': '60.000',
  'expenses_external': '40.000',
  'profit_margin_pct': '36.71',
  'paid_cash': '700.000',
  'paid_card': '300.000',
  'paid_partial': '170.000',
  'collected_total': '1170.000',
  'debt_created': '0.000',
  'change_total': '0.000',
  'outstanding_debt': '0.000',
  'debt_collected': '0.000',
  'ar_outstanding': '0.000',
  'customers_with_debt': 0,
  'device_breakdown': [
    {
      'device_id': 'POS-1',
      'invoice_count': 9,
      'net_sales': '1170.000',
      'share_pct': '100.00',
    },
  ],
};

Map<String, dynamic> _dailyJson() => {
  'date_from': '2026-09-01',
  'date_to': '2026-09-03',
  'items': [
    {
      'date': '2026-09-01',
      'sales_after_discounts': '400.000',
      'attributed_returns_total': '150.000',
      'net_sales': '250.000',
      'returns_total': '40.000',
      'cogs_net': '150.000',
      'gross_profit': '100.000',
      'expenses': '30.000',
      'net_profit': '70.000',
      'invoice_count': 3,
      'items_sold': '10',
    },
    for (final day in ['2026-09-02', '2026-09-03'])
      {
        'date': day,
        'sales_after_discounts': '392.500',
        'attributed_returns_total': '0.000',
        'net_sales': '392.500',
        'returns_total': '0.000',
        'cogs_net': '202.500',
        'gross_profit': '190.000',
        'expenses': '35.000',
        'net_profit': '155.000',
        'invoice_count': 3,
        'items_sold': '10',
      },
  ],
  'totals': _totals(),
};

Map<String, dynamic> _hourlyJson() => {
  'date_from': '2026-09-01',
  'date_to': '2026-09-01',
  'items': [
    for (final hour in [9, 10, 11, 12])
      {
        'hour': '2026-09-01T${hour.toString().padLeft(2, '0')}:00:00Z',
        'sales_after_discounts': '350.000',
        'attributed_returns_total': hour == 10 ? '150.000' : '0.000',
        'net_sales': hour == 10 ? '200.000' : '350.000',
        'returns_total': hour == 11 ? '40.000' : '0.000',
        'returns_count': hour == 11 ? 1 : 0,
        'items_sold': '6',
        'invoice_count': 2,
      },
  ],
  'totals': _totals(),
};

Map<String, dynamic> _productsJson() => {
  'date_from': '2026-09-01',
  'date_to': '2026-09-30',
  'sort': 'net_revenue',
  'items': [
    for (final name in ['Cola 1L', 'Lait Candia 1L', 'Pain complet'])
      {
        'item_id': 'p-$name',
        'kind': 'product',
        'name': name,
        'sku': 'SKU-$name',
        'category': 'Épicerie',
        'qty_sold': '12',
        'gross': '400.000',
        'line_discounts': '0.000',
        'invoice_discount_share': '5.000',
        'net_revenue': '395.000',
        'return_qty': '3',
        'return_amount': '50.000',
        'cogs': '150.000',
        'return_cost': '15.000',
        'gross_profit': '245.000',
        'margin_pct': '63.33',
      },
  ],
  'total': 3,
  'page': 1,
  'page_size': 100,
  'pages': 1,
  'totals': _totals(),
};

Map<String, dynamic> _dashboardJson() => {
  'date_from': '2026-09-30',
  'date_to': '2026-09-30',
  'today_sales': '1035.000',
  'today_gross_sales': '1185.000',
  'today_returns_total': '150.000',
  'today_returns_count': 2,
  'today_return_activity_total': '40.000',
  'today_invoices': 9,
  'today_net_profit': '380.000',
  'today_expenses': '100.000',
  'total_products': 10,
  'total_customers': 3,
  'stock_value': '500.000',
  'low_stock_count': 1,
  'customers_with_debt': 0,
  'total_debt': '0.000',
  'recent_sales': [
    {
      'id': 's1',
      'invoice_number': 'INV-0001',
      'total': '350.000',
      'created_at': '2026-09-30T10:00:00Z',
      'customer_name': 'Ali',
    },
  ],
  'top_products': [
    {'name': 'Cola 1L', 'qty_sold': '12', 'net_revenue': '395.000'},
  ],
};

const _emptyPage = <String, dynamic>{
  'items': <Map<String, dynamic>>[],
  'total': 0,
  'page': 1,
  'page_size': 100,
  'pages': 1,
  'totals': <String, dynamic>{},
};

Response<dynamic> _ok(String path, Object? data) => Response<dynamic>(
  requestOptions: RequestOptions(path: path),
  statusCode: 200,
  data: data,
);

MockDio _dio() {
  final dio = MockDio();
  when(() => dio.interceptors).thenReturn(Interceptors());
  when(() => dio.options).thenReturn(BaseOptions());
  when(
    () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
  ).thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String;
    if (path.contains('/reports/financial')) return _ok(path, _financialJson());
    if (path.contains('/reports/daily')) return _ok(path, _dailyJson());
    if (path.contains('/reports/hourly')) return _ok(path, _hourlyJson());
    if (path.contains('/reports/products')) return _ok(path, _productsJson());
    if (path.contains('/dashboard')) return _ok(path, _dashboardJson());
    return _ok(path, _emptyPage);
  });
  when(() => dio.get(any())).thenAnswer(
    (invocation) async =>
        _ok(invocation.positionalArguments.first as String, _emptyPage),
  );
  return dio;
}

/// Real fonts, so screenshots show the real Arabic/French/English labels
/// instead of the test renderer's placeholder boxes.
Future<void> _loadFonts() async {
  for (final family in const ['IBMPlexSansArabic', 'Roboto', 'Ahem']) {
    final loader = FontLoader(family);
    for (final file in const [
      'assets/fonts/IBMPlexSansArabic-Regular.ttf',
      'assets/fonts/IBMPlexSansArabic-Bold.ttf',
    ]) {
      loader.addFont(
        Future.value(File(file).readAsBytesSync().buffer.asByteData()),
      );
    }
    await loader.load();
  }
}

/// Bounded settle: a live timer must never hang the QA run.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _shot(WidgetTester tester, String name) async {
  // ignore: avoid_print
  print('QA shot $name');
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_boundaryKey),
  );
  // Image decoding needs the real async zone in widget tests.
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final dir = Directory('${Directory.systemTemp.path}/klickpos_qa')
      ..createSync(recursive: true);
    File('${dir.path}/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}

Future<void> _pumpBody(
  WidgetTester tester,
  MockDio dio,
  AppLocale locale,
  Widget body,
) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
        // No login in this harness: grant the report scope directly so the
        // dashboard renders its cards instead of the denied view.
        hasPermissionProvider('report_financial').overrideWithValue(true),
        localeProvider.overrideWith((_) => LocaleNotifier()..setLocale(locale)),
      ],
      child: MaterialApp(
        // The launcher sets these; the harness must too, or widgets that
        // read Localizations.localeOf fall back to English.
        locale: Locale(locale.name),
        supportedLocales: appSupportedLocales,
        localizationsDelegates: appLocalizationsDelegates,
        theme: ThemeData(fontFamily: 'IBMPlexSansArabic'),
        home: Directionality(
          textDirection: locale == AppLocale.ar
              ? TextDirection.rtl
              : TextDirection.ltr,
          child: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(16),
              child: RepaintBoundary(key: _boundaryKey, child: body),
            ),
          ),
        ),
      ),
    ),
  );
  await _settle(tester);
}

Map<String, dynamic> _pickerProduct(int index) => {
  'id': 'p$index',
  'name': 'Picker ${index.toString().padLeft(3, '0')}',
  'barcode': null,
  'sku': null,
  'unit': 'piece',
  'price': '150.000',
  'cost': '100.000',
  'avg_cost': '100.000',
  'quantity': '5.000',
  'low_stock_threshold': '5',
  'allow_negative_stock': false,
  'vat_rate': 0,
  'is_archived': false,
  'category_id': 'cat-bakery',
  'category_name': 'Bakery',
};

MockDio _pickerDio(int size) {
  final dio = MockDio();
  when(() => dio.interceptors).thenReturn(Interceptors());
  when(() => dio.options).thenReturn(BaseOptions());
  when(
    () => dio.get(any(), queryParameters: any(named: 'queryParameters')),
  ).thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String;
    if (path.contains('/categories')) {
      return _ok(path, {
        'items': [
          {
            'id': 'cat-bakery',
            'name': 'Bakery',
            'parent_id': null,
            'sort_order': 0,
            'product_count': size,
            'is_archived': false,
          },
        ],
        'total': 1,
        'page': 1,
        'page_size': 100,
        'pages': 1,
      });
    }
    return _ok(path, _emptyPage);
  });
  when(() => dio.get(any())).thenAnswer(
    (invocation) async =>
        _ok(invocation.positionalArguments.first as String, _emptyPage),
  );
  when(() => dio.post(any(), data: any(named: 'data'))).thenAnswer((
    invocation,
  ) async {
    final path = invocation.positionalArguments.first as String;
    final body = Map<String, dynamic>.from(
      (invocation.namedArguments[#data] as Map?) ?? const {},
    );
    final excluded = (body['exclude_ids'] as List?)?.cast<String>() ?? const [];
    final eligible = [
      for (var i = 0; i < size; i++)
        if (!excluded.contains('p$i')) _pickerProduct(i),
    ];
    if (path.contains('/select-all')) {
      return _ok(path, {'items': eligible, 'total': eligible.length, 'pages': 1});
    }
    final page = body['page'] as int? ?? 1;
    final pageSize = body['page_size'] as int? ?? 50;
    final start = (page - 1) * pageSize;
    return _ok(path, {
      'items': eligible.skip(start).take(pageSize).toList(),
      'total': eligible.length,
      'page': page,
      'pages': (eligible.length / pageSize).ceil(),
    });
  });
  return dio;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await _loadFonts();
  });

  for (final locale in AppLocale.values) {
    for (final size in const [Size(1280, 720), Size(1024, 768)]) {
      final tag = '${locale.name}_${size.width.toInt()}';
      testWidgets('visual QA $tag', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final dio = _dio();

        // ignore: avoid_print
        print('QA step dashboard $tag');
        await _pumpBody(tester, dio, locale, const DashboardScreen());
        expect(tester.takeException(), isNull);
        await _shot(tester, 'dashboard_$tag');

        await _pumpBody(tester, dio, locale, const FinancialTab());
        expect(tester.takeException(), isNull);
        await _shot(tester, 'financial_$tag');

        await _pumpBody(tester, dio, locale, const DailyTab());
        expect(tester.takeException(), isNull);
        await _shot(tester, 'daily_$tag');

        await _pumpBody(tester, dio, locale, const HourlyTab());
        expect(tester.takeException(), isNull);
        await _shot(tester, 'hourly_$tag');

        await _pumpBody(tester, dio, locale, const ProductsTab());
        expect(tester.takeException(), isNull);
        await _shot(tester, 'products_$tag');
      });
    }
  }

  // The purchase picker: 250 products, 100 of them already staged.
  for (final locale in const [AppLocale.ar, AppLocale.en]) {
    testWidgets('visual QA picker ${locale.name}', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final dio = _pickerDio(250);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
            localeProvider.overrideWith(
              (_) => LocaleNotifier()..setLocale(locale),
            ),
          ],
          child: RepaintBoundary(
            key: _boundaryKey,
            child: MaterialApp(
              locale: Locale(locale.name),
              supportedLocales: appSupportedLocales,
              localizationsDelegates: appLocalizationsDelegates,
              theme: ThemeData(fontFamily: 'IBMPlexSansArabic'),
              home: Scaffold(
                body: Builder(
                  builder: (context) => Center(
                    child: ElevatedButton(
                      key: const Key('qa-open-picker'),
                      onPressed: () => showPurchaseProductMultiPicker(
                        context,
                        excludeIds: {
                          for (var i = 0; i < 100; i++) 'p$i',
                        },
                      ),
                      child: const Text('open'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await _settle(tester);
      await tester.tap(find.byKey(const Key('qa-open-picker')));
      await _settle(tester);
      await _shot(tester, 'picker_${locale.name}');

      // The "select all matching" label must show the eligible count.
      await tester.tap(
        find.byKey(const Key('purchase-product-multi-picker-select-matching')),
      );
      await _settle(tester);
      await _shot(tester, 'picker_selected_${locale.name}');
      expect(tester.takeException(), isNull);
    });
  }
}
