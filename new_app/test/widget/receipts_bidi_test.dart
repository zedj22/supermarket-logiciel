// Sales Receipts RTL/LTR numeric rendering tests.
//
// Root cause under test: receipt cards rendered `'<Arabic label>: <value>'`
// in a plain RTL `Text`. Bidi rule W7 reverses space-grouped digits that
// follow a strong RTL run, so profit values above 1 000 rendered as
// `67 345 2` instead of `2 345.67`. Invoice numbers, dates and quantity
// runs in plain RTL paragraphs could reorder the same way.
//
// These tests assert REAL glyph order through RenderParagraph box
// coordinates (the Ahem test font runs the real ICU bidi algorithm), not
// only string formatting. The same widgets are checked in Arabic RTL and
// in French / English LTR.
import 'dart:ui' show TextDirection;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supermarket_pos/core/numeric_text.dart';
import 'package:supermarket_pos/features/auth/auth_models.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/reports/receipts_tab.dart';
import 'package:supermarket_pos/features/reports/report_widgets.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/network/api_client.dart';

class MockDio extends Mock implements Dio {}

const String _invoice = 'INV-20261219-101500-1800-79a6';
const String _returnNumber = 'RET-20261219-0001';
const String _saleDateIso = '2026-12-19T10:15:00Z';
const String _returnDateIso = '2026-12-19T11:00:00Z';

Map<String, dynamic> _row(
  String id, {
  String invoice = _invoice,
  String total = '12345.67',
  String grossProfit = '2345.67',
  String margin = '123.45',
  String qty = '1200.000',
  int products = 12,
}) =>
    <String, dynamic>{
      'sale_id': id,
      'invoice_number': invoice,
      'sale_date': _saleDateIso,
      'status': 'completed',
      'customer_name': 'Customer $id',
      'customer_phone': '0555000111',
      'user_name': 'Admin',
      'payment_method': 'cash',
      'payment_status': 'partial',
      'product_count': products,
      'total_quantity': qty,
      'subtotal': '13000.000',
      'discounts': '654.330',
      'total': total,
      'paid': '10000.000',
      'change': '0.000',
      'debt': '1234.560',
      'has_returns': true,
      'returns_count': 1,
      'returns_total': '1500.000',
      'cogs': '9000.000',
      'returns_cost': '600.000',
      'net_revenue': '10845.670',
      'gross_profit': grossProfit,
      'margin_pct': margin,
      'profit_available': true,
      'profit_partial': false,
    };

Map<String, dynamic> _detail() => <String, dynamic>{
      'sale_id': 'big',
      'invoice_number': _invoice,
      'sale_date': _saleDateIso,
      'status': 'completed',
      'payment_method': 'cash',
      'payment_status': 'partial',
      'customer_name': 'Customer big',
      'customer_phone': '0555000111',
      'cashier_name': 'Admin',
      'lines': <Map<String, dynamic>>[
        {
          'id': 'l1',
          'product_id': 'p1',
          'kind': 'product',
          'product_name': 'Widget',
          'product_sku': 'SKU-1234',
          'product_barcode': '8718114202402',
          'product_unit': 'piece',
          'quantity': '1200.000',
          'base_quantity': '1200.000',
          'unit_price': '1234.560',
          'unit_cost': '900.250',
          'line_discount': '99.250',
          'line_total': '1481471.750',
          'invoice_discount_share': '0.000',
          'returned_quantity': '12.000',
          'returned_amount': '1200.500',
          'returned_cost': '600.000',
          'net_line_total': '1480272.500',
          'line_cost': '1080300.000',
          'line_gross_profit': '400071.750',
          'line_margin_pct': '37.03',
        },
      ],
      'payments': <Map<String, dynamic>>[
        {'id': 'pay1', 'method': 'cash', 'amount': '10000.000'},
      ],
      'returns': <Map<String, dynamic>>[
        {
          'return_id': 'r1',
          'return_number': _returnNumber,
          'return_date': _returnDateIso,
          'total': '1500.000',
          'discount': '0.000',
        },
      ],
      'totals': <String, dynamic>{
        'subtotal': '15000.000',
        'discount': '100.500',
        'discounts_total': '100.500',
        'total': '12345.670',
        'paid': '10000.000',
        'change': '0.000',
        'debt': '1234.560',
        'payment_status': 'partial',
        'returns_count': 1,
        'returns_total': '1500.000',
        'returns_cost': '600.000',
        'cogs': '9000.000',
        'cogs_net': '8400.000',
        'net_revenue': '10845.670',
        'gross_profit': '2345.670',
        'margin_pct': '123.45',
        'profit_available': true,
        'profit_partial': false,
      },
    };

