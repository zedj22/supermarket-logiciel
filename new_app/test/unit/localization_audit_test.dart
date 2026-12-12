// Part 4/6 audit — source-level guarantees for user-facing text.
//
// These are deliberately whole-project scans (not a sample): every literal
// `AppStrings.t('key')` call in lib/ must resolve in ar, fr AND en, and no
// widget may print a raw exception object. They also pin the dialogs that
// implement the shared keyboard contract, so a refactor cannot silently
// drop Enter/Save from a form.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/strings.dart';

const List<String> _locales = ['ar', 'fr', 'en'];

/// Every `.dart` file under lib/, excluding generated output.
List<File> _libFiles() {
  final root = Directory('lib');
  expect(root.existsSync(), isTrue, reason: 'run from the package root');
  return root
      .listSync(recursive: true)
      .whereType<File>()
      .where((file) => file.path.endsWith('.dart'))
      .toList();
}

final RegExp _keyCall = RegExp(r"AppStrings\.t\('([a-z0-9_]+)'");

/// [source] with comments removed, so the scans below see CODE only.
///
/// A doc comment that merely names a symbol must not be held to the import
/// rules that apply to code (and must not satisfy them either). Whole-line
/// `//` / `///` comments and `/* … */` blocks are dropped, including code
/// that continues after a block comment on the same line. A trailing
/// comment on a code line is deliberately kept: that is stricter, never
/// looser — no real usage can hide behind it.
String _codeOnly(String source) {
  final out = StringBuffer();
  var inBlock = false;
  for (final line in source.split('\n')) {
    final trimmed = line.trimLeft();
    if (inBlock) {
      final end = trimmed.indexOf('*/');
      if (end < 0) continue;
      inBlock = false;
      final rest = trimmed.substring(end + 2).trim();
      if (rest.isNotEmpty) out.writeln(rest);
      continue;
    }
    if (trimmed.startsWith('/*')) {
      final end = trimmed.indexOf('*/', 2);
      if (end < 0) {
        inBlock = true;
        continue;
      }
      final rest = trimmed.substring(end + 2).trim();
      if (rest.isNotEmpty) out.writeln(rest);
      continue;
    }
    if (trimmed.startsWith('//')) continue;
    out.writeln(line);
  }
  return out.toString();
}

/// `Text('$e')` / `Text("$err")` / `Text(_error)` are fine; a raw exception
/// object is not.
final RegExp _rawExceptionText = RegExp(
  r'''Text\(\s*['"]\$(e|err|error|ex|exception)\b''',
);

final RegExp _toStringText = RegExp(r'Text\([^)]*\.toString\(\)');

void main() {
  group('localization coverage', () {
    test('every AppStrings key used in lib/ exists in ar, fr and en', () {
      final used = <String>{};
      for (final file in _libFiles()) {
        for (final match in _keyCall.allMatches(file.readAsStringSync())) {
          used.add(match.group(1)!);
        }
      }
      expect(used, isNotEmpty, reason: 'the scan found no keys at all');

      final missing = <String>[];
      for (final locale in _locales) {
        final map = AppStrings.translations[locale]!;
        for (final key in used) {
          if (!map.containsKey(key)) missing.add('$key@$locale');
        }
      }
      expect(
        missing,
        isEmpty,
        reason: 'keys rendered without a translation: $missing',
      );
    });

    test('no user-facing widget prints a raw exception object', () {
      final offenders = <String>[];
      for (final file in _libFiles()) {
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          if (_rawExceptionText.hasMatch(line) ||
              _toStringText.hasMatch(line)) {
            offenders.add('${file.path}:${i + 1}: ${line.trim()}');
          }
        }
      }
      expect(
        offenders,
        isEmpty,
        reason:
            'technical text must go to the log, never to the operator:\n'
            '${offenders.join('\n')}',
      );
    });

    test('error detail lines are sanitized before they are displayed', () {
      // Every dialog that renders a backend `detail` string passes it
      // through the shared sanitizer, so a raw code cannot reach the UI.
      const renderers = <String>[
        'lib/features/expenses/expense_form_dialog.dart',
        'lib/features/suppliers/supplier_form_dialog.dart',
        'lib/features/clients/customer_form_dialog.dart',
        'lib/features/purchases/purchase_form_dialog.dart',
        'lib/features/purchases/bulk_purchase_dialog.dart',
      ];
      for (final path in renderers) {
        final source = File(path).readAsStringSync();
        expect(
          source.contains('sanitizeErrorDetail'),
          isTrue,
          reason: '$path must sanitize the backend detail line',
        );
      }
    });
  });

  group('dialog keyboard contract', () {
    // The forms that own a primary action and a field body. Each one must
    // apply the shared scope; the scope is what gives Enter = Save and
    // keeps a child dialog from submitting its parent.
    const audited = <String>[
      'lib/features/products/product_form_dialog.dart',
      'lib/features/products/selling_unit_form_dialog.dart',
      'lib/features/products/purchase_unit_form_dialog.dart',
      'lib/features/products/variant_form_dialog.dart',
      'lib/features/products/quantity_dialog.dart',
      'lib/features/clients/customer_form_dialog.dart',
      'lib/features/suppliers/supplier_form_dialog.dart',
      'lib/features/expenses/expense_form_dialog.dart',
      'lib/features/expenses/expense_cancel_dialog.dart',
      'lib/features/packs/pack_form_dialog.dart',
      'lib/features/promotions/promotion_form_dialog.dart',
      'lib/features/purchases/purchase_form_dialog.dart',
      'lib/features/purchases/purchase_line_dialog.dart',
      'lib/features/purchases/purchase_history_dialog.dart',
      'lib/features/purchases/bulk_purchase_dialog.dart',
      'lib/features/facturation/invoice_form_dialog.dart',
      'lib/features/facturation/invoice_line_dialog.dart',
      'lib/features/invoice_clients/invoice_client_form_dialog.dart',
      'lib/features/pos/payment_dialog.dart',
      'lib/features/returns/return_create_dialog.dart',
      'lib/features/returns/return_void_dialog.dart',
      'lib/features/stock/adjust_dialog.dart',
    ];

    test('every primary-action form applies the shared Enter/Escape scope', () {
      final missing = <String>[];
      for (final path in audited) {
        final file = File(path);
        expect(file.existsSync(), isTrue, reason: 'missing $path');
        if (!file.readAsStringSync().contains('DialogKeyboardScope')) {
          missing.add(path);
        }
      }
      expect(
        missing,
        isEmpty,
        reason: 'dialogs without the keyboard contract: $missing',
      );
    });

    test('the scope is imported from the one shared module', () {
      // Code, not prose: a doc comment may name the scope without
      // importing it, and a comment can never stand in for the import.
      final files = _libFiles().where(
        (file) =>
            file.path.replaceAll('\\', '/') != 'lib/core/dialog_keyboard.dart' &&
            _codeOnly(file.readAsStringSync()).contains('DialogKeyboardScope'),
      );
      expect(files, isNotEmpty);
      for (final file in files) {
        expect(
          _codeOnly(
            file.readAsStringSync(),
          ).contains('core/dialog_keyboard.dart'),
          isTrue,
          reason: '${file.path} must import the shared contract',
        );
      }
    });
  });
}
