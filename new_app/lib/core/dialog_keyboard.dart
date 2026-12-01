// The shared dialog keyboard contract: Enter runs the dialog's primary
// action, Escape cancels, Up/Down walk the declared field order.
//
// One widget — [DialogKeyboardScope] — implements the rule once for every
// dialog instead of a bespoke `CallbackShortcuts` per form. It is applied
// to a dialog's BODY (its `content:`), which is exactly where the fields
// live; the action buttons already answer Enter/Space natively.
//
// Why this shape:
//   * Native controls keep their keys. The scope is an ANCESTOR focus node
//     of the fields, so anything deeper answers first: a DropdownButton's
//     Enter opens/confirms its menu, a Table's arrows keep moving rows, an
//     open menu route keeps every key it needs.
//   * Multi-line editing is never submitted. Enter inside a `maxLines > 1`
//     EditableText stays a newline (checked with [multilineTextHasFocus]).
//   * Nested dialogs cannot submit their parent. When a child dialog or an
//     open dropdown menu sits above this dialog, its route is no longer
//     current ([dialogRouteIsCurrent] is false) and the scope declines, so
//     the parent form neither saves nor closes. The child's own scope
//     handles the same Enter and closes only itself.
//   * Caret navigation is untouched: Left/Right are never inspected here
//     and [FormArrowNavigation] never consumes them.
//   * Tab / Shift+Tab need no code: Flutter's default `ReadingOrderTraversalPolicy`
//     already walks the widgets in visual order and mirrors for RTL.
//
// Up/Down field traversal stays opt-in: pass [order] (visual field order)
// to get [FormArrowNavigation]'s behaviour. Dialogs that do not pass it
// keep their previous traversal — Tab remains predictable everywhere.
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'form_navigation.dart';
import 'keyboard.dart';

/// True while an [EditableText] with more than one line holds focus.
///
/// Enter in such a field is a newline, never a save: the scope declines and
/// the character is inserted normally. Single-line fields are not affected —
/// their Enter is a submit key in every desktop convention.
bool multilineTextHasFocus() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  EditableText? editable;
  if (context.widget is EditableText) {
    editable = context.widget as EditableText;
  } else {
    editable = context.findAncestorWidgetOfExactType<EditableText>();
  }
  if (editable == null) return false;
  return editable.maxLines != 1;
}

/// Whether [context]'s route is the one the user is interacting with.
///
/// False while another route sits above: a nested dialog, an open dropdown
/// menu, a date picker, a popup. Those own the keyboard until they close,
/// which is what stops a child's Enter from reaching the parent's save.
bool dialogRouteIsCurrent(BuildContext context) {
  return ModalRoute.of(context)?.isCurrent ?? true;
}

/// Up/Down belongs to the control when the focused widget already answers
/// those keys itself (a dropdown's option list, an open menu, a table).
///
/// [FormArrowNavigation] only claims a key when focus sits on one of the
/// declared field nodes, so this helper exists for the *dialog* case: an
/// open menu is a separate route and therefore already excluded by
/// [dialogRouteIsCurrent]; this stays as the explicit, documented guard for
/// spinner / slider / stepper widgets that are not declared fields.
bool focusedControlOwnsArrows() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  // A text field keeps its own caret/selection arrows; the field list never
  // includes such a node unless the form registered it as a field.
  return editableTextHasFocus();
}

/// Wraps a dialog body with the app-wide keyboard contract.
///
/// [onPrimaryAction] is the SAME callback the visible primary button runs
/// (save / OK / apply / confirm). It is invoked only when the dialog is the
/// current route, no multi-line field is being edited, and no modifier is
/// held — so Enter never duplicates a shortcut or a newline.
///
/// [primaryEnabled] is `false` while a save is in flight: repeated Enter is
/// then swallowed instead of starting a second request.
///
/// [onCancel] runs on Escape. When it is null the framework closes the
/// dialog as it always did (ModalRoute's `DismissIntent`).
class DialogKeyboardScope extends StatefulWidget {
  const DialogKeyboardScope({
    super.key,
    required this.child,
    this.onPrimaryAction,
    this.onCancel,
    this.primaryEnabled = true,
    this.order,
    this.skip = const <FocusNode>{},
    this.autofocusFirstField = false,
    this.fieldsSubmitNatively = false,
  });

  final Widget child;

  /// Runs the dialog's primary action (the visible Save/OK button's handler).
  final VoidCallback? onPrimaryAction;

  /// Escape handler. Null keeps the platform default (dismiss the route).
  final VoidCallback? onCancel;

  /// False while saving: Enter is consumed but does nothing.
  final bool primaryEnabled;

  /// Optional visual order of the dialog's own field focus nodes. When
  /// supplied, Up/Down move between them (see [FormArrowNavigation]).
  final List<FocusNode>? order;

  /// Fields that stay pointer-focusable but are skipped by Up/Down
  /// (read-only inputs).
  final Set<FocusNode> skip;

  /// Move focus to `order.first` after the first frame when nothing inside
  /// the dialog has focus yet. Off by default: dialogs that already mark
  /// their first field `autofocus` must keep that behaviour.
  final bool autofocusFirstField;

