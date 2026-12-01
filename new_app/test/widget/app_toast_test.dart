// Application-wide toast: four kinds, three locales, RTL, auto-dismiss,
// manual dismiss, de-duplication and visibility above a dialog.
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/toast/app_toast.dart';

Widget _app({
  required Widget child,
  Locale locale = const Locale('en'),
}) => MaterialApp(
  locale: locale,
  supportedLocales: const [Locale('ar'), Locale('fr'), Locale('en')],
  // The real app resolves RTL through these delegates; without them the
  // default widgets localizations are always LTR.
  localizationsDelegates: const [
    GlobalMaterialLocalizations.delegate,
    GlobalWidgetsLocalizations.delegate,
    GlobalCupertinoLocalizations.delegate,
  ],
  home: child,
);

Widget _trigger() => Scaffold(
  body: Builder(
    builder: (context) => Column(
      children: [
        TextButton(
          key: const Key('show-success'),
          onPressed: () => AppToast.success(context, 'Saved successfully'),
          child: const Text('success'),
        ),
        TextButton(
          key: const Key('show-error'),
          onPressed: () => AppToast.error(context, 'Failed to save'),
          child: const Text('error'),
        ),
        TextButton(
          key: const Key('show-warning'),
          onPressed: () => AppToast.warning(context, 'Check the quantity'),
          child: const Text('warning'),
        ),
        TextButton(
          key: const Key('show-info'),
          onPressed: () => AppToast.info(context, 'Nothing to print'),
          child: const Text('info'),
        ),
        TextButton(
          key: const Key('show-twice'),
          onPressed: () {
            AppToast.error(context, 'Duplicate message');
            AppToast.error(context, 'Duplicate message');
          },
          child: const Text('twice'),
        ),
        TextButton(
          key: const Key('show-stack'),
          onPressed: () {
            for (final message in ['one', 'two', 'three', 'four']) {
              AppToast.info(context, message);
            }
          },
          child: const Text('stack'),
        ),
        TextButton(
          key: const Key('show-arabic'),
          onPressed: () => AppToast.error(context, 'تعذر حفظ البيانات'),
          child: const Text('arabic'),
        ),
        TextButton(
          key: const Key('open-dialog'),
          onPressed: () => showDialog<void>(
            context: context,
            builder: (dialogContext) => AlertDialog(
              title: const Text('Confirm'),
              content: const Text('Dialog body'),
              actions: [
                TextButton(
                  key: const Key('dialog-toast'),
                  onPressed: () =>
                      AppToast.error(dialogContext, 'Failed inside dialog'),
                  child: const Text('toast'),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: const Text('close'),
                ),
              ],
            ),
          ),
          child: const Text('open'),
        ),
      ],
    ),
  ),
);

Future<void> _tap(WidgetTester tester, String key) async {
  await tester.tap(find.byKey(Key(key)));
  await tester.pump();
  await tester.pump(kToastAnimation);
}

/// Runs a toast test and always clears the service (and its dismiss timers)
/// inside the test body — a pending timer would fail the next invariant.
void toastTest(String description, Future<void> Function(WidgetTester) body) {
  testWidgets(description, (tester) async {
    try {
      await body(tester);
    } finally {
      AppToast.debugReset();
      await tester.pump();
    }
  });
}

