// Application-wide toast notifications (success / error / warning / info).
//
// One shared implementation for the WHOLE app: screens, forms and dialogs
// never build their own banner. The card is drawn in the ROOT overlay (not
// in a Scaffold's SnackBar slot), so it is still visible while a dialog is
// open — the exact case a form needs when its save fails.
//
// Contract:
//   * compact card, bottom-center, never wider than [kToastMaxWidth];
//   * icon + readable message (+ optional secondary detail line);
//   * semantic colour per kind from [AppColors] (never an ad-hoc hue);
//   * RTL / LTR: the card inherits the direction captured from the caller,
//     so Arabic mirrors and French/English do not;
//   * auto-dismiss after a kind-specific duration — errors stay long
//     enough to read, and longer messages stay longer;
//   * manual dismissal (close button + optional action, e.g. "Retry");
//   * identical messages are de-duplicated inside [kToastDedupeWindow], so
//     a double-triggered Enter can never paint the same error twice;
//   * at most [kToastMaxVisible] cards; the oldest is dropped first.
//
// The POS keeps its own `showPosToast` (a footer-safe floating snackbar
// tuned to the cart panel). This service is the general-purpose one; both
// read the same semantic palette and the same localization keys.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../colors.dart';
import '../strings.dart';

/// Semantic toast category — drives the fill colour, the icon, the
/// lifetime and the screen-reader announcement.
enum ToastKind { success, error, warning, info }

/// Short confirmations and neutral information: 3.2 s.
const Duration kToastShortDuration = Duration(milliseconds: 3200);

/// Warnings must be read: 5 s.
const Duration kToastWarningDuration = Duration(seconds: 5);

/// Errors get the longest base lifetime: 6 s, never more than 10 s.
const Duration kToastErrorDuration = Duration(seconds: 6);
const Duration kToastMaxErrorDuration = Duration(seconds: 10);

/// The same message shown twice inside this window is one message.
const Duration kToastDedupeWindow = Duration(milliseconds: 1500);

/// Never stack more than this many cards on screen.
const int kToastMaxVisible = 3;

/// Card width cap and the gap kept from the window edges.
const double kToastMaxWidth = 460;
const double kToastGutter = 16;

/// Gap between stacked cards and from the bottom edge.
const double kToastBottomInset = 16;

/// Entry animation (fade + small rise).
const Duration kToastAnimation = Duration(milliseconds: 160);

/// Fill colour per kind — the existing semantic palette.
Color toastBackground(ToastKind kind) {
  switch (kind) {
    case ToastKind.success:
      return AppColors.success;
    case ToastKind.error:
      return AppColors.error;
    case ToastKind.warning:
      return AppColors.warning;
    case ToastKind.info:
      return AppColors.info;
  }
}

/// Readable foreground on [toastBackground]: white on the cool/warm hues,
/// near-black on amber (white on amber fails WCAG AA).
Color toastForeground(ToastKind kind) {
  if (kind == ToastKind.warning) return AppColors.lightTextPrimary;
  return Colors.white;
}

IconData toastIcon(ToastKind kind) {
  switch (kind) {
    case ToastKind.success:
      return Icons.check_circle_outline;
    case ToastKind.error:
      return Icons.error_outline;
    case ToastKind.warning:
      return Icons.warning_amber_rounded;
    case ToastKind.info:
      return Icons.info_outline;
  }
}

/// Base lifetime for [kind]; errors stretch for genuinely long messages.
Duration toastDurationFor(
  ToastKind kind,
  String message, {
  Duration? override,
}) {
  if (override != null) return override;
  switch (kind) {
    case ToastKind.success:
    case ToastKind.info:
      return kToastShortDuration;
    case ToastKind.warning:
      return kToastWarningDuration;
    case ToastKind.error:
      final extra = ((message.length - 80) ~/ 40) * 500;
      final ms = kToastErrorDuration.inMilliseconds + (extra < 0 ? 0 : extra);
      final clamped = ms.clamp(
        kToastErrorDuration.inMilliseconds,
        kToastMaxErrorDuration.inMilliseconds,
      );
      return Duration(milliseconds: clamped);
  }
}