class _Segment {
  final String value;
  final int start;

  const _Segment(this.value, this.start);
}

List<_Segment> _isolatedSegments(String data) {
  final out = <_Segment>[];
  var i = 0;
  while (i < data.length) {
    final s = data.indexOf('\u2066', i);
    if (s < 0) break;
    final e = data.indexOf('\u2069', s + 1);
    if (e < 0) break;
    out.add(_Segment(data.substring(s + 1, e), s + 1));
    i = e + 1;
  }
  return out;
}

TextBox _boxAt(RenderParagraph p, int start, int end) => p
    .getBoxesForSelection(
      TextSelection(baseOffset: start, extentOffset: end),
    )
    .first;

bool _hasDigit(String value) => RegExp('[0-9]').hasMatch(value);

/// True when the run [value] at [start] is laid out left-to-right:
/// digit boxes increase left-to-right on each rendered line, an optional
/// leading minus sits left of the first digit, and an optional trailing
/// `%` sits right of the last digit.
bool _runLtrOrder(RenderParagraph p, int start, String value) {
  final digits = <int>[];
  for (var i = 0; i < value.length; i++) {
    final c = value.codeUnitAt(i);
    if (c >= 0x30 && c <= 0x39) digits.add(i);
  }
  if (digits.isEmpty) return false;
  double? prevLeft;
  double? prevTop;
  for (final i in digits) {
    final box = _boxAt(p, start + i, start + i + 1);
    if (prevTop != null && (box.top - prevTop).abs() < 0.5) {
      if (box.left <= prevLeft!) return false;
    }
    prevLeft = box.left;
    prevTop = box.top;
  }
  if (value.startsWith('-')) {
    final minus = _boxAt(p, start, start + 1);
    final firstDigit = _boxAt(p, start + digits.first, start + digits.first + 1);
    if ((minus.top - firstDigit.top).abs() < 0.5 &&
        minus.left >= firstDigit.left) {
      return false;
    }
  }
  final pct = value.indexOf('%');
  if (pct >= 0) {
    final pctBox = _boxAt(p, start + pct, start + pct + 1);
    final lastDigit =
        _boxAt(p, start + digits.last, start + digits.last + 1);
    if ((lastDigit.top - pctBox.top).abs() < 0.5 &&
        lastDigit.left >= pctBox.left) {
      return false;
    }
  }
  return true;
}

Text _textByKey(WidgetTester tester, String key) =>
    tester.widget<Text>(find.byKey(Key(key)));

RenderParagraph _paragraphByKey(WidgetTester tester, String key) =>
    tester.renderObject<RenderParagraph>(find.byKey(Key(key)));

/// Asserts that [values] appear inside the Text with [key] (isolated or as a
/// standalone numericText value) and render in left-to-right glyph order.
void _expectValuesLtr(
  WidgetTester tester,
  String key,
  List<String> values,
) {
  final data = _textByKey(tester, key).data!;
  final p = _paragraphByKey(tester, key);
  for (final value in values) {
    final wrapped = bidiIsolateLtr(value);
    final at = data.indexOf(wrapped);
    final start = at >= 0 ? at + 1 : data.indexOf(value);
    expect(
      start,
      greaterThanOrEqualTo(0),
      reason: 'value "$value" not found in "$data" (key $key)',
    );
    expect(
      _runLtrOrder(p, start, value),
      isTrue,
      reason: '"$value" must render left-to-right inside "$data"',
    );
  }
}

