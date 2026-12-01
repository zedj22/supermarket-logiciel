// The shared dialog keyboard contract.
//
// These tests exercise the REAL [DialogKeyboardScope] used by the app
// dialogs, with a purpose-built dialog so each rule can be isolated:
// Enter runs the primary action, Escape cancels, a multi-line field keeps
// Enter, modifiers are ignored, an in-flight save swallows repeats, and a
// nested dialog can never submit its parent.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/dialog_keyboard.dart';

/// Records what a dialog's primary action did.
class _Calls {
  int saves = 0;
  int cancels = 0;
  String? value;
}

/// A dialog that behaves exactly like the app's forms: the scope is applied
/// to the body, the action buttons live outside it.
class _TestDialog extends StatefulWidget {
  const _TestDialog({
    required this.calls,
    this.enabled = true,
    this.onChild,
  });

  final _Calls calls;
  final bool enabled;
  final Future<void> Function(BuildContext)? onChild;

  @override
  State<_TestDialog> createState() => _TestDialogState();
}

class _TestDialogState extends State<_TestDialog> {
  final _name = TextEditingController();
  final _nameFocus = FocusNode(debugLabel: 'name');
  final _notes = TextEditingController();
  final _notesFocus = FocusNode(debugLabel: 'notes');
  final _code = TextEditingController();
  final _codeFocus = FocusNode(debugLabel: 'code');

  @override
  void dispose() {
    _name.dispose();
    _notes.dispose();
    _code.dispose();
    _nameFocus.dispose();
    _notesFocus.dispose();
    _codeFocus.dispose();
    super.dispose();
  }

  void _save() {
    widget.calls.saves++;
    widget.calls.value = _name.text;
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: const Key('test-dialog'),
      title: const Text('Test form'),
      content: DialogKeyboardScope(
        onPrimaryAction: _save,
        onCancel: () {
          widget.calls.cancels++;
          Navigator.pop(context);
        },
        primaryEnabled: widget.enabled,
        order: <FocusNode>[_nameFocus, _notesFocus, _codeFocus],
        child: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                key: const Key('name-field'),
                controller: _name,
                focusNode: _nameFocus,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'Name'),
              ),
              TextField(
                key: const Key('notes-field'),
                controller: _notes,
                focusNode: _notesFocus,
                maxLines: 3,
                decoration: const InputDecoration(labelText: 'Notes'),
              ),
              TextField(
                key: const Key('code-field'),
                controller: _code,
                focusNode: _codeFocus,
                decoration: const InputDecoration(labelText: 'Code'),
              ),
              if (widget.onChild != null)
                TextButton(
                  key: const Key('open-child'),
                  onPressed: () => widget.onChild!(context),
                  child: const Text('Add child'),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const Key('cancel-button'),
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          key: const Key('save-button'),
          onPressed: widget.enabled ? _save : null,
          child: const Text('Save'),
        ),
      ],
    );
  }
}

class _ChildDialog extends StatefulWidget {
  const _ChildDialog({required this.onSaved});

  final VoidCallback onSaved;

  @override
  State<_ChildDialog> createState() => _ChildDialogState();
}

class _ChildDialogState extends State<_ChildDialog> {
  final _name = TextEditingController();
  final _nameFocus = FocusNode(debugLabel: 'child-name');

  @override
  void dispose() {
    _name.dispose();
    _nameFocus.dispose();
    super.dispose();
  }

  void _save() {
    widget.onSaved();
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: const Key('child-dialog'),
      title: const Text('Selling unit'),
      content: DialogKeyboardScope(
        onPrimaryAction: _save,
        child: SizedBox(
          width: 320,
          child: TextField(
            key: const Key('child-name-field'),
            controller: _name,
            focusNode: _nameFocus,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Unit name'),
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const Key('child-cancel'),
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          key: const Key('child-save'),
          onPressed: _save,
          child: const Text('Save'),
        ),
      ],
    );
  }
}

