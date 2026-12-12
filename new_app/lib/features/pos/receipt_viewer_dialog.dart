// Receipt viewer — one saved receipt at a time, walked with Left/Right.
//
// TWO entry points, ONE implementation:
//  * POS Tab shortcut → `showReceiptViewerDialog` (no position: the newest
//    saved receipt);
//  * Sale History list → `showReceiptBrowserDialog` (the page the list shows
//    and the row the cashier tapped).
//
// Deliberately NOT a second history system: the viewer reads the existing
// `saleHistoryProvider` (`GET /api/v1/sales`, newest first — the backend's
// own ordering) and hands ONE sale id at a time to the existing
// `SaleDetailDialog`, which keeps printing, reprint, return and void exactly
// as they are. Navigation moves inside the loaded page and fetches the next /
// previous page only when it reaches a page boundary, so the whole sales
// history is never held in memory.
//
// Read-only by construction: nothing here posts, creates or edits a sale.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/barcode_scanner.dart';
import '../../core/keyboard.dart';
import '../../core/strings.dart';
import '../../l10n/locale_provider.dart';
import 'pos_models.dart';
import 'pos_providers.dart';
import 'sale_detail_dialog.dart';

/// Opens the receipt viewer on the newest saved receipt (POS Tab shortcut).
Future<void> showReceiptViewerDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (_) => const ReceiptViewerDialog(),
  );
}

/// Opens the SAME receipt viewer at one position of the history page the
/// caller already shows (the Sale History list). `page` is that history page,
/// `index` the tapped row on it — 0 is the newest receipt of the page.
Future<void> showReceiptBrowserDialog(
  BuildContext context, {
  required int page,
  required int index,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) =>
        ReceiptViewerDialog(initialPage: page, initialIndex: index),
  );
}

/// Tab — open the latest receipt from the SAFE (non-editing) POS context.
///
/// The key declines (and therefore keeps its ordinary meaning) when:
///  * any editable control holds primary focus — the search / barcode
///    field, a cart quantity or discount field, a dialog input: Tab stays
///    the framework's field traversal;
///  * a modifier is held — Shift+Tab is reverse traversal, Ctrl/Alt/Meta
///    combinations belong to the OS or another layer;
///  * the event is not a fresh key-down (one viewer per press, no repeat);
///  * a keyboard-wedge scan currently owns the event.
class PosReceiptTabActivator extends ShortcutActivator {
  const PosReceiptTabActivator();

  @override
  Iterable<LogicalKeyboardKey>? get triggers =>
      const <LogicalKeyboardKey>[LogicalKeyboardKey.tab];

  @override
  bool accepts(KeyEvent event, HardwareKeyboard state) {
    if (event is! KeyDownEvent) return false;
    if (event.logicalKey != LogicalKeyboardKey.tab) return false;
    if (state.isShiftPressed ||
        state.isControlPressed ||
        state.isAltPressed ||
        state.isMetaPressed) {
      return false;
    }
    if (BarcodeScannerGateway.instance.isScannerOwnedShortcutEvent(event)) {
      return false;
    }
    return !editableTextHasFocus();
  }

  @override
  String debugDescribeKeys() => 'Tab';
}

/// The viewer itself: the newest receipt first, then the older ones.
///
/// Without [initialPage] it starts on the newest saved receipt (Tab). With it
/// it starts on the position the caller already displays (Sale History), so
/// both entry points navigate with exactly the same code.
class ReceiptViewerDialog extends ConsumerStatefulWidget {
  const ReceiptViewerDialog({super.key, this.initialPage, this.initialIndex = 0});

  /// History page to start on; null → page 1 (the newest receipts).
  final int? initialPage;

  /// Row on [initialPage] (0 = its newest receipt).
  final int initialIndex;

  @override
  ConsumerState<ReceiptViewerDialog> createState() =>
      _ReceiptViewerDialogState();
}

