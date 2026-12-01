// LIVE, API-BACKED verification of the Add Purchase Line dialog.
//
// Unlike purchase_line_intel_test.dart this test uses NO mocks: it talks to
// a running backend over HTTP and drives the real product picker, so the
// whole chain (route -> service -> schema -> JSON -> model -> controllers ->
// widgets) is exercised on real data.
//
// Opt-in, because the default suite must run without a server:
//
//   PURCHASE_INTEL_API=http://127.0.0.1:8010 \
//   PURCHASE_INTEL_TOKEN=<jwt> \
//   PURCHASE_INTEL_PRODUCT=21001 \
//   flutter test test/widget/purchase_line_live_api_test.dart
//
// It verifies the exact reported scenario: product 21001 has a received
// purchase at 180.000 and a catalog price of 250.000, so the dialog must
// prefill 180 / 250 and show a +70 margin of 28.0%.
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/features/auth/auth_provider.dart';
import 'package:supermarket_pos/features/auth/credential_storage.dart';
import 'package:supermarket_pos/features/purchases/purchase_line_dialog.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/network/api_client.dart';

class _LiveCredentialStorage extends SecureCredentialStorage {
  _LiveCredentialStorage(this.token);

  final String token;

  @override
  Future<bool> hasToken() async => true;

  @override
  Future<String?> readToken() async => token;

  @override
  Future<String?> readUserId() async => null;

  @override
  Future<String?> readUserName() async => null;

  @override
  Future<List<String>> readUserRoles() async => const ['admin'];

  @override
  Future<List<String>> readUserPermissions() async => const [];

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
  Future<void> clearAll() async {}
}

/// Lets real IO happen, then pumps frames (never `pumpAndSettle`, which
/// cannot settle while a progress indicator animates).
Future<void> _settle(WidgetTester tester, {int rounds = 12}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 120)),
    );
    await tester.pump(const Duration(milliseconds: 120));
  }
}

String _field(WidgetTester tester, String key) =>
    tester.widget<TextField>(find.byKey(Key(key))).controller!.text;

String _infoValue(WidgetTester tester, String key) {
  final texts = tester
      .widgetList<Text>(
        find.descendant(of: find.byKey(Key(key)), matching: find.byType(Text)),
      )
      .toList();
  return (texts.last.data ?? '').replaceAll(RegExp(r'[\u2066-\u2069]'), '');
}

void main() {
  final base = Platform.environment['PURCHASE_INTEL_API'];
  final token = Platform.environment['PURCHASE_INTEL_TOKEN'];
  final barcode = Platform.environment['PURCHASE_INTEL_PRODUCT'] ?? '21001';

  testWidgets(
    'LIVE: selecting product $barcode fills 180 / 250 and shows +70 (28%)',
    (tester) async {
      if (base == null || token == null) {
        markTestSkipped(
          'Set PURCHASE_INTEL_API and PURCHASE_INTEL_TOKEN to run this '
          'test against a live backend.',
        );
        return;
      }

      // flutter_test replaces HttpClient with a stub that answers 400 to
      // everything; a LIVE test needs the real one.
      HttpOverrides.global = null;

      final dio = Dio(
        BaseOptions(
          baseUrl: base,
          connectTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 20),
          // This client talks to the API directly (ApiClient's own auth
          // interceptor is not part of this constructor).
          headers: {'Authorization': 'Bearer $token'},
        ),
      );

      // Resolve the product id through the same search route the picker uses.
      String? productId;
      await tester.runAsync(() async {
        final response = await dio.get<dynamic>(
          '/api/v1/products/search',
          queryParameters: {'q': barcode, 'limit': 10},
          options: Options(headers: {'Authorization': 'Bearer $token'}),
        );
        final items =
            (response.data as Map<String, dynamic>)['items'] as List<dynamic>;
        productId = (items.first as Map<String, dynamic>)['id'] as String;
      });
      expect(productId, isNotNull, reason: 'product $barcode must exist');

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            apiClientProvider.overrideWithValue(ApiClient(dio: dio)),
            credentialStorageProvider
                .overrideWithValue(_LiveCredentialStorage(token)),
            localeProvider
                .overrideWith((_) => LocaleNotifier()..setLocale(AppLocale.en)),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  key: const Key('open'),
                  onPressed: () => showPurchaseLineDialog(context),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('open')));
      await _settle(tester);

      // Product picker → search by barcode → choose the real row.
      await tester.tap(find.byKey(const Key('purchase-line-pick-product')));
      await _settle(tester);
      await tester.enterText(
        find.byKey(const Key('purchase-product-picker-search')),
        barcode,
      );
      await _settle(tester, rounds: 40);
      final option = find.byKey(Key('purchase-product-option-$productId'));
      if (option.evaluate().isEmpty) {
        // ignore: avoid_print
        print('PICKER_DEBUG: open=${find.byKey(const Key('purchase-product-picker')).evaluate().length} '
            'loading=${find.byType(CircularProgressIndicator).evaluate().length} '
            'texts=${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).take(12).toList()}');
      }
      await tester.tap(option);
      await _settle(tester, rounds: 20);

      final currency = AppStrings.t('currency', 'en');
      final unit = AppStrings.unitLabel('piece', 'en');

      // The two editable fields really hold the real server values.
      expect(_field(tester, 'purchase-line-cost'), '180');
      expect(_field(tester, 'purchase-line-selling-price'), '250');

      // Latest purchase context.
      expect(_infoValue(tester, 'purchase-line-last-cost'),
          contains('180'));
      expect(find.byKey(const Key('purchase-line-last-invoice')),
          findsOneWidget);
      expect(find.byKey(const Key('purchase-line-last-date')), findsOneWidget);
      expect(_infoValue(tester, 'purchase-line-current-price'),
          '250 $currency');

      // Live profitability.
      expect(_infoValue(tester, 'purchase-line-profit'),
          '+70 $currency / $unit');
      expect(_infoValue(tester, 'purchase-line-margin'), '28.0%');

      // History opens read-only on top of the form.
      final historyButton = find.byKey(const Key('purchase-line-history'));
      await tester.ensureVisible(historyButton);
      await tester.pump();
      await tester.tap(historyButton);
      await _settle(tester, rounds: 20);
      expect(find.byKey(const Key('purchase-history-dialog')), findsOneWidget);
      expect(find.byKey(const Key('purchase-history-table')), findsOneWidget);

      await tester.tap(find.byKey(const Key('purchase-history-close')));
      await _settle(tester);
      expect(find.byKey(const Key('purchase-line-dialog')), findsOneWidget);
    },
  );
}