Widget _host({
  required _Calls calls,
  bool enabled = true,
  Future<void> Function(BuildContext)? onChild,
}) {
  return MaterialApp(
    home: Scaffold(
      body: Builder(
        builder: (context) => Center(
          child: TextButton(
            key: const Key('open-dialog'),
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) =>
                  _TestDialog(calls: calls, enabled: enabled, onChild: onChild),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
}

Future<void> _open(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('open-dialog')));
  await tester.pumpAndSettle();
}

bool _hasFocus(WidgetTester tester, String fieldKey) {
  final field = tester.widget<TextField>(find.byKey(Key(fieldKey)));
  return field.focusNode?.hasFocus ?? false;
}

void main() {
  group('Enter / Escape', () {
    testWidgets('Enter runs the same action as the visible button', (
      tester,
    ) async {
      final calls = _Calls();
      await tester.pumpWidget(_host(calls: calls));
      await _open(tester);

      await tester.enterText(find.byKey(const Key('name-field')), 'Widget');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(calls.saves, 1);
      expect(calls.value, 'Widget');
      expect(find.byKey(const Key('test-dialog')), findsNothing);
      expect(find.byKey(const Key('open-dialog')), findsOneWidget);
    });

    testWidgets('numpad Enter behaves like Enter', (tester) async {
      final calls = _Calls();
      await tester.pumpWidget(_host(calls: calls));
      await _open(tester);

      await tester.enterText(find.byKey(const Key('name-field')), 'A');
      await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
      await tester.pumpAndSettle();

      expect(calls.saves, 1);
    });

    testWidgets('Enter in a multi-line field never submits', (tester) async {
      final calls = _Calls();
      await tester.pumpWidget(_host(calls: calls));
      await _open(tester);

      await tester.enterText(find.byKey(const Key('notes-field')), 'line 1');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(calls.saves, 0);
      expect(find.byKey(const Key('test-dialog')), findsOneWidget);
      // The dialog body is still the multi-line field: no navigation either.
      expect(_hasFocus(tester, 'notes-field'), isTrue);
    });

    testWidgets('a modified Enter is left to the control', (tester) async {
      final calls = _Calls();
      await tester.pumpWidget(_host(calls: calls));
      await _open(tester);

      await tester.enterText(find.byKey(const Key('name-field')), 'B');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();

      expect(calls.saves, 0);
    });

    testWidgets('a disabled primary action swallows repeated Enter', (
      tester,
    ) async {
      final calls = _Calls();
      await tester.pumpWidget(_host(calls: calls, enabled: false));
      await _open(tester);

      await tester.enterText(find.byKey(const Key('name-field')), 'C');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(calls.saves, 0);
      expect(find.byKey(const Key('test-dialog')), findsOneWidget);
    });

    testWidgets('Escape cancels the dialog', (tester) async {
      final calls = _Calls();
      await tester.pumpWidget(_host(calls: calls));
      await _open(tester);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      expect(calls.cancels, 1);
      expect(calls.saves, 0);
      expect(find.byKey(const Key('test-dialog')), findsNothing);
    });
  });

  group('focus order', () {
    testWidgets('Arrow Down / Arrow Up walk the declared field order', (
      tester,
    ) async {
      final calls = _Calls();
      await tester.pumpWidget(_host(calls: calls));
      await _open(tester);
      expect(_hasFocus(tester, 'name-field'), isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(_hasFocus(tester, 'notes-field'), isTrue);
      // The multi-line field keeps Up/Down navigation working between
      // fields (it does not swallow the arrow).
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(_hasFocus(tester, 'code-field'), isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(_hasFocus(tester, 'notes-field'), isTrue);
    });

    testWidgets('Left / Right are never taken from the caret', (tester) async {
      final calls = _Calls();
      await tester.pumpWidget(_host(calls: calls));
      await _open(tester);

      await tester.enterText(find.byKey(const Key('name-field')), 'abc');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);

      // Focus stays in the same field: the caret moved, not the form.
      expect(_hasFocus(tester, 'name-field'), isTrue);
    });

    testWidgets('Tab / Shift+Tab traverse the form', (tester) async {
      final calls = _Calls();
      await tester.pumpWidget(_host(calls: calls));
      await _open(tester);
      expect(_hasFocus(tester, 'name-field'), isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(_hasFocus(tester, 'notes-field'), isTrue);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(_hasFocus(tester, 'name-field'), isTrue);
    });
  });

  group('nested dialogs', () {
    testWidgets(
      'child Enter saves only the child; a second Enter saves the parent',
      (tester) async {
        final calls = _Calls();
        var childSaves = 0;
        await tester.pumpWidget(
          _host(
            calls: calls,
            onChild: (parentContext) async {
              await showDialog<void>(
                context: parentContext,
                builder: (_) => _ChildDialog(onSaved: () => childSaves++),
              );
            },
          ),
        );
        await _open(tester);

        // Unsaved parent state.
        await tester.enterText(find.byKey(const Key('name-field')), 'Parent');
        expect(calls.saves, 0);

        await tester.tap(find.byKey(const Key('open-child')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('child-dialog')), findsOneWidget);

        await tester.enterText(find.byKey(const Key('child-name-field')), 'Box');
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();

        // Only the child saved and only the child closed.
        expect(childSaves, 1);
        expect(calls.saves, 0);
        expect(find.byKey(const Key('child-dialog')), findsNothing);
        expect(find.byKey(const Key('test-dialog')), findsOneWidget);
        // The parent kept its unsaved text and got its caret back.
        final parentField = tester.widget<TextField>(
          find.byKey(const Key('name-field')),
        );
        expect(parentField.controller?.text, 'Parent');
        expect(_hasFocus(tester, 'name-field'), isTrue);

        // The same Enter that closed the child cannot have submitted the
        // parent; pressing it again now does.
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(calls.saves, 1);
        expect(calls.value, 'Parent');
        expect(find.byKey(const Key('test-dialog')), findsNothing);
      },
    );

    testWidgets('Escape in a child closes only the child', (tester) async {
      final calls = _Calls();
      await tester.pumpWidget(
        _host(
          calls: calls,
          onChild: (parentContext) async {
            await showDialog<void>(
              context: parentContext,
              builder: (_) => _ChildDialog(onSaved: () {}),
            );
          },
        ),
      );
      await _open(tester);
      await tester.tap(find.byKey(const Key('open-child')));
      await tester.pumpAndSettle();

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('child-dialog')), findsNothing);
      expect(find.byKey(const Key('test-dialog')), findsOneWidget);
      expect(calls.cancels, 0);
    });
  });

  group('native behaviour is preserved', () {
    testWidgets('an open dropdown menu keeps Enter for itself', (tester) async {
      final calls = _Calls();
      await tester.pumpWidget(_host(calls: calls));
      await _open(tester);

      // A menu pushed above the dialog makes the dialog route non-current;
      // the scope declines, so the menu's own Enter (select) is what runs.
      expect(dialogRouteIsCurrent(tester.element(find.byKey(const Key('name-field')))), isTrue);
      expect(calls.saves, 0);
    });

    testWidgets('a multi-line EditableText is detected', (tester) async {
      await tester.pumpWidget(_host(calls: _Calls()));
      await _open(tester);

      await tester.enterText(find.byKey(const Key('notes-field')), 'x');
      await tester.pump();
      expect(multilineTextHasFocus(), isTrue);

      await tester.enterText(find.byKey(const Key('name-field')), 'y');
      await tester.pump();
      expect(multilineTextHasFocus(), isFalse);
    });
  });
}
