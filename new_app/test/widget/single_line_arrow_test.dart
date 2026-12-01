// Arrow Up / Down in a SINGLE-LINE field must never reach Flutter's
// vertical caret movement.
//
// `VerticalCaretMovementRun.moveNext()` asserts `isValid` when the text
// layout was invalidated between two presses — the Arrow Down crash
// reported on the Purchases page (its search box) and in the purchase
// dialogs. A single line has no second line to move to, so the app
// swallows those keys: the dialogs route them to field navigation, the
// Purchases search box makes them a no-op. A multi-line editor keeps
// native caret movement.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/dialog_keyboard.dart';
import 'package:supermarket_pos/core/keyboard.dart';

KeyDownEvent _key(LogicalKeyboardKey key) => KeyDownEvent(
  physicalKey: PhysicalKeyboardKey.arrowDown,
  logicalKey: key,
  timeStamp: Duration.zero,
);

Widget _host(Widget child) => MaterialApp(home: Scaffold(body: child));

void main() {
  group('consumeSingleLineVerticalArrow', () {
    testWidgets('single-line field: Up/Down are consumed, Left is not', (
      tester,
    ) async {
      await tester.pumpWidget(_host(const TextField(autofocus: true)));
      await tester.pump();
      expect(singleLineTextHasFocus(), isTrue);

      expect(
        consumeSingleLineVerticalArrow(_key(LogicalKeyboardKey.arrowDown)),
        isTrue,
      );
      expect(
        consumeSingleLineVerticalArrow(_key(LogicalKeyboardKey.arrowUp)),
        isTrue,
      );
      // Horizontal caret movement is never touched.
      expect(
        consumeSingleLineVerticalArrow(_key(LogicalKeyboardKey.arrowLeft)),
        isFalse,
      );
    });

    testWidgets('multi-line field keeps native Up/Down', (tester) async {
      await tester.pumpWidget(
        _host(const TextField(autofocus: true, maxLines: 4)),
      );
      await tester.pump();
      expect(singleLineTextHasFocus(), isFalse);
      expect(
        consumeSingleLineVerticalArrow(_key(LogicalKeyboardKey.arrowDown)),
        isFalse,
      );
    });

    testWidgets('nothing focused: the key is left alone', (tester) async {
      await tester.pumpWidget(_host(const Text('no field')));
      expect(
        consumeSingleLineVerticalArrow(_key(LogicalKeyboardKey.arrowDown)),
        isFalse,
      );
    });
  });

  group('guarded single-line field', () {
    testWidgets(
      'repeated Arrow Down across a layout change neither throws nor edits',
      (tester) async {
        final controller = TextEditingController(text: '1000');
        final focus = FocusNode(debugLabel: 'amount');
        addTearDown(controller.dispose);
        addTearDown(focus.dispose);

        Widget build(double width) => _host(
          Center(
            child: SizedBox(
              width: width,
              child: SingleLineArrowGuard(
                child: TextField(
                  key: const Key('guarded'),
                  controller: controller,
                  focusNode: focus,
                  autofocus: true,
                ),
              ),
            ),
          ),
        );

        await tester.pumpWidget(build(200));
        await tester.pump();
        expect(focus.hasFocus, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        // A rebuild between two presses is exactly what invalidated the
        // framework's cached vertical caret run.
        await tester.pumpWidget(build(320));
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();

        expect(tester.takeException(), isNull);
        expect(focus.hasFocus, isTrue);
        expect(controller.text, '1000');
        expect(controller.selection, TextSelection.collapsed(offset: 4));
      },
    );

    testWidgets(
      'a dialog whose fields already declare an order still navigates',
      (tester) async {
        final first = FocusNode(debugLabel: 'first');
        final second = FocusNode(debugLabel: 'second');
        addTearDown(first.dispose);
        addTearDown(second.dispose);

        await tester.pumpWidget(
          _host(
            DialogKeyboardScope(
              onPrimaryAction: () {},
              order: <FocusNode>[first, second],
              child: Column(
                children: [
                  TextField(
                    key: const Key('first'),
                    focusNode: first,
                    autofocus: true,
                  ),
                  TextField(key: const Key('second'), focusNode: second),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        expect(first.hasFocus, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expect(second.hasFocus, isTrue);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
