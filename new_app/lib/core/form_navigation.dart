// Arrow-key traversal for dialog forms (Add / Edit Product).
//
// Up and Down move focus to the previous / next input, Left and Right are
// NEVER consumed so an EditableText keeps moving its caret. Nothing is
// registered globally: the handler is one [Focus] that wraps the form and
// only answers while focus is already inside it. Menus (an open dropdown
// lives in its own route/overlay), pickers, the POS and every other screen
// therefore keep their own keyboard behaviour untouched.
//
// The order is an explicit list built from the form's visual layout — not
// the widget tree's traversal order, and never a heuristic. A node that is
// not in the list can never be a target, which is how hidden / removed
// fields (no node) and disabled ones (cannot request focus) are skipped.
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Which field an Up / Down press asks for, or null when the key is not ours.
enum FormArrowMove { previous, next }

/// The registered field node that owns [focus].
///
/// [FocusManager.primaryFocus] is the DEEPEST focused node, which for a text
/// field or a dropdown can be an internal node below the [FocusNode] the form
/// was given. Walking up the focus chain makes Up / Down work from the field
/// the user is actually in instead of silently doing nothing whenever the
/// deepest node is not one of the registered ones.
FocusNode? formFieldForFocus(FocusNode? focus, List<FocusNode> order) {
  var node = focus;
  while (node != null) {
    if (order.contains(node)) return node;
    node = node.parent;
  }
  return null;
}

/// Resolve an arrow event against the form's ordered field list.
///
/// Returns null when the event must keep bubbling: any key other than
/// Up / Down, key-up and repeat events, any modifier combination (Shift+Up
/// is selection, Ctrl+Left is word movement), or focus sitting anywhere
/// that is not one of [order] (an open menu, a picker, another route).
FormArrowMove? formArrowMoveForKey(
  KeyEvent event, {
  required List<FocusNode> order,
}) {
  if (event is! KeyDownEvent) return null;
  final key = event.logicalKey;
  final up = key == LogicalKeyboardKey.arrowUp;
  final down = key == LogicalKeyboardKey.arrowDown;
  if (!up && !down) return null;

  final keyboard = HardwareKeyboard.instance;
  if (keyboard.isShiftPressed ||
      keyboard.isControlPressed ||
      keyboard.isAltPressed ||
      keyboard.isMetaPressed) {
    return null;
  }

  if (formFieldForFocus(FocusManager.instance.primaryFocus, order) == null) {
    return null;
  }
  return up ? FormArrowMove.previous : FormArrowMove.next;
}

/// Wraps a dialog form and implements Up / Down field navigation.
///
/// [order] must list every navigable input's OWN [FocusNode] in visual
/// order. [skip] marks nodes that stay focusable by pointer but must not be
/// a navigation target (a read-only field), mirroring "skip non-editable
/// fields".
class FormArrowNavigation extends StatelessWidget {
  const FormArrowNavigation({
    super.key,
    required this.order,
    this.skip = const <FocusNode>{},
    required this.child,
  });

  final List<FocusNode> order;
  final Set<FocusNode> skip;
  final Widget child;

  static bool _isTarget(FocusNode node, Set<FocusNode> skip) {
    if (skip.contains(node)) return false;
    // A disposed / unmounted field has no context; a disabled one refuses
    // focus. Either way it is not a valid destination.
    if (node.context == null || !node.canRequestFocus) return false;
    return true;
  }

  static FocusNode? _nearest(
    int from,
    int step,
    List<FocusNode> order,
    Set<FocusNode> skip,
  ) {
    for (var i = from + step; i >= 0 && i < order.length; i += step) {
      final node = order[i];
      if (_isTarget(node, skip)) return node;
    }
    return null;
  }

  static void _focus(FocusNode node) {
    node.requestFocus();
    // Keep the destination visible inside the dialog's scroll view; a
    // focused field that stays off-screen would look like a dead key.
    final context = node.context;
    if (context == null) return;
    final scrollable = Scrollable.maybeOf(context);
    if (scrollable == null) return;
    Scrollable.ensureVisible(
      context,
      duration: const Duration(milliseconds: 120),
      alignment: 0.5,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      // A container only: never takes focus itself, never joins Tab order.
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (node, event) {
        final move = formArrowMoveForKey(event, order: order);
        if (move == null) return KeyEventResult.ignored;
        final focus = formFieldForFocus(
          FocusManager.instance.primaryFocus,
          order,
        );
        if (focus == null) return KeyEventResult.ignored;
        final index = order.indexOf(focus);
        if (index < 0) return KeyEventResult.ignored;
        final direction = move == FormArrowMove.previous ? -1 : 1;
        final target = _nearest(index, direction, order, skip);
        if (target == null) return KeyEventResult.ignored;
        _focus(target);
        return KeyEventResult.handled;
      },
      child: child,
    );
  }
}
