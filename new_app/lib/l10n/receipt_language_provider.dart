import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'locale_provider.dart';

class ReceiptLanguageNotifier extends StateNotifier<AppLocale> {
  static const prefsKey = 'receipt_language';

  final SharedPreferences? _prefs;

  ReceiptLanguageNotifier([SharedPreferences? prefs, AppLocale? fallback])
    : _prefs = prefs,
      super(_read(prefs) ?? _readUiLocale(prefs) ?? fallback ?? AppLocale.ar) {
    if (_read(prefs) == null) {
      _prefs?.setString(prefsKey, state.name);
    }
  }

  static AppLocale? _read(SharedPreferences? prefs) {
    return _fromStorage(prefs?.getString(prefsKey));
  }

  static AppLocale? _readUiLocale(SharedPreferences? prefs) {
    return _fromStorage(prefs?.getString(LocaleNotifier.prefsKey));
  }

  static AppLocale? _fromStorage(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    for (final value in AppLocale.values) {
      if (value.name == raw) return value;
    }
    return null;
  }

  void setLanguage(AppLocale value) {
    if (state == value) return;
    state = value;
    _prefs?.setString(prefsKey, value.name);
  }
}

final receiptLanguageProvider =
    StateNotifierProvider<ReceiptLanguageNotifier, AppLocale>((ref) {
      final fallback = ref.read(localeProvider).locale;
      return ReceiptLanguageNotifier(null, fallback);
    });
