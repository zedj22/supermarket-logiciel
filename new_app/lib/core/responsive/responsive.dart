// Shared responsive layout rules for the whole KlickPOS desktop shell.
//
// The application is installed once and opened at whatever size the till
// happens to be — 1280x720 laptops, 1366x768 notebooks, 1600x900 and
// 1920x1080 desktops, and every intermediate window size while the user
// drags the frame. These are the rules every screen and dialog shares, in
// one place, so a layout decision is taken once instead of per screen.
//
// This file is *presentation only*: breakpoints, a dialog content box and
// a column-collapsing form row. It never touches data, pricing or business
// rules, and nothing here scales the whole UI down — screens reflow.
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

/// The window-width breakpoints the shell and the screens agree on.
///
/// Values are in logical pixels of the *window* (the same unit
/// [MediaQuery.sizeOf] reports, which is what the desktop title bar leaves
/// over). Screens that measure their own content area use their own
/// [LayoutBuilder] constraints — those rules already live with each screen
/// (products, stock, POS) because they are about the panel, not the window.
abstract final class AppBreakpoints {
  AppBreakpoints._();

  /// Below this window width the navigation rail folds to its compact,
  /// icon-only form: 216px of chrome out of a 1024px window would leave the
  /// page too narrow for its tables. Every destination stays reachable —
  /// the icon keeps its tap target, its label, and a tooltip.
  static const double navCompact = 1180;

  /// Below this window HEIGHT the shell and every screen switch to the
  /// compact vertical rhythm. A 720/768-tall laptop window loses ~56px to
  /// the title bar and ~56px to the app bar before a screen draws a single
  /// pixel, so charters, toolbars and card gaps are tightened instead of
  /// scaling the whole UI down: type sizes, colours and hit targets stay
  /// exactly what they are on a 1600x900 or 1920x1080 desktop.
  ///
  /// The threshold is deliberately just above 768 (not 720): 1366x768 is
  /// the most common compact laptop panel and must get the compact
  /// rhythm, while 900- and 1080-tall windows keep the spacious one.
  static const double compactHeight = 800;

  /// Below this content width a two-column form row collapses into one
  /// column, so fields stop being squeezed to a few characters.
  static const double formTwoColumn = 560;

  /// Dialog inset used by [ResponsiveDialogBody]: the gap kept between the
  /// dialog and the window edge (Material's own AlertDialog default).
  static const double dialogInset = 40;

  /// Vertical room a dialog needs for its title bar and its action bar
  /// (plus Material's own 24px vertical insets) before the body gets a
  /// single pixel. Sized so the tallest designed body (560px) still fits
  /// a 720px-high window unchanged.
  static const double dialogChrome = 160;

  /// Whether the window is short enough for the compact vertical rhythm
  /// (see [compactHeight]). Read from [MediaQuery] so a live resize
  /// re-lays out every screen without any stored state.
  static bool isCompactHeight(BuildContext context) =>
      MediaQuery.sizeOf(context).height < compactHeight;

  /// Page padding: 24 on a roomy desktop, 16 on a compact laptop. The same
  /// content, with the gutter handed back to the table/cart it surrounds.
  static EdgeInsets pagePadding(BuildContext context) =>
      EdgeInsets.all(isCompactHeight(context) ? 16 : 24);

  /// Vertical/horizontal page gap between a screen's blocks (header,
  /// toolbar, workspace). Large screens keep their designed rhythm.
  static double pageGap(
    BuildContext context, {
    double wide = 12,
    double compact = 10,
  }) => isCompactHeight(context) ? compact : wide;
}

/// The largest body a dialog may use inside the current window.
///
/// A dialog body is a [SizedBox] today, so at 1280x720 a 760x560 body plus
/// the title and the action bar is within a few pixels of the window edge —
/// and on a smaller window it would be clipped. Clamping here keeps the
/// title, the body and the buttons inside the client area; the body keeps
/// its own scrolling.
Size responsiveDialogSize(
  BuildContext context, {
  required double maxWidth,
  double? preferredHeight,
}) {
  final media = MediaQuery.sizeOf(context);
  final availableWidth = math.max(
    240.0,
    media.width - (AppBreakpoints.dialogInset * 2),
  );
  final availableHeight = math.max(
    200.0,
    media.height - AppBreakpoints.dialogChrome,
  );
  return Size(
    math.min(maxWidth, availableWidth),
    preferredHeight == null
        ? 0
        : math.min(preferredHeight, availableHeight),
  );
}

/// The shared dialog body box: a preferred size that never exceeds the
/// window it is shown in.
///
/// Usage mirrors the `SizedBox(width:, height:)` it replaces:
///
/// ```dart
/// AlertDialog(
///   title: ...,
///   content: ResponsiveDialogBody(
///     maxWidth: 560,
///     preferredHeight: 480,
///     child: ...,
///   ),
///   actions: [...],
/// )
/// ```
///
/// [scrollable] wraps the child in a vertical scroll view. Leave it off
/// when the child already owns its scrolling (a list, a `TabBarView`, an
/// inner `SingleChildScrollView`) — wrapping twice would fight for the
/// gesture.
class ResponsiveDialogBody extends StatelessWidget {
  const ResponsiveDialogBody({
    super.key,
    this.maxWidth = 560,
    this.preferredHeight,
    this.padding = EdgeInsets.zero,
    this.scrollable = false,
    required this.child,
  });

  /// Widest the body may get on a wide window (the design width).
  final double maxWidth;

  /// Height the content was designed for; clamped to the window.
  final double? preferredHeight;

  final EdgeInsetsGeometry padding;

  /// Wrap the child in a vertical scroll view (long forms).
  final bool scrollable;

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final size = responsiveDialogSize(
      context,
      maxWidth: maxWidth,
      preferredHeight: preferredHeight,
    );
    final body = scrollable ? SingleChildScrollView(child: child) : child;
    return SizedBox(
      width: size.width,
      height: preferredHeight == null ? null : size.height,
      child: Padding(padding: padding, child: body),
    );
  }
}

/// A row of form fields that becomes a single column when the dialog (or
/// the page) is too narrow for two readable columns.
///
/// Each child is `Expanded` in row form, so no field can push its neighbour
/// out of the dialog; in column form each keeps the full width of the form.
class ResponsiveFormRow extends StatelessWidget {
  const ResponsiveFormRow({
    super.key,
    required this.children,
    this.spacing = 12,
    this.collapseBelow = AppBreakpoints.formTwoColumn,
  });

  final List<Widget> children;
  final double spacing;
  final double collapseBelow;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final narrow =
            constraints.maxWidth.isFinite &&
            constraints.maxWidth < collapseBelow;
        if (narrow) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < children.length; i++) ...[
                if (i > 0) SizedBox(height: spacing),
                children[i],
              ],
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < children.length; i++) ...[
              if (i > 0) SizedBox(width: spacing),
              Expanded(child: children[i]),
            ],
          ],
        );
      },
    );
  }
}
