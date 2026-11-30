// Tests for the shared responsive layout components
// (lib/core/responsive/responsive.dart).
//
// These are the rules the screens and every dialog share, so they are
// verified once here at the four acceptance resolutions instead of being
// re-derived per screen:
//
//   * the dialog body box never exceeds the window it opens in, and keeps
//     its designed width/height on a window that can afford it;
//   * a long dialog body scrolls instead of clipping or pushing the action
//     bar out of the window;
//   * a form row is two columns on a wide dialog and one column when the
//     dialog (or the window) is narrow.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/responsive/responsive.dart';

const _targets = <String, Size>{
  '1280x720': Size(1280, 720),
  '1366x768': Size(1366, 768),
  '1600x900': Size(1600, 900),
  '1920x1080': Size(1920, 1080),
};

Future<void> _setSize(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final target in _targets.entries) {
    testWidgets('dialog body fits the window at ${target.key}', (tester) async {
      addTearDown(tester.view.reset);
      await _setSize(tester, target.value);

      late Size computed;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              computed = responsiveDialogSize(
                context,
                maxWidth: 760,
                preferredHeight: 560,
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      // The design size is kept whenever the window can afford it.
      expect(computed.width, 760);
      expect(computed.height, 560);

      // And it is always inside the client area with the dialog insets.
      expect(computed.width + AppBreakpoints.dialogInset * 2,
          lessThanOrEqualTo(target.value.width));
      expect(computed.height, lessThanOrEqualTo(target.value.height));
    });
  }

  testWidgets('a 760x560 body is clamped on a small window', (tester) async {
    addTearDown(tester.view.reset);
    await _setSize(tester, const Size(800, 600));

    late Size computed;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            computed = responsiveDialogSize(
              context,
              maxWidth: 760,
              preferredHeight: 560,
            );
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    expect(computed.width, lessThan(760));
    expect(computed.height, lessThan(560));
    // Never degenerate: a dialog keeps a usable minimum.
    expect(computed.width, greaterThanOrEqualTo(240));
    expect(computed.height, greaterThanOrEqualTo(200));
  });

  testWidgets('a tall form scrolls instead of clipping the action bar',
      (tester) async {
    addTearDown(tester.view.reset);
    await _setSize(tester, const Size(1280, 720));

    final controller = ScrollController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: AlertDialog(
                title: const Text('Long form'),
                content: ResponsiveDialogBody(
                  maxWidth: 560,
                  child: SizedBox(
                    height: 1200,
                    child: SingleChildScrollView(
                      controller: controller,
                      child: Column(
                        children: [
                          for (var i = 0; i < 60; i++)
                            SizedBox(height: 20, child: Text('field $i')),
                        ],
                      ),
                    ),
                  ),
                ),
                actions: [
                  TextButton(onPressed: () {}, child: const Text('Save')),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    expect(tester.takeException(), isNull);

    // The dialog and its action bar stay inside the 1280x720 window.
    final dialog = tester.getRect(find.byType(AlertDialog));
    expect(dialog.top, greaterThanOrEqualTo(0));
    expect(dialog.bottom, lessThanOrEqualTo(720));
    final save = tester.getRect(find.text('Save'));
    expect(save.bottom, lessThanOrEqualTo(720));

    // The body itself is the scrollable that reaches the hidden fields.
    expect(controller.position.maxScrollExtent, greaterThan(0));
    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('a form row is two columns wide and one column narrow',
      (tester) async {
    addTearDown(tester.view.reset);
    await _setSize(tester, const Size(1280, 720));

    Widget formRow() => MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 560,
                child: ResponsiveFormRow(
                  children: const [
                    TextField(key: Key('left-field')),
                    TextField(key: Key('right-field')),
                  ],
                ),
              ),
            ),
          ),
        );

    await tester.pumpWidget(formRow());
    final leftWide = tester.getRect(find.byKey(const Key('left-field')));
    final rightWide = tester.getRect(find.byKey(const Key('right-field')));
    expect(leftWide.top, rightWide.top, reason: 'two columns share a line');
    expect(leftWide.right, lessThanOrEqualTo(rightWide.left));

    // Same widget, narrow container: the fields stack and keep full width.
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 380,
              child: ResponsiveFormRow(
                children: const [
                  TextField(key: Key('left-field')),
                  TextField(key: Key('right-field')),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    final leftNarrow = tester.getRect(find.byKey(const Key('left-field')));
    final rightNarrow = tester.getRect(find.byKey(const Key('right-field')));
    expect(rightNarrow.top, greaterThan(leftNarrow.top),
        reason: 'the fields stack on a narrow dialog');
    expect(leftNarrow.width, rightNarrow.width);
    expect(tester.takeException(), isNull);
  });
}