/// Asserts every isolated segment containing digits keeps LTR order and
/// returns the segment payloads for further checks.
List<String> _expectIsolatedSegmentsLtr(
  WidgetTester tester,
  String key,
) {
  final data = _textByKey(tester, key).data!;
  final p = _paragraphByKey(tester, key);
  final segments = _isolatedSegments(data);
  final payloads = <String>[];
  for (final seg in segments) {
    if (!_hasDigit(seg.value)) continue;
    expect(
      _runLtrOrder(p, seg.start, seg.value),
      isTrue,
      reason: 'isolated segment "${seg.value}" must render left-to-right '
          'inside "$data"',
    );
    payloads.add(seg.value);
  }
  return payloads;
}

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

  Widget harness(MockDio dio, AppLocale locale) {
    final rtl = locale == AppLocale.ar;
    return ProviderScope(
      key: UniqueKey(),
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
        currentUserProvider.overrideWithValue(
          AuthUser(
            id: 'u1',
            fullName: 'Admin',
            isActive: true,
            roles: const ['admin'],
            permissions: const ['report_financial'],
          ),
        ),
        localeProvider.overrideWith(
          (_) => LocaleNotifier()..setLocale(locale),
        ),
      ],
      child: MaterialApp(
        locale: Locale(locale.name),
        builder: (context, child) => Directionality(
          textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
          child: child!,
        ),
        home: const Scaffold(
          body: SizedBox(
            width: 1000,
            height: 700,
            child: ReceiptsTab(),
          ),
        ),
      ),
    );
  }

  void stubDio(MockDio dio) {
    when(() => dio.interceptors).thenReturn(Interceptors());
    when(() => dio.options).thenReturn(BaseOptions());
    when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
        .thenAnswer((invocation) async {
      final path = invocation.positionalArguments.first as String;
      if (path.contains('/receipts/')) {
        return ok(path, _detail());
      }
      return ok(path, <String, dynamic>{
        'date_from': '2026-12-19',
        'date_to': '2026-12-19',
        'status': 'all',
        'items': [
          _row('big'),
          _row(
            'neg',
            invoice: 'INV-20261219-101500-1801-0a6b',
            total: '1000.000',
            grossProfit: '-1234.560',
            margin: '-33.330',
            qty: '999.000',
            products: 1,
          ),
        ],
        'total': 2,
        'page': 1,
        'page_size': 50,
        'pages': 1,
      });
    });
  }

  for (final locale in AppLocale.values) {
    final rtl = locale == AppLocale.ar;
    final dir = rtl ? TextDirection.rtl : TextDirection.ltr;

    testWidgets(
      '${locale.name}: receipt list keeps numbers in LTR order',
      (tester) async {
        final dio = MockDio();
        stubDio(dio);
        await tester.pumpWidget(harness(dio, locale));
        await tester.pumpAndSettle();

        // Profit above 1 000 and markup percentage in an Arabic/French/
        // English label + value fact.
        _expectValuesLtr(
          tester,
          'receipt-row-profit-big',
          const ['2 345.67'],
        );
        _expectValuesLtr(
          tester,
          'receipt-row-margin-big',
          const ['123.45%'],
        );
        _expectValuesLtr(
          tester,
          'receipt-row-qty-big',
          const ['1 200'],
        );
        _expectValuesLtr(
          tester,
          'receipt-row-products-big',
          const ['12'],
        );

        // Sale total above 10 000 is a standalone numericText (LTR).
        final totalText = _textByKey(tester, 'receipt-row-total-big');
        expect(totalText.textDirection, TextDirection.ltr);
        expect(totalText.data, '12 345.67');
        _expectValuesLtr(
          tester,
          'receipt-row-total-big',
          const ['12 345.67'],
        );

        // Negative profit, negative percentage, 999 and 1 000 boundaries.
        _expectValuesLtr(
          tester,
          'receipt-row-profit-neg',
          const ['-1 234.56'],
        );
        _expectValuesLtr(
          tester,
          'receipt-row-margin-neg',
          const ['-33.33%'],
        );
        _expectValuesLtr(
          tester,
          'receipt-row-qty-neg',
          const ['999'],
        );
        _expectValuesLtr(
          tester,
          'receipt-row-total-neg',
          const ['1 000'],
        );

        // Receipt number with digits and hyphens stays coherent.
        _expectValuesLtr(
          tester,
          'receipt-row-invoice-big',
          const [_invoice],
        );
        final invoiceText = _textByKey(tester, 'receipt-row-invoice-big');
        expect(
          invoiceText.textDirection,
          isNull,
          reason: 'the card keeps its inherited paragraph direction',
        );
        expect(
          _paragraphByKey(tester, 'receipt-row-invoice-big').textDirection,
          dir,
        );

        // Date inside the meta line is isolated and keeps its digit order.
        final meta = _textByKey(tester, 'receipt-row-meta-big');
        final metaSegments = _isolatedSegments(meta.data!);
        expect(metaSegments, hasLength(1));
        expect(
          _runLtrOrder(
            _paragraphByKey(tester, 'receipt-row-meta-big'),
            metaSegments.first.start,
            metaSegments.first.value,
          ),
          isTrue,
        );
      },
    );

    testWidgets(
      '${locale.name}: receipt detail keeps numbers in LTR order',
      (tester) async {
        final dio = MockDio();
        stubDio(dio);
        await tester.pumpWidget(harness(dio, locale));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('receipt-row-big')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('receipt-detail-dialog')), findsOneWidget);

        // Title receipt number with digits and hyphens.
        _expectValuesLtr(
          tester,
          'receipt-detail-invoice',
          const [_invoice],
        );

        // Date and phone in info rows are isolated, order preserved.
        final datePayloads =
            _expectIsolatedSegmentsLtr(tester, 'receipt-detail-date');
        expect(datePayloads, [reportDateTimeLabel(_saleDateIso)]);
        final phonePayloads =
            _expectIsolatedSegmentsLtr(tester, 'receipt-detail-phone');
        expect(phonePayloads, ['0555000111']);
        final dateText = _textByKey(tester, 'receipt-detail-date');
        expect(dateText.textDirection, isNull);
        expect(
          _paragraphByKey(tester, 'receipt-detail-date').textDirection,
          dir,
        );

        // Line total is a standalone numericText (LTR).
        final lineTotal = _textByKey(tester, 'receipt-detail-line-total-0');
        expect(lineTotal.textDirection, TextDirection.ltr);
        expect(lineTotal.data, '1 481 471.75');
        _expectValuesLtr(
          tester,
          'receipt-detail-line-total-0',
          const ['1 481 471.75'],
        );

        // Quantity and unit-price combination: both runs isolated.
        final qtyPayloads =
            _expectIsolatedSegmentsLtr(tester, 'receipt-detail-line-qty-0');
        expect(qtyPayloads, hasLength(2));
        expect(qtyPayloads[0], startsWith('1 200 '));
        expect(qtyPayloads[1], '1 234.56');

        // Returned quantity + amount on the line.
        final returnedPayloads = _expectIsolatedSegmentsLtr(
            tester, 'receipt-detail-line-returned-0');
        expect(returnedPayloads, hasLength(2));
        expect(returnedPayloads[0], startsWith('12 '));
        expect(returnedPayloads[1], '1 200.5');

        // Admin line cost and line profit.
        final profitPayloads = _expectIsolatedSegmentsLtr(
            tester, 'receipt-detail-line-profit-0');
        expect(profitPayloads, const ['900.25', '400 071.75']);

        // Scroll the dialog body top-to-bottom: financial summary, returns,
        // payments and the admin profit section.
        final scrollable = find.descendant(
          of: find.byKey(const Key('receipt-detail-body')),
          matching: find.byType(Scrollable),
        );
        Future<void> reveal(Finder finder) async {
          await tester.scrollUntilVisible(finder, 120, scrollable: scrollable);
          await tester.pumpAndSettle();
        }

        Future<void> checkAmount(String key, String expected) async {
          await reveal(find.byKey(Key(key)));
          final t = _textByKey(tester, key);
          expect(t.textDirection, TextDirection.ltr,
              reason: '$key is a standalone numericText');
          expect(t.data, expected);
          _expectValuesLtr(tester, key, [expected]);
        }

        for (final entry in <String, String>{
          'receipt-detail-subtotal': '15 000',
          'receipt-detail-total': '12 345.67',
          'receipt-detail-paid': '10 000',
          'receipt-detail-debt': '1 234.56',
          'receipt-detail-returns-total': '1 500',
        }.entries) {
          await checkAmount(entry.key, entry.value);
        }

        // Return document number and date keep their numeric runs.
        final returnTextFinder = find.byWidgetPredicate(
          (w) => w is Text && (w.data ?? '').contains(_returnNumber),
        );
        await reveal(returnTextFinder);
        expect(returnTextFinder, findsOneWidget);
        final returnText = tester.widget<Text>(returnTextFinder);
        final returnParagraph =
            tester.renderObject<RenderParagraph>(returnTextFinder);
        final returnSegments = _isolatedSegments(returnText.data!);
        expect(returnSegments, hasLength(2));
        expect(returnSegments[0].value, _returnNumber);
        expect(returnSegments[1].value, reportDateTimeLabel(_returnDateIso));
        for (final seg in returnSegments) {
          expect(
            _runLtrOrder(returnParagraph, seg.start, seg.value),
            isTrue,
            reason: 'return segment "${seg.value}" must render LTR',
          );
        }

        for (final entry in <String, String>{
          'receipt-profit-cogs': '9 000',
          'receipt-profit-gross': '2 345.67',
          'receipt-profit-margin': '123.45%',
        }.entries) {
          await checkAmount(entry.key, entry.value);
        }

        await tester.tap(find.byKey(const Key('receipt-detail-close')));
        await tester.pumpAndSettle();
      },
    );
  }

  testWidgets(
    'counter-proof: plain RTL Text reverses grouped profit digits',
    (tester) async {
      const plain = 'الربح: 12 345.67';
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.rtl,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 700),
              child: const Text(plain),
            ),
          ),
        ),
      );
      final p = tester.renderObject<RenderParagraph>(find.byType(Text));
      final start = plain.indexOf('12 345.67');
      expect(
        _runLtrOrder(p, start, '12 345.67'),
        isFalse,
        reason: 'the detector must see the W7 reordering it guards against',
      );
    },
  );
}