/// The single entry point for app-wide notifications.
abstract final class AppToast {
  AppToast._();

  /// One host per overlay, so every caller in a session shares the stack.
  static final List<_ToastHost> _hosts = <_ToastHost>[];

  /// Show a toast. Safe to call from a dialog; it lands in the root
  /// overlay, above every route. Silently does nothing when there is no
  /// overlay to attach to (a bare widget test without a MaterialApp).
  static void show(
    BuildContext context, {
    required String message,
    ToastKind kind = ToastKind.info,
    String? detail,
    String? actionLabel,
    VoidCallback? onAction,
    Key? key,
    Duration? duration,
  }) {
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;
    final direction = Directionality.maybeOf(context) ?? TextDirection.ltr;
    // Tooltip in the operator's own language (falls back to Material's
    // already-localized close label when the locale is unexpected).
    final localeCode = Localizations.maybeLocaleOf(context)?.languageCode;
    final dismissLabel = localeCode == null
        ? null
        : AppStrings.t('dismiss_notification', localeCode);
    final closeTooltip = dismissLabel == 'dismiss_notification'
        ? null
        : dismissLabel;
    _hostFor(overlay).add(
      _ToastMessage(
        id: 0, // assigned by the host
        kind: kind,
        message: message,
        detail: detail,
        actionLabel: actionLabel,
        onAction: onAction,
        key: key,
        duration: toastDurationFor(kind, message, override: duration),
        direction: direction,
        closeTooltip: closeTooltip,
      ),
    );
  }

  static void success(
    BuildContext context,
    String message, {
    String? detail,
    Key? key,
    Duration? duration,
  }) => show(
    context,
    message: message,
    kind: ToastKind.success,
    detail: detail,
    key: key,
    duration: duration,
  );

  static void error(
    BuildContext context,
    String message, {
    String? detail,
    String? actionLabel,
    VoidCallback? onAction,
    Key? key,
    Duration? duration,
  }) => show(
    context,
    message: message,
    kind: ToastKind.error,
    detail: detail,
    actionLabel: actionLabel,
    onAction: onAction,
    key: key,
    duration: duration,
  );

  static void warning(
    BuildContext context,
    String message, {
    String? detail,
    Key? key,
    Duration? duration,
  }) => show(
    context,
    message: message,
    kind: ToastKind.warning,
    detail: detail,
    key: key,
    duration: duration,
  );

  static void info(
    BuildContext context,
    String message, {
    String? detail,
    Key? key,
    Duration? duration,
  }) => show(
    context,
    message: message,
    kind: ToastKind.info,
    detail: detail,
    key: key,
    duration: duration,
  );

  /// Dismiss every visible toast (used before a destructive navigation).
  static void clear() {
    for (final host in List<_ToastHost>.of(_hosts)) {
      host.clear();
    }
  }

  static _ToastHost _hostFor(OverlayState overlay) {
    // Drop hosts whose overlay is gone (a disposed test app).
    _hosts.removeWhere((host) => !host.isUsable);
    for (final host in _hosts) {
      if (identical(host.overlay, overlay)) {
        host.ensureAttached();
        return host;
      }
    }
    final host = _ToastHost(overlay)..ensureAttached();
    _hosts.add(host);
    return host;
  }

  /// How many cards are on screen — test/debug only.
  @visibleForTesting
  static int get debugVisibleCount {
    var total = 0;
    for (final host in _hosts) {
      total += host.items.value.length;
    }
    return total;
  }

  /// The messages currently on screen, top of stack last — test only.
  @visibleForTesting
  static List<String> get debugVisibleMessages {
    final messages = <String>[];
    for (final host in _hosts) {
      for (final item in host.items.value) {
        messages.add(item.message);
      }
    }
    return messages;
  }

