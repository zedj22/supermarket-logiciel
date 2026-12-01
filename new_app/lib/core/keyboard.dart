// Shared keyboard focus / shortcut helpers (Phase 17 §18).
//
// One rule for every shortcut that must NOT steal a key the cashier is
// currently typing: ask [editableTextHasFocus]. The POS quantity shortcuts
// (`+` / `-` / `*`), the option-picker digit shortcuts and the SPACE-to-pay
// shortcut all go through it. Each shortcut then names the fields it may
// still claim its key from — the POS focus router (pos_qty_shortcuts.dart)
// answers WHICH focused field is idle vs being typed in (barcode-ready
// search, cart quantity, line discount, dialogs) via its
// allowWhileEditing hooks — so every other input (dialogs, pickers,
// invoices) keeps normal text entry.
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// True while an [EditableText] (search field, quantity field, dialog input,
/// …) holds primary focus.
///
/// Kept out of the feature folders on purpose: this is a framework-level
/// question, not a POS or product question, and both layers must agree on
/// the answer for one key to behave consistently everywhere.
bool editableTextHasFocus() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  if (context.widget is EditableText) return true;
  return context.findAncestorWidgetOfExactType<EditableText>() != null;
}

/// True while the focused [EditableText] shows a single line.
///
/// `maxLines == 1` is the Flutter default for a [TextField], so this is the
/// ordinary search / amount / quantity input. `maxLines: null` (or > 1) is
/// a multi-line editor and is deliberately NOT reported here.
bool singleLineTextHasFocus() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  EditableText? editable;
  if (context.widget is EditableText) {
    editable = context.widget as EditableText;
  } else {
    editable = context.findAncestorWidgetOfExactType<EditableText>();
  }
  if (editable == null) return false;
  return editable.maxLines == 1;
}

/// Consumes Arrow Up / Arrow Down while a SINGLE-LINE text field has focus.
///
/// Flutter implements those two keys as vertical caret movement
/// (`VerticalCaretMovementRun`). A single-line field has no second line to
/// move to, and the cached run asserts `isValid` when the text layout was
/// invalidated between two presses — the Arrow Down crash reported on the
/// Purchases page. Swallowing the key there removes the whole broken path
/// (there is nothing to move inside one line), while a multi-line field,
/// whose Up/Down really is caret movement, is left completely untouched.
///
/// Returns true when the caller must treat the event as handled.
bool consumeSingleLineVerticalArrow(KeyEvent event) {
  if (event is! KeyDownEvent) return false;
  final key = event.logicalKey;
  if (key != LogicalKeyboardKey.arrowUp &&
      key != LogicalKeyboardKey.arrowDown) {
    return false;
  }
  return singleLineTextHasFocus();
}

/// Applies [consumeSingleLineVerticalArrow] to everything below it.
///
/// Place it around a page-level text field (the Purchases search box) so
/// Arrow Down/Up can never reach the framework's vertical caret run there.
/// Dialogs use the same rule inside [DialogKeyboardScope], where a declared
/// field order turns the key into field navigation first.
class SingleLineArrowGuard extends StatelessWidget {
  const SingleLineArrowGuard({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      includeSemantics: false,
      onKeyEvent: (node, event) => consumeSingleLineVerticalArrow(event)
          ? KeyEventResult.handled
          : KeyEventResult.ignored,
      child: child,
    );
  }
}

/// [ShortcutActivator] for one logical key that must never be taken away
/// from a text-entry control.
///
/// Phase 17 §18: SPACE pays — but only while the POS workspace is active and
/// no text field is consuming the space. When an [EditableText] has primary
/// focus the activator declines, `CallbackShortcuts` lets the event keep
/// bubbling, and the space character is inserted as ordinary text.
///
/// [allowWhileEditing] is the single sanctioned exception: when an
/// [EditableText] DOES hold primary focus the activator asks it first, so
/// the caller can hand one specific key back to the shortcut (the POS cart
/// quantity field is auto-focused after every add — SPACE must pay there and
/// never reach the quantity text input). Every other text field keeps its
/// normal space character: the hook is opt-in, per binding, per caller.
///
/// Only [KeyDownEvent]s match: holding SPACE must not re-open a dialog
/// through key auto-repeat.
class TextFreeKeyActivator extends ShortcutActivator {
  const TextFreeKeyActivator(this.trigger, {this.allowWhileEditing});

  final LogicalKeyboardKey trigger;

  /// Consulted only while an [EditableText] has primary focus: returns true
  /// when the shortcut may claim the key anyway (and therefore consume it,
  /// so the text field never sees the character).
  final bool Function()? allowWhileEditing;

  @override
  Iterable<LogicalKeyboardKey>? get triggers =>
      <LogicalKeyboardKey>[trigger];

  @override
  bool accepts(KeyEvent event, HardwareKeyboard state) {
    if (event is! KeyDownEvent) return false;
    if (event.logicalKey != trigger) return false;
    if (!editableTextHasFocus()) return true;
    return allowWhileEditing?.call() ?? false;
  }

  @override
  String debugDescribeKeys() => trigger.debugName ?? trigger.toString();
}
