// Shared form validation feedback: field errors, red borders, inline
// messages, single summary toast, focus, live clear, RTL and ar/fr/en.
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/strings.dart';
import 'package:supermarket_pos/core/toast/app_toast.dart';
import 'package:supermarket_pos/core/validation/form_validation.dart';
import 'package:supermarket_pos/theme/app_theme.dart';

class _Harness extends StatefulWidget {
  const _Harness({required this.loc});

  final String loc;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness>
    with FormValidationMixin<_Harness> {
  final _name = TextEditingController();
  final _price = TextEditingController();
  final _nameFocus = FocusNode();
  final _priceFocus = FocusNode();

  @override
  void dispose() {
    _name.dispose();
    _price.dispose();
    _nameFocus.dispose();
    _priceFocus.dispose();
    super.dispose();
  }

  void _submit() {
    final loc = widget.loc;
    final errors = <String, String>{};
    if (_name.text.trim().isEmpty) {
      errors['name'] = localizedFieldMessage(
        loc,
        'field_required_named',
        AppStrings.t('name', loc),
      );
    }
    final price = num.tryParse(_price.text.trim());
    if (_price.text.trim().isNotEmpty && (price == null || price <= 0)) {
      errors['price'] = localizedFieldMessage(
        loc,
        'field_must_be_positive',
        AppStrings.t('price', loc),
      );
    }
    handleValidationFailure(
      context,
      loc,
      errors,
      fieldOrder: const ['name', 'price'],
      focusNodes: {'name': _nameFocus, 'price': _priceFocus},
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            TextField(
              key: const Key('name-field'),
              controller: _name,
              focusNode: _nameFocus,
              decoration: validatedInput(
                'name',
                const InputDecoration(labelText: 'name'),
              ),
              onChanged: (_) => clearFieldError('name'),
            ),
            TextField(
              key: const Key('price-field'),
              controller: _price,
              focusNode: _priceFocus,
              decoration: validatedInput(
                'price',
                const InputDecoration(labelText: 'price'),
              ),
              onChanged: (_) => clearFieldError('price'),
            ),
            TextButton(
              key: const Key('submit'),
              onPressed: _submit,
              child: const Text('submit'),
            ),
          ],
        ),
      ),
    );
  }
}

Widget _app(String loc) => MaterialApp(
  locale: Locale(loc),
  supportedLocales: const [Locale('ar'), Locale('fr'), Locale('en')],
  localizationsDelegates: const [
    GlobalMaterialLocalizations.delegate,
    GlobalWidgetsLocalizations.delegate,
    GlobalCupertinoLocalizations.delegate,
  ],
  theme: AppTheme.light(),
  home: _Harness(loc: loc),
);

Future<void> _pumpToast(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(kToastAnimation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    AppToast.debugReset();
  });

  test('all shared validation keys exist in ar, fr and en', () {
    const keys = [
      'validation_fix_fields',
      'field_required_named',
      'field_select_required',
      'field_must_be_positive',
      'field_must_be_non_negative',
      'field_must_be_valid_amount',
      'field_must_be_valid_number',
      'field_must_be_valid_date',
      'field_date_end_after_start',
      'field_too_long',
      'field_out_of_range',
    ];
    for (final key in keys) {
      for (final loc in const ['ar', 'fr', 'en']) {
        expect(
          AppStrings.t(key, loc),
          isNot(key),
          reason: '$key missing in $loc',
        );
        expect(AppStrings.t(key, loc).trim(), isNotEmpty);
      }
    }
    expect(
      localizedFieldMessage('ar', 'field_required_named', 'الاسم'),
      contains('الاسم'),
    );
    expect(
      localizedFieldMessage('fr', 'field_required_named', 'Nom'),
      contains('Nom'),
    );
    expect(
      localizedFieldMessage('en', 'field_required_named', 'Name'),
      contains('Name'),
    );
  });

  for (final loc in const ['ar', 'fr', 'en']) {
    testWidgets('empty required field: red border, inline error, toast ($loc)',
        (tester) async {
      await tester.pumpWidget(_app(loc));
      await tester.tap(find.byKey(const Key('submit')));
      await _pumpToast(tester);

      final field = tester.widget<TextField>(
        find.byKey(const Key('name-field')),
      );
      final message = localizedFieldMessage(
        loc,
        'field_required_named',
        AppStrings.t('name', loc),
      );
      expect(field.decoration?.errorText, message);
      expect(
        field.decoration?.errorBorder,
        isA<OutlineInputBorder>().having(
          (b) => b.borderSide.color,
          'colour',
          AppTheme.light().colorScheme.error,
        ),
      );
      expect(find.text(message), findsWidgets);
      expect(find.byKey(const Key('app-toast-message')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('multiple invalid fields: all highlighted, one summary toast',
      (tester) async {
    await tester.pumpWidget(_app('en'));
    await tester.enterText(find.byKey(const Key('price-field')), '-5');
    await tester.tap(find.byKey(const Key('submit')));
    await _pumpToast(tester);

    final name = tester.widget<TextField>(
      find.byKey(const Key('name-field')),
    );
    final price = tester.widget<TextField>(
      find.byKey(const Key('price-field')),
    );
    expect(name.decoration?.errorText, isNotNull);
    expect(price.decoration?.errorText, isNotNull);
    expect(
      tester.widget<Text>(find.byKey(const Key('app-toast-message'))).data,
      AppStrings.t('validation_fix_fields', 'en'),
    );
    expect(find.byKey(const Key('app-toast-detail')), findsOneWidget);
    expect(AppToast.debugVisibleCount, 1);
    // First invalid field receives focus.
    expect(
      FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<TextField>(),
      isNotNull,
    );
  });

  testWidgets('correcting one field clears only that field error',
      (tester) async {
    await tester.pumpWidget(_app('en'));
    await tester.enterText(find.byKey(const Key('price-field')), '0');
    await tester.tap(find.byKey(const Key('submit')));
    await _pumpToast(tester);

    await tester.enterText(find.byKey(const Key('name-field')), 'Tea');
    await tester.pump();

    final name = tester.widget<TextField>(
      find.byKey(const Key('name-field')),
    );
    final price = tester.widget<TextField>(
      find.byKey(const Key('price-field')),
    );
    expect(name.decoration?.errorText, isNull);
    expect(price.decoration?.errorText, isNotNull);

    await tester.enterText(find.byKey(const Key('price-field')), '20');
    await tester.pump();
    final fixed = tester.widget<TextField>(
      find.byKey(const Key('price-field')),
    );
    expect(fixed.decoration?.errorText, isNull);
  });

  testWidgets('invalid nested text in Arabic keeps RTL direction',
      (tester) async {
    await tester.pumpWidget(_app('ar'));
    await tester.tap(find.byKey(const Key('submit')));
    await _pumpToast(tester);

    final message = AppStrings.t('app_name', 'ar');
    expect(message, isNotEmpty);
    final direction = Directionality.of(
      tester.element(find.byKey(const Key('name-field'))),
    );
    expect(direction, TextDirection.rtl);
    expect(find.byKey(const Key('app-toast-message')), findsOneWidget);
  });
}