void main() {
  toastTest('success / error / warning / info each render their message', (
    tester,
  ) async {
    await tester.pumpWidget(_app(child: _trigger()));

    for (final pair in <(String, String)>[
      ('show-success', 'Saved successfully'),
      ('show-error', 'Failed to save'),
      ('show-warning', 'Check the quantity'),
      ('show-info', 'Nothing to print'),
    ]) {
      AppToast.debugReset();
      await tester.pump();
      await _tap(tester, pair.$1);
      expect(find.text(pair.$2), findsOneWidget);
    }
  });

  toastTest('the card carries the semantic colour of its kind', (
    tester,
  ) async {
    await tester.pumpWidget(_app(child: _trigger()));
    await _tap(tester, 'show-error');

    final material = tester.widget<Material>(
      find
          .ancestor(
            of: find.text('Failed to save'),
            matching: find.byType(Material),
          )
          .first,
    );
    expect(material.color, toastBackground(ToastKind.error));
    expect(toastForeground(ToastKind.error), Colors.white);
  });

  toastTest('an identical message is never shown twice', (tester) async {
    await tester.pumpWidget(_app(child: _trigger()));
    await _tap(tester, 'show-twice');

    expect(find.text('Duplicate message'), findsOneWidget);
    expect(AppToast.debugVisibleCount, 1);
  });

  toastTest('at most three cards are visible; the oldest is dropped', (
    tester,
  ) async {
    await tester.pumpWidget(_app(child: _trigger()));
    await _tap(tester, 'show-stack');

    expect(AppToast.debugVisibleCount, 3);
    expect(find.text('one'), findsNothing);
    expect(find.text('four'), findsOneWidget);
  });

  toastTest('a toast dismisses itself after its lifetime', (tester) async {
    await tester.pumpWidget(_app(child: _trigger()));
    await _tap(tester, 'show-success');
    expect(find.text('Saved successfully'), findsOneWidget);

    await tester.pump(kToastShortDuration);
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Saved successfully'), findsNothing);
    expect(AppToast.debugVisibleCount, 0);
  });

  toastTest('an error stays longer than a success', (tester) async {
    expect(
      toastDurationFor(ToastKind.error, 'Failed'),
      greaterThan(toastDurationFor(ToastKind.success, 'Saved')),
    );
    // A long error is readable for longer, but never past the cap.
    expect(
      toastDurationFor(ToastKind.error, 'x' * 400),
      lessThanOrEqualTo(kToastMaxErrorDuration),
    );
  });

  toastTest('the close button dismisses the card immediately', (
    tester,
  ) async {
    await tester.pumpWidget(_app(child: _trigger()));
    await _tap(tester, 'show-warning');

    await tester.tap(find.byKey(const Key('app-toast-close')));
    await tester.pump();
    expect(find.text('Check the quantity'), findsNothing);
  });

  toastTest('Arabic toast keeps RTL inside the overlay', (tester) async {
    await tester.pumpWidget(
      _app(locale: const Locale('ar'), child: _trigger()),
    );
    await _tap(tester, 'show-arabic');

    final directionals = tester
        .widgetList<Directionality>(
          find.ancestor(
            of: find.text('تعذر حفظ البيانات'),
            matching: find.byType(Directionality),
          ),
        )
        .toList();
    // The card owns its own Directionality, so it stays mirrored even when
    // the route under it is LTR.
    expect(
      directionals.any((d) => d.textDirection == TextDirection.rtl),
      isTrue,
    );
  });

  toastTest('a toast is visible above an open dialog', (tester) async {
    await tester.pumpWidget(_app(child: _trigger()));
    await tester.tap(find.byKey(const Key('open-dialog')));
    await tester.pumpAndSettle();
    expect(find.text('Dialog body'), findsOneWidget);

    await tester.tap(find.byKey(const Key('dialog-toast')));
    await tester.pump();
    await tester.pump(kToastAnimation);

    expect(find.text('Failed inside dialog'), findsOneWidget);
    // The dialog is still open behind the notification.
    expect(find.text('Dialog body'), findsOneWidget);
  });

  toastTest('a localized message is what the four kinds carry', (
    tester,
  ) async {
    // The service itself is language-neutral: callers pass the string from
    // AppStrings. This asserts the contract that each call site keeps.
    const messages = <String>[
      'تعذر حفظ البيانات',
      'Échec de l\'enregistrement',
      'Failed to save',
    ];
    await tester.pumpWidget(_app(child: _trigger()));
    for (final message in messages) {
      AppToast.debugReset();
      await tester.pump();
      final context = tester.element(find.byKey(const Key('show-info')));
      AppToast.error(context, message);
      await tester.pump();
      await tester.pump(kToastAnimation);
      expect(find.text(message), findsOneWidget);
    }
  });
}
