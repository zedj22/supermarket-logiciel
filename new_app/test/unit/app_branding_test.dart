// Product name — Klick POS.
//
// The display name is the product brand, so it is NOT translated: a store
// owner must recognise the same name on the window title, the installer,
// the shortcut, the receipt header and the About page whatever language
// the UI is in. These tests pin that, and prove the old supermarket
// wording is gone from the brand (the localized wordmark is `app_name`;
// the `MaterialApp` title uses `AppConstants.appName`).
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/constants.dart';
import 'package:supermarket_pos/core/strings.dart';

/// The product display name. One proper noun, the same in every locale.
const String _brand = 'Klick POS';

const List<String> _locales = <String>['ar', 'fr', 'en'];

/// Words that name a supermarket — none of them may survive in the brand.
const _supermarketWording = <String>[
  'سوبرماركت',
  'سوبر ماركت',
  'Supermarché',
  'supermarché',
  'Supermarket',
  'supermarket',
];

void main() {
  group('app_name', () {
    test('is the product brand in all three locales', () {
      for (final locale in _locales) {
        expect(
          AppStrings.t('app_name', locale),
          _brand,
          reason: 'wrong wordmark for $locale',
        );
      }
    });

    test('never names a supermarket in any locale', () {
      for (final locale in _locales) {
        final name = AppStrings.t('app_name', locale);
        for (final word in _supermarketWording) {
          expect(
            name.contains(word),
            isFalse,
            reason: '$locale wordmark still says "$word": $name',
          );
        }
      }
    });

    test('is one untranslated brand, not three different names', () {
      final names = _locales.map((l) => AppStrings.t('app_name', l)).toSet();
      expect(names, <String>{_brand});
    });

    test('is written in Latin script in every locale', () {
      final arabicScript = RegExp(r'[\u0600-\u06FF]');
      for (final locale in _locales) {
        final name = AppStrings.t('app_name', locale);
        expect(RegExp(r'[A-Za-z]').hasMatch(name), isTrue, reason: locale);
        expect(arabicScript.hasMatch(name), isFalse, reason: locale);
      }
    });
  });

  group('the Flutter-level app title', () {
    test('matches the brand', () {
      expect(AppConstants.appName, _brand);
      expect(AppConstants.appName, AppStrings.t('app_name', 'en'));
    });

    test('carries no supermarket wording', () {
      for (final word in _supermarketWording) {
        expect(AppConstants.appName.contains(word), isFalse);
      }
    });
  });

  group('the key is still resolvable everywhere', () {
    test('never falls back to the raw key', () {
      for (final locale in _locales) {
        expect(AppStrings.t('app_name', locale), isNot('app_name'));
      }
    });
  });
}