class _ReceiptViewerDialogState extends ConsumerState<ReceiptViewerDialog> {
  /// The ONE page of the history the viewer holds (never the whole list).
  List<SaleHistoryItem> _items = const <SaleHistoryItem>[];
  int _page = 1;
  int _index = 0;
  int _pageSize = 50;
  int _total = 0;
  bool _loading = true;
  bool _fetching = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    Future.microtask(_start);
  }

  /// Tab passes no position → page 1. Sale History hands its own position in:
  /// when that page is still the loaded one the viewer reuses it (no extra
  /// query, no flicker), otherwise it fetches exactly that page.
  Future<void> _start() async {
    final initialPage = widget.initialPage;
    if (initialPage != null) {
      final current = ref.read(saleHistoryProvider);
      if (!current.loading &&
          current.error == null &&
          current.page == initialPage &&
          current.items.isNotEmpty) {
        setState(() {
          _loading = false;
          _items = current.items;
          _page = current.page;
          _pageSize = current.pageSize <= 0 ? 50 : current.pageSize;
          _total = current.total;
          _index = _clampIndex(widget.initialIndex, current.items.length);
        });
        return;
      }
    }
    await _openPage(initialPage ?? 1, index: widget.initialIndex);
  }

  int _clampIndex(int index, int length) {
    if (length <= 0 || index < 0) return 0;
    return index >= length ? length - 1 : index;
  }

  /// No older receipt exists: the loaded page is the last one already, or it
  /// came back short (the server's `page_size` proves it is the tail).
  bool get _atOldestPage =>
      _items.length < _pageSize ||
      (_page - 1) * _pageSize + _items.length >= _total;

  bool get _canGoOlder =>
      !_fetching &&
      _items.isNotEmpty &&
      (_index < _items.length - 1 || !_atOldestPage);

  bool get _canGoNewer =>
      !_fetching && _items.isNotEmpty && (_index > 0 || _page > 1);

  Future<void> _openPage(int page, {int? index}) async {
    if (_fetching) return;
    setState(() {
      _fetching = true;
      _loading = true;
      _error = null;
    });
    // Same notifier the Sale History list uses: one query, one ordering.
    await ref.read(saleHistoryProvider.notifier).load(page: page);
    if (!mounted) return;
    final state = ref.read(saleHistoryProvider);
    setState(() {
      _fetching = false;
      _loading = false;
      if (state.error != null) {
        _error = state.error;
        return;
      }
      _items = state.items;
      _page = state.page;
      _pageSize = state.pageSize <= 0 ? 50 : state.pageSize;
      _total = state.total;
      _index = index == null ? 0 : _clampIndex(index, _items.length);
    });
  }

  /// Left Arrow — the previous (older) receipt.
  Future<void> _older() async {
    if (!_canGoOlder) return;
    if (_index < _items.length - 1) {
      setState(() => _index += 1);
      return;
    }
    await _openPage(_page + 1);
  }

  /// Right Arrow — the next (newer) receipt.
  Future<void> _newer() async {
    if (!_canGoNewer) return;
    if (_index > 0) {
      setState(() => _index -= 1);
      return;
    }
    // Walking back onto the previous page lands on its LAST row (the one
    // right after this page's newest).
    await _openPage(_page - 1, index: _pageSize);
  }

  @override
  Widget build(BuildContext context) {
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final theme = Theme.of(context);

    if (_error != null || _items.isEmpty) {
      return AlertDialog(
        key: const Key('receipt-viewer-status'),
        content: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_loading)
              const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            if (_loading) const SizedBox(width: 12),
            Flexible(
              child: Text(
                _error ??
                    (_loading
                        ? AppStrings.t('loading', loc)
                        : AppStrings.t('no_sales', loc)),
                key: const Key('receipt-viewer-message'),
                style: _error == null
                    ? null
                    : TextStyle(color: theme.colorScheme.error),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            key: const Key('receipt-viewer-close'),
            onPressed: () => Navigator.pop(context),
            child: Text(AppStrings.t('close', loc)),
          ),
        ],
      );
    }

    final sale = _items[_index];
    final position = (_page - 1) * _pageSize + _index + 1;
    return SaleDetailDialog(
      saleId: sale.id,
      invoiceNumber: sale.invoiceNumber,
      navigation: SaleDetailNavigation(
        canGoOlder: _canGoOlder,
        canGoNewer: _canGoNewer,
        onOlder: _older,
        onNewer: _newer,
        position: _total > 0 ? '$position / $_total' : null,
      ),
    );
  }
}
