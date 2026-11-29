import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supermarket_pos/features/facturation/facturation_providers.dart';
import 'package:supermarket_pos/l10n/locale_provider.dart';
import 'package:supermarket_pos/l10n/receipt_language_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('ReceiptLanguageNotifier', () {
    test('uses the current UI locale on first run and persists it', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        LocaleNotifier.prefsKey: AppLocale.fr.name,
      });
      final prefs = await SharedPreferences.getInstance();

      final notifier = ReceiptLanguageNotifier(prefs);

      expect(notifier.state, AppLocale.fr);
      expect(
        prefs.getString(ReceiptLanguageNotifier.prefsKey),
        AppLocale.fr.name,
      );
    });

    test('uses the fallback when no stored value exists', () {
      final notifier = ReceiptLanguageNotifier(null, AppLocale.en);
      expect(notifier.state, AppLocale.en);
    });

    test('defaults to Arabic without storage or fallback', () {
      final notifier = ReceiptLanguageNotifier();
      expect(notifier.state, AppLocale.ar);
    });

    test('stored receipt language wins over the UI locale', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        LocaleNotifier.prefsKey: AppLocale.ar.name,
        ReceiptLanguageNotifier.prefsKey: AppLocale.en.name,
      });
      final prefs = await SharedPreferences.getInstance();

      final notifier = ReceiptLanguageNotifier(prefs);

      expect(notifier.state, AppLocale.en);
    });

    test('invalid stored values fall back to the UI locale', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        LocaleNotifier.prefsKey: AppLocale.fr.name,
        ReceiptLanguageNotifier.prefsKey: 'de',
      });
      final prefs = await SharedPreferences.getInstance();

      final notifier = ReceiptLanguageNotifier(prefs);

      expect(notifier.state, AppLocale.fr);
      expect(
        prefs.getString(ReceiptLanguageNotifier.prefsKey),
        AppLocale.fr.name,
      );
    });

    test('setLanguage persists the selection across instances', () async {
      final prefs = await SharedPreferences.getInstance();
      final notifier = ReceiptLanguageNotifier(prefs, AppLocale.ar);

      notifier.setLanguage(AppLocale.en);

      expect(notifier.state, AppLocale.en);
      expect(
        prefs.getString(ReceiptLanguageNotifier.prefsKey),
        AppLocale.en.name,
      );
      expect(ReceiptLanguageNotifier(prefs).state, AppLocale.en);
    });
  });

  group('receiptLanguageProvider', () {
    test('defaults to the current UI locale', () {
      final container = ProviderContainer(
        overrides: [
          localeProvider.overrideWith(
            (ref) => LocaleNotifier()..setLocale(AppLocale.en),
          ),
        ],
      );
      addTearDown(container.dispose);

      expect(container.read(receiptLanguageProvider), AppLocale.en);
    });

    test('stays independent when the UI locale changes', () {
      final container = ProviderContainer(
        overrides: [
          localeProvider.overrideWith(
            (ref) => LocaleNotifier()..setLocale(AppLocale.ar),
          ),
        ],
      );
      addTearDown(container.dispose);

      container
          .read(receiptLanguageProvider.notifier)
          .setLanguage(AppLocale.fr);
      container.read(localeProvider.notifier).setLocale(AppLocale.en);

      expect(container.read(receiptLanguageProvider), AppLocale.fr);
    });

    test('drives the invoice PDF language', () {
      final container = ProviderContainer(
        overrides: [
          localeProvider.overrideWith(
            (ref) => LocaleNotifier()..setLocale(AppLocale.ar),
          ),
        ],
      );
      addTearDown(container.dispose);

      expect(container.read(effectiveInvoiceLanguageProvider), 'ar');

      container
          .read(receiptLanguageProvider.notifier)
          .setLanguage(AppLocale.en);

      expect(container.read(effectiveInvoiceLanguageProvider), 'en');
    });
  });
}
