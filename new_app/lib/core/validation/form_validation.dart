// Shared client-side form validation feedback.
//
// One consistent presentation for every form in the app:
//   * per-field error text under the field (red border from the theme's
//     error colour, so light / dark / grey and RTL / LTR all match);
//   * one warning toast per invalid submission (never a second competing
//     notification system — uses the existing AppToast service);
//   * focus + scroll to the first invalid field when a focus node is
//     registered for it;
//   * errors clear field by field as the user corrects them, without
//     clearing the other fields' errors.
//
// The form keeps its own validation rules and state. This mixin only
// stores the LOCALIZED messages keyed by field id and presents them.
// The backend stays the final authority.
import 'package:flutter/material.dart';

import '../strings.dart';
import '../toast/app_toast.dart';

/// Builds a localized validation sentence from a template key and a
/// localized field label (`{field}` placeholder in the template).
String localizedFieldMessage(String loc, String templateKey, String field) {
  return AppStrings.t(templateKey, loc).replaceAll('{field}', field);
}

/// Shared presentation state for form field errors.
///
/// Mix into a form State and call [setFieldErrors] when validation fails.
/// Use [validatedInput] on each field's [InputDecoration] and
/// [clearFieldError] from its `onChanged`.
mixin FormValidationMixin<T extends StatefulWidget> on State<T> {
  Map<String, String> _fieldErrors = const <String, String>{};

  /// The current field error map (field id → localized message).
  Map<String, String> get fieldErrors => _fieldErrors;

  bool get hasFieldErrors => _fieldErrors.isNotEmpty;

  /// The message for [field], or null when the field is valid.
  String? fieldError(String field) => _fieldErrors[field];

  /// Adds the error styling (red border + inline message) to a field's
  /// decoration. Valid fields keep their decoration untouched.
  ///
  /// When [errorKey] is given the inline message is a keyed [Text] widget
  /// (via `InputDecoration.error`) so existing tests that look the message
  /// up by key keep working while it still sits under the field.
  InputDecoration validatedInput(
    String field,
    InputDecoration decoration, {
    Key? errorKey,
  }) {
    final message = _fieldErrors[field];
    if (message == null) return decoration;
    final errorColor = Theme.of(context).colorScheme.error;
    final base = decoration.border;
    final radius = base is OutlineInputBorder
        ? base.borderRadius
        : const BorderRadius.all(Radius.circular(8));
    final errorBorder = OutlineInputBorder(
      borderRadius: radius,
      borderSide: BorderSide(color: errorColor, width: 1.5),
    );
    return decoration.copyWith(
      errorText: errorKey == null ? message : null,
      error: errorKey == null
          ? null
          : Text(
              message,
              key: errorKey,
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: errorColor),
            ),
      errorMaxLines: 3,
      errorBorder: errorBorder,
      focusedErrorBorder: errorBorder,
    );
  }

  /// Replace the current error map (rebuilds the form).
  void setFieldErrors(Map<String, String> errors) {
    if (!mounted) return;
    setState(() {
      _fieldErrors = Map<String, String>.unmodifiable(errors);
    });
  }

  /// Remove one field's error (and keep the other errors). Calling this
  /// for a field that has no error does not rebuild.
  void clearFieldError(String field) {
    if (!_fieldErrors.containsKey(field) || !mounted) return;
    final next = Map<String, String>.of(_fieldErrors)..remove(field);
    setState(() {
      _fieldErrors = Map<String, String>.unmodifiable(next);
    });
    // Once the user starts correcting a flagged field, the stale warning
    // toast is dismissed so it cannot sit over the dialog's save button.
    AppToast.clear();
  }

  /// Clear every field error, and dismiss any stale validation toast.
  void clearAllFieldErrors() {
    if (_fieldErrors.isEmpty || !mounted) return;
    setState(() {
      _fieldErrors = const <String, String>{};
    });
    AppToast.clear();
  }

  /// Show the single localized warning toast for an invalid submission.
  ///
  /// One message → that message. Several fields → the localized summary
  /// with the distinct messages as the detail line. Duplicate messages are
  /// collapsed so the same sentence is never repeated.
  void showValidationToast(
    BuildContext context,
    String loc,
    Map<String, String> errors,
  ) {
    if (errors.isEmpty) return;
    final messages = <String>[];
    for (final message in errors.values) {
      if (message.trim().isEmpty) continue;
      if (!messages.contains(message)) messages.add(message);
    }
    if (messages.isEmpty) return;
    if (messages.length == 1) {
      AppToast.warning(context, messages.first);
    } else {
      AppToast.warning(
        context,
        AppStrings.t('validation_fix_fields', loc),
        detail: messages.join(' • '),
      );
    }
  }

  /// Validate the form in one step: store every field error, show exactly
  /// one toast, and focus (then scroll to) the first invalid field that has
  /// a registered focus node. Returns true when the form is invalid.
  bool handleValidationFailure(
    BuildContext context,
    String loc,
    Map<String, String> errors, {
    List<String>? fieldOrder,
    Map<String, FocusNode>? focusNodes,
  }) {
    if (errors.isEmpty) {
      clearAllFieldErrors();
      return false;
    }
    setFieldErrors(errors);
    showValidationToast(context, loc, errors);
    if (focusNodes != null && focusNodes.isNotEmpty) {
      final order = fieldOrder ?? focusNodes.keys.toList();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        for (final field in order) {
          final node = focusNodes[field];
          if (node == null || !errors.containsKey(field)) continue;
          final nodeContext = node.context;
          if (node.canRequestFocus) node.requestFocus();
          if (nodeContext != null && Scrollable.maybeOf(nodeContext) != null) {
            Scrollable.ensureVisible(
              nodeContext,
              duration: const Duration(milliseconds: 150),
              alignment: 0.3,
            );
          }
          return;
        }
      });
    }
    return true;
  }
}
