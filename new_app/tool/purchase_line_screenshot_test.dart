// Visual verification harness for the purchase-line intelligence dialog.
// NOT part of the default `flutter test` run (it lives outside test/ and
// writes PNGs into build/screenshots/). Run with:
//
//   flutter test tool/purchase_line_screenshot_test.dart --update-goldens
//
// It renders the REAL dialog (real strings, real theme, bundled Arabic
// font) with a mocked product/history API at the two laptop sizes plus
// 1080p, in English and Arabic, so the sections laid out in the final
// report can be inspected as pixels.
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/purchases/purchase_line_dialog.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/network/api_client.dart';
import 'package:supermarket_pos/theme/app_theme.dart';

class MockDio extends Mock implements Dio {}

class FakeCredentialStorage extends SecureCredentialStorage {
  @override
  Future<bool> hasToken() async => true;

  @override
  Future<String?> readToken() async => 'tok';

  @override
  Future<void> saveToken(String token) async {}

  @override
  Future<void> saveUserId(String userId) async {}

  @override
  Future<void> saveUserName(String name) async {}

  @override
  Future<void> saveUserRoles(List<String> roles) async {}

  @override
  Future<void> saveUserPermissions(List<String> permissions) async {}

  @override
  Future<List<String>> readUserRoles() async => ['admin'];

  @override
  Future<List<String>> readUserPermissions() async => [];

  @override
  Future<void> clearAll() async {}
}

Future<void> _loadFonts() async {
  for (final weight in ['Regular', 'Bold']) {
    final bytes =
        await File('assets/fonts/IBMPlexSansArabic-$weight.ttf').readAsBytes();
    final loader = FontLoader('IBMPlexSansArabic')
      ..addFont(Future.value(ByteData.sublistView(bytes)));
    await loader.load();
  }
}

Map<String, dynamic> _historyEntry({
  String invoice = 'PUR-20261130-220940-392-8eaf',
  String date = '2026-11-30T22:09:40Z',
  String cost = '180.000',
  String quantity = '15.000',
  String? supplier = 'mohamed',
}) =>
    {
      'line_id': 'line-1',
      'purchase_id': 'purchase-1',
      'invoice_number': invoice,
      'status': 'received',
      'purchase_date': date,
      'received_at': date,
      'supplier_id': supplier == null ? null : 'supplier-1',
      'supplier_name': supplier,
      'supplier_archived': false,
      'variant_id': null,
      'product_unit': 'piece',
      'purchase_unit_name': null,
      'unit_multiplier': null,
      'quantity': quantity,
      'unit_cost': cost,
      'line_total': '2700.000',
      'base_qty_equivalent': quantity,
      'base_unit_cost': cost,
      'selling_price': null,
    };

/// The real 21001 values: catalog 250, latest received cost 180, so the
/// dialog must show 180 / 250 and a +70 (28.0%) gross margin.
Map<String, dynamic> _intel() => {
      'product_id': 'prod-21001',
      'product_unit': 'piece',
      'current_selling_price': '250.000',
      'latest': _historyEntry(),
      'items': [
        _historyEntry(),
        _historyEntry(
          invoice: 'PUR-20261130-220857-431-b619',
          date: '2026-11-30T22:08:57Z',
          cost: '190.000',
          quantity: '20.000',
          supplier: 'islem',
        ),
        _historyEntry(
          invoice: 'PUR-20261130-220754-670-b8bc',
          date: '2026-11-30T22:07:54Z',
          cost: '175.000',
          quantity: '12.000',
          supplier: null,
        ),
      ],
      'total': 3,
      'page': 1,
      'page_size': 25,
      'pages': 1,
    };

Map<String, dynamic> _product() => {
      'id': 'prod-21001',
      'name': '21001',
      'barcode': '655531',
      'sku': null,
      'unit': 'piece',
      'price': '250.000',
      'cost': '180.000',
      'avg_cost': '180.000',
      'quantity': '35.000',
      'low_stock_threshold': '5',
      'allow_negative_stock': false,
      'vat_rate': 0,
      'is_archived': false,
    };

void _stub(MockDio dio) {
  Response<dynamic> ok(String path, Object? data) => Response(
        requestOptions: RequestOptions(path: path),
        statusCode: 200,
        data: data,
      );
  when(() => dio.interceptors).thenReturn(Interceptors());
  when(() => dio.options).thenReturn(BaseOptions());
  when(() => dio.get(any(), queryParameters: any(named: 'queryParameters')))
      .thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String? ?? '';
    if (path.contains('/purchases/history')) return ok(path, _intel());
    if (path.contains('/products/search')) {
      return ok(path, {'items': [_product()], 'total': 1});
    }
    return ok(path, {'items': <dynamic>[], 'total': 0});
  });
  when(() => dio.get(any())).thenAnswer((invocation) async {
    final path = invocation.positionalArguments.first as String? ?? '';
    return ok(path, {'items': <dynamic>[], 'total': 0});
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    registerFallbackValue(<String, dynamic>{});
    await _loadFonts();
  });

  Future<void> capture(
    WidgetTester tester, {
    required Size size,
    required AppLocale locale,
    required TextDirection direction,
    required String name,
  }) async {
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final dio = MockDio();
    _stub(dio);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
          credentialStorageProvider.overrideWithValue(FakeCredentialStorage()),
          localeProvider
              .overrideWith((_) => LocaleNotifier()..setLocale(locale)),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Directionality(
            textDirection: direction,
            child: Scaffold(
              body: Builder(
                builder: (context) => Center(
                  child: ElevatedButton(
                    key: const Key('open'),
                    onPressed: () => showPurchaseLineDialog(context),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open')));
    await tester.pumpAndSettle();
    // The real flow: choose product 21001 in the picker.
    await tester.tap(find.byKey(const Key('purchase-line-pick-product')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const Key('purchase-product-option-prod-21001')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('purchase-line-qty')), '10');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('../build/screenshots/purchase_line_$name.png'),
    );
  }

  testWidgets('purchase line dialog 1280x720 en', (tester) async {
    await capture(
      tester,
      size: const Size(1280, 720),
      locale: AppLocale.en,
      direction: TextDirection.ltr,
      name: '1280x720',
    );
  });

  testWidgets('purchase line dialog 1920x1080 en', (tester) async {
    await capture(
      tester,
      size: const Size(1920, 1080),
      locale: AppLocale.en,
      direction: TextDirection.ltr,
      name: '1920x1080',
    );
  });

  testWidgets('purchase line dialog 1280x720 ar', (tester) async {
    await capture(
      tester,
      size: const Size(1280, 720),
      locale: AppLocale.ar,
      direction: TextDirection.rtl,
      name: '1280x720_ar',
    );
  });
}
