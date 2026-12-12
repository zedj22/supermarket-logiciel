// Products → Export PDF (three export scopes).
//
// One dialog owns the three catalogue PDF modes:
//   all      → every product matching the screen's status rule (the
//              backend walks the whole catalogue, never one page),
//   selected → exactly the products ticked in the existing table
//              multi-selection (disabled while nothing is selected),
//   category → every product of one category from the shared
//              `categoriesProvider` (never a second category system).
//
// The backend renders the A4 PDF with the Phase 15 report-table
// renderer (embedded IBM Plex Sans Arabic, RTL for Arabic, repeated
// table headers, "store · page N / M") and returns the bytes with a
// meaningful filename. This dialog only chooses the scope, saves the
// bytes through `file_picker` and shows one localized toast. The table
// selection is never cleared here.
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/strings.dart';
import '../../l10n/locale_provider.dart';
import '../../network/api_client.dart';
import '../../network/byte_download.dart';
import '../auth/auth_provider.dart';
import '../pos/pos_toast.dart';
import 'models.dart';
import 'products_providers.dart';

/// Which subset of the catalogue the PDF must contain.
enum ProductPdfMode { all, selected, category }

/// Opens the PDF export dialog from the Products screen.
Future<void> showProductPdfExportDialog(
  BuildContext context, {
  required List<ProductModel> selected,
  required String status,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => ProductPdfExportDialog(selected: selected, status: status),
  );
}

class ProductPdfExportDialog extends ConsumerStatefulWidget {
  const ProductPdfExportDialog({
    super.key,
    required this.selected,
    this.status = 'active',
  });

  /// Snapshot of the table multi-selection taken when the dialog opens.
  final List<ProductModel> selected;

  /// The catalog's current status filter (active / archived / all).
  final String status;

  @override
  ConsumerState<ProductPdfExportDialog> createState() =>
      _ProductPdfExportDialogState();
}