  /// True when the dialog's single-line fields already run the primary
  /// action from their own `onSubmitted` (the pre-existing pattern in the
  /// product and purchase-line forms). The scope then leaves Enter in a
  /// text field to that path instead of submitting a second time.
  final bool fieldsSubmitNatively;

  @override
  State<DialogKeyboardScope> createState() => _DialogKeyboardScopeState();
}

class _DialogKeyboardScopeState extends State<DialogKeyboardScope> {
  final FocusNode _container = FocusNode(
    debugLabel: 'dialog-keyboard-scope',
    canRequestFocus: false,
    skipTraversal: true,
  );

  /// The field the user was in before a child dialog took the keyboard.
  FocusNode? _lastField;

  /// `ModalRoute.isCurrent` as of the previous dependency change, so the
  /// scope can tell "a child route just closed" from "first build".
  bool? _wasCurrent;

  @override
  void initState() {
    super.initState();
    _container.addListener(_rememberFocus);
    if (widget.autofocusFirstField) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final order = widget.order;
        if (order == null || order.isEmpty) return;
        // Respect a field that already grabbed focus on the first frame.
        var node = FocusManager.instance.primaryFocus;
        while (node != null) {
          if (identical(node, _container)) return;
          node = node.parent;
        }
        final first = order.first;
        if (first.canRequestFocus) first.requestFocus();
      });
    }
  }

  /// Remember the form field that holds focus, so closing a nested dialog
  /// can put the caret back where the operator left it.
  void _rememberFocus() {
    if (!_container.hasFocus) return;
    final order = widget.order;
    var node = FocusManager.instance.primaryFocus;
    while (node != null) {
      if (identical(node, _container)) return;
      if (order == null || order.contains(node)) {
        _lastField = node;
        return;
      }
      node = node.parent;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final current = ModalRoute.of(context)?.isCurrent ?? true;
    final was = _wasCurrent;
    _wasCurrent = current;
    // A nested dialog / menu just closed: restore the field focus the
    // parent form had, without touching its unsaved values.
    if (was == false && current) {
      final target = _lastField;
      if (target != null && target.canRequestFocus) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && target.canRequestFocus) target.requestFocus();
        });
      }
    }
  }

  @override
  void dispose() {
    _container.removeListener(_rememberFocus);
    _container.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final hasModifier =
        keyboard.isShiftPressed ||
        keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        keyboard.isMetaPressed;
    if (hasModifier) return KeyEventResult.ignored;

    final key = event.logicalKey;

    // Up / Down inside a SINGLE-LINE field never reach Flutter's vertical
    // caret movement. A single line has no second line to move to, and the
    // cached `VerticalCaretMovementRun` asserts `isValid` once the text
    // layout was invalidated between two presses — the Arrow Down crash on
    // the Purchases screen. When the dialog declares its field [order],
    // FormArrowNavigation (the ancestor wrapping this scope) turns the key
    // into field navigation, so it is left to bubble; otherwise it is
    // swallowed here. Multi-line fields keep native caret movement.
    if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown) {
      if (!singleLineTextHasFocus()) return KeyEventResult.ignored;
      if (!dialogRouteIsCurrent(context)) return KeyEventResult.ignored;
      final order = widget.order;
      if (order != null &&
          order.isNotEmpty &&
          formFieldForFocus(FocusManager.instance.primaryFocus, order) !=
              null) {
        return KeyEventResult.ignored;
      }
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.escape) {
      final cancel = widget.onCancel;
      if (cancel == null) return KeyEventResult.ignored;
      if (!dialogRouteIsCurrent(context)) return KeyEventResult.ignored;
      cancel();
      return KeyEventResult.handled;
    }

    final isEnter =
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter;
    if (!isEnter) return KeyEventResult.ignored;

    final primary = widget.onPrimaryAction;
    if (primary == null) return KeyEventResult.ignored;
    // A child dialog / open menu owns the keyboard; never reach through it.
    if (!dialogRouteIsCurrent(context)) return KeyEventResult.ignored;
    // Enter is a newline in a multi-line field.
    if (multilineTextHasFocus()) return KeyEventResult.ignored;

    if (!widget.primaryEnabled) {
      // In flight: consume the key so a repeat cannot start a second save
      // (and cannot bubble to a page-level shortcut behind the dialog).
      return KeyEventResult.handled;
    }

    // Dialogs whose single-line fields already call the primary action
    // from `onSubmitted` keep that path: acting here too would submit the
    // same Enter twice (a synchronous dialog pops once per call).
    if (widget.fieldsSubmitNatively && editableTextHasFocus()) {
      return KeyEventResult.ignored;
    }

    primary();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    Widget content = Focus(
      focusNode: _container,
      canRequestFocus: false,
      skipTraversal: true,
      includeSemantics: false,
      onKeyEvent: _onKey,
      child: widget.child,
    );
    final order = widget.order;
    if (order != null && order.isNotEmpty) {
      content = FormArrowNavigation(
        order: order,
        skip: widget.skip,
        child: content,
      );
    }
    return content;
  }
}