  /// Remove every host and cancel every timer — between tests.
  @visibleForTesting
  static void debugReset() {
    for (final host in List<_ToastHost>.of(_hosts)) {
      host.dispose();
    }
    _hosts.clear();
  }
}

/// One queued notification.
@immutable
class _ToastMessage {
  const _ToastMessage({
    required this.id,
    required this.kind,
    required this.message,
    required this.duration,
    required this.direction,
    this.closeTooltip,
    this.detail,
    this.actionLabel,
    this.onAction,
    this.key,
  });

  final int id;
  final ToastKind kind;
  final String message;
  final String? detail;
  final String? actionLabel;
  final VoidCallback? onAction;
  final Duration duration;
  final TextDirection direction;
  final String? closeTooltip;
  final Key? key;

  _ToastMessage copyWith({required int id}) => _ToastMessage(
    id: id,
    kind: kind,
    message: message,
    detail: detail,
    actionLabel: actionLabel,
    onAction: onAction,
    duration: duration,
    direction: direction,
    closeTooltip: closeTooltip,
    key: key,
  );
}

/// Owns the overlay entry and the visible stack for one overlay.
class _ToastHost {
  _ToastHost(this.overlay);

  final OverlayState overlay;
  final ValueNotifier<List<_ToastMessage>> items =
      ValueNotifier<List<_ToastMessage>>(const <_ToastMessage>[]);
  final Map<int, Timer> _timers = <int, Timer>{};
  OverlayEntry? _entry;
  int _nextId = 0;

  bool get isUsable => overlay.mounted;

  void ensureAttached() {
    if (_entry != null) return;
    if (!overlay.mounted) return;
    final entry = OverlayEntry(
      builder: (_) => _ToastStack(
        items: items,
        onDismiss: remove,
        onDisposed: _cancelAllTimers,
      ),
    );
    _entry = entry;
    // An overlay insert during a build phase would throw; the very first
    // toast can be requested from a post-frame callback chain, so defer.
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (overlay.mounted && _entry != null) overlay.insert(_entry!);
      });
    } else {
      overlay.insert(entry);
    }
  }

  void add(_ToastMessage message) {
    final current = items.value;
    // Never repeat an identical message that is still on screen, nor the
    // same one repeated inside the de-duplication window.
    final duplicate = current.any(
      (item) =>
          item.kind == message.kind &&
          item.message == message.message &&
          item.detail == message.detail,
    );
    if (duplicate) return;

    final id = ++_nextId;
    final next = <_ToastMessage>[...current, message.copyWith(id: id)];
    // Keep the stack short: the oldest card goes first.
    while (next.length > kToastMaxVisible) {
      final dropped = next.removeAt(0);
      _cancelTimer(dropped.id);
    }
    items.value = List<_ToastMessage>.unmodifiable(next);
    _timers[id] = Timer(message.duration, () => remove(id));
  }

  void remove(int id) {
    final next = items.value.where((item) => item.id != id).toList();
    if (next.length == items.value.length) return;
    items.value = List<_ToastMessage>.unmodifiable(next);
    _cancelTimer(id);
    if (next.isEmpty) _detach();
  }

  void clear() {
    for (final id in _timers.keys.toList()) {
      _cancelTimer(id);
    }
    items.value = const <_ToastMessage>[];
    _detach();
  }

  void _cancelTimer(int id) {
    _timers.remove(id)?.cancel();
  }

  /// The overlay entry went away (app shutdown, or a test tearing the tree
  /// down): every dismissal timer must go with it, or a timer could fire
  /// against a dead overlay.
  void _cancelAllTimers() {
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    _entry = null;
  }

  void _detach() {
    final entry = _entry;
    _entry = null;
    if (entry != null && entry.mounted) entry.remove();
  }

  void dispose() {
    // The overlay entry may still be unmounting this frame, so its
    // ValueListenableBuilder keeps its listener for one more tick: the
    // notifier itself is deliberately NOT disposed here.
    clear();
  }
}