class _ProductPdfExportDialogState
    extends ConsumerState<ProductPdfExportDialog> {
  ProductPdfMode _mode = ProductPdfMode.all;
  String? _categoryId;
  bool _busy = false;

  String _loc() => ref.read(localeProvider).flutterLocale.languageCode;

  Dio get _dio => ref.read(apiClientProvider).dio;

  @override
  void initState() {
    super.initState();
    // The screen normally loads the active list on activation; a fresh
    // session could still be empty, so make sure the category mode has
    // real data. Same provider, no duplicate category model.
    Future.microtask(() {
      if (!mounted) return;
      if (ref.read(categoriesProvider).items.isEmpty) {
        ref.read(categoriesProvider.notifier).load(status: 'active');
      }
    });
  }

  /// The status filter every non-selected scope uses on the server.
  /// Shown next to the mode so "all" never implies archived rows too.
  String _statusLine(String loc) =>
      '${AppStrings.t('filter_status', loc)}: '
      '${AppStrings.t(widget.status, loc)}';

  bool get _canRun =>
      !_busy &&
      !(_mode == ProductPdfMode.selected && widget.selected.isEmpty) &&
      !(_mode == ProductPdfMode.category && _categoryId == null);

  String _messageOf(DioException e) {
    final loc = _loc();
    final licenseKey = licenseErrorKeyFrom(e);
    if (licenseKey != null) return AppStrings.t(licenseKey, loc);
    final backend = backendErrorMessage(e);
    if (backend != null) return backend;
    if (isConnectionError(e)) {
      return AppStrings.t('network_error_retry', loc);
    }
    return AppStrings.t('api_error_retry', loc);
  }

  Map<String, dynamic> _body() {
    final loc = _loc();
    return <String, dynamic>{
      'format': 'pdf',
      'scope': switch (_mode) {
        ProductPdfMode.all => 'all',
        ProductPdfMode.selected => 'selected',
        ProductPdfMode.category => 'filtered',
      },
      'status': widget.status,
      'locale': loc,
      if (_mode == ProductPdfMode.selected)
        'product_ids': widget.selected.map((p) => p.id).toList(),
      if (_mode == ProductPdfMode.category) 'category_id': _categoryId,
    };
  }

  Future<void> _export() async {
    if (!_canRun) return;
    final loc = _loc();
    final body = _body();
    setState(() => _busy = true);
    try {
      final response = await _dio.post<Uint8List>(
        '/api/v1/products/export',
        data: body,
        options: Options(responseType: ResponseType.bytes),
      );
      final bytes = bytesOfResponse(response.data);
      final fileName = filenameFromDisposition(
        response.headers.value('content-disposition'),
        'products.pdf',
      );
      if (!mounted) return;
      final path = await FilePicker.platform.saveFile(
        dialogTitle: AppStrings.t('pdf_export_title', loc),
        fileName: fileName,
        bytes: bytes,
      );
      if (!mounted || path == null) return; // cancel is neutral
      showPosToast(
        context,
        message: AppStrings.t('dt_export_success', loc),
        detail: fileName,
        kind: PosToastKind.success,
        key: const Key('product-pdf-export-toast'),
      );
    } on DioException catch (e) {
      if (!mounted) return;
      showPosToast(
        context,
        message: AppStrings.t('dt_export_failed', loc),
        detail: _messageOf(decodeByteErrorEnvelope(e)),
        kind: PosToastKind.error,
        key: const Key('product-pdf-export-toast'),
      );
    } on Object {
      if (!mounted) return;
      showPosToast(
        context,
        message: AppStrings.t('dt_export_failed', loc),
        kind: PosToastKind.error,
        key: const Key('product-pdf-export-toast'),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _modeTile({
    required Key key,
    required ProductPdfMode mode,
    required String titleKey,
    String? subtitle,
    String? subtitleKey,
    bool enabled = true,
  }) {
    return RadioListTile<ProductPdfMode>(
      key: key,
      value: mode,
      enabled: enabled && !_busy,
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: Text(AppStrings.t(titleKey, _loc())),
      subtitle:
          (subtitle ?? (subtitleKey == null ? null : AppStrings.t(subtitleKey, _loc()))) ==
                  null
              ? null
              : Text(
                  subtitle ?? AppStrings.t(subtitleKey!, _loc()),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final categories = ref.watch(categoriesProvider).activeItems;
    final theme = Theme.of(context);

    return AlertDialog(
      key: const Key('product-pdf-dialog'),
      title: Text(AppStrings.t('pdf_export_title', loc)),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                AppStrings.t('pdf_export_desc', loc),
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 8),
              RadioGroup<ProductPdfMode>(
                groupValue: _mode,
                onChanged: (value) {
                  if (_busy || value == null) return;
                  setState(() => _mode = value);
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _modeTile(
                      key: const Key('pdf-mode-all'),
                      mode: ProductPdfMode.all,
                      titleKey: 'pdf_mode_all',
                      subtitle: _statusLine(loc),
                    ),
                    _modeTile(
                      key: const Key('pdf-mode-selected'),
                      mode: ProductPdfMode.selected,
                      titleKey: 'pdf_mode_selected',
                      subtitle: widget.selected.isEmpty
                          ? AppStrings.t('pdf_selected_none', loc)
                          : AppStrings.t('pdf_selected_count', loc)
                              .replaceAll('{count}', '${widget.selected.length}'),
                      enabled: widget.selected.isNotEmpty,
                    ),
                    _modeTile(
                      key: const Key('pdf-mode-category'),
                      mode: ProductPdfMode.category,
                      titleKey: 'pdf_mode_category',
                      subtitle: _statusLine(loc),
                    ),
                  ],
                ),
              ),
              if (_mode == ProductPdfMode.category) ...[
                const SizedBox(height: 4),
                DropdownButtonFormField<String>(
                  key: ValueKey<String>('pdf-category-$_categoryId'),
                  initialValue: _categoryId,
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: AppStrings.t('col_category', loc),
                    isDense: true,
                    border: const OutlineInputBorder(),
                  ),
                  items: [
                    for (final category in categories)
                      DropdownMenuItem(
                        value: category.id,
                        child: Text(
                          category.name,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _categoryId = value),
                ),
                if (_categoryId == null)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      AppStrings.t('pdf_category_missing', loc),
                      key: const Key('pdf-category-missing'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const Key('pdf-cancel'),
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: Text(AppStrings.t('cancel', loc)),
        ),
        FilledButton.icon(
          key: const Key('pdf-export-go'),
          onPressed: _canRun ? _export : null,
          icon: _busy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.download, size: 18),
          label: Text(AppStrings.t('export_pdf', loc)),
        ),
      ],
    );
  }
}