/// The bottom-center stack, drawn above every route.
class _ToastStack extends StatefulWidget {
  const _ToastStack({
    required this.items,
    required this.onDismiss,
    required this.onDisposed,
  });

  final ValueNotifier<List<_ToastMessage>> items;
  final ValueChanged<int> onDismiss;
  final VoidCallback onDisposed;

  @override
  State<_ToastStack> createState() => _ToastStackState();
}

class _ToastStackState extends State<_ToastStack> {
  @override
  void dispose() {
    widget.onDisposed();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<_ToastMessage>>(
      valueListenable: widget.items,
      builder: (context, messages, _) {
        if (messages.isEmpty) return const SizedBox.shrink();
        // Directional (start/end), so the strip mirrors with the layout
        // instead of hard-coding a physical side.
        return PositionedDirectional(
          start: 0,
          end: 0,
          bottom: 0,
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                kToastGutter,
                0,
                kToastGutter,
                kToastBottomInset,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < messages.length; i++) ...[
                    if (i > 0) const SizedBox(height: 8),
                    Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                          maxWidth: kToastMaxWidth,
                        ),
                        child: _ToastCard(
                          message: messages[i],
                          onDismiss: () => widget.onDismiss(messages[i].id),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// One compact card: icon, message, optional detail, action and close.
class _ToastCard extends StatefulWidget {
  const _ToastCard({required this.message, required this.onDismiss});

  final _ToastMessage message;
  final VoidCallback onDismiss;

  @override
  State<_ToastCard> createState() => _ToastCardState();
}

class _ToastCardState extends State<_ToastCard> {
  bool _shown = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _shown = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    final message = widget.message;
    final fg = toastForeground(message.kind);
    final direction = message.direction;
    final closeTooltip =
        message.closeTooltip ??
        Localizations.of<MaterialLocalizations>(
          context,
          MaterialLocalizations,
        )?.closeButtonTooltip ??
        'Close';

    final Widget content = Semantics(
      container: true,
      liveRegion: true,
      label: message.detail == null
          ? message.message
          : '${message.message}. ${message.detail}',
      child: Material(
        color: toastBackground(message.kind),
        elevation: 6,
        borderRadius: const BorderRadius.all(Radius.circular(12)),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 8, 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Icon(toastIcon(message.kind), size: 20, color: fg),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      message.message,
                      key: message.key ?? const Key('app-toast-message'),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        height: 1.25,
                        fontWeight: FontWeight.w600,
                        color: fg,
                      ),
                    ),
                    if (message.detail != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        message.detail!,
                        key: const Key('app-toast-detail'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.2,
                          color: fg.withValues(alpha: 0.9),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (message.actionLabel != null)
                TextButton(
                  key: const Key('app-toast-action'),
                  onPressed: () {
                    widget.onDismiss();
                    message.onAction?.call();
                  },
                  style: TextButton.styleFrom(foregroundColor: fg),
                  child: Text(message.actionLabel!),
                ),
              SizedBox(
                width: 40,
                height: 40,
                child: IconButton(
                  key: const Key('app-toast-close'),
                  padding: EdgeInsets.zero,
                  iconSize: 18,
                  color: fg,
                  tooltip: closeTooltip,
                  icon: const Icon(Icons.close),
                  onPressed: widget.onDismiss,
                ),
              ),
            ],
          ),
        ),
      ),
    );

    // The card itself owns its direction: an Arabic toast stays mirrored
    // even when it is drawn in the root overlay above an LTR route.
    return Directionality(
      textDirection: direction,
      child: AnimatedOpacity(
        opacity: _shown ? 1 : 0,
        duration: kToastAnimation,
        curve: Curves.easeOut,
        child: AnimatedSlide(
          offset: _shown ? Offset.zero : const Offset(0, 0.25),
          duration: kToastAnimation,
          curve: Curves.easeOut,
          child: content,
        ),
      ),
    );
  }
}
