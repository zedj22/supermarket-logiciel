// Product Excel import / export dialog (Advanced Product Export & Import).
//
// Opened from the Products screen. Export downloads every product (not just
// the visible page) as an .xlsx workbook with an Instructions sheet; import
// picks that workbook, previews every change (to update / to create /
// unchanged / invalid / duplicates, with field-level previous → new), and
// only applies after confirmation. Stock is never imported — the backend
// ignores quantity columns and this dialog says so.
//
// XLSX is the only format: a CSV has no cell types, so Excel turns barcode /
// SKU into numbers as soon as it opens one. A CSV picked by name is refused
// with an explanation instead of being uploaded.
//
// The backend enforces every rule again; this dialog only renders the
// report and never decides what is valid.
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/strings.dart';
import '../../core/widgets/status_chip.dart';
import '../../l10n/locale_provider.dart';
import '../../network/api_client.dart';
import '../../network/byte_download.dart';
import '../auth/auth_provider.dart';
import '../auth/permission_helpers.dart';
import '../pos/pos_toast.dart';
import 'products_providers.dart';

/// Only an .xlsx workbook can be imported (see the file comment above).
bool _isWorkbook(String name) => name.toLowerCase().endsWith('.xlsx');

/// Opens the import / export dialog from the Products screen.
Future<void> showProductTransferDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (_) => const ProductTransferDialog(),
  );
}

class ProductTransferDialog extends ConsumerStatefulWidget {
  const ProductTransferDialog({super.key});

  @override
  ConsumerState<ProductTransferDialog> createState() =>
      _ProductTransferDialogState();
}

class _ProductTransferDialogState extends ConsumerState<ProductTransferDialog> {
  final TextEditingController _search = TextEditingController();

  // Export state — the format is fixed to the workbook.
  static const String _format = 'xlsx';
  String _scope = 'all';
  String _status = 'active';
  bool _exportBusy = false;

  // Import state
  String? _fileName;
  Uint8List? _fileBytes;
  String? _fileError;
  bool _importBusy = false;
  Map<String, dynamic>? _report;
  String? _policyOverride;

  String _loc() => ref.read(localeProvider).flutterLocale.languageCode;

  Dio get _dio => ref.read(apiClientProvider).dio;

  bool get _canExport => ref.watch(hasPermissionProvider('export_data'));
  bool get _canImport => ref.watch(hasPermissionProvider('product_create'));
  bool get _canUpdate => ref.watch(hasPermissionProvider('product_update'));

  /// Updating is only offered when the server would allow it.
  String get _policy => _policyOverride ?? (_canUpdate ? 'update' : 'skip');

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  /// The backend error code, when the response carries one.
  static String? _errorCodeOf(DioException e) {
    final data = e.response?.data;
    if (data is Map) {
      final error = data['error'];
      if (error is Map && error['code'] is String) {
        return error['code'] as String;
      }
    }
    return null;
  }

  String _messageOf(DioException e) {
    final licenseKey = licenseErrorKeyFrom(e);
    if (licenseKey != null) return AppStrings.t(licenseKey, _loc());
    // Excel writes CSV in the Windows ANSI code page; when the file cannot
    // be decoded at all, say what to do instead of repeating the server
    // sentence in English mid-Arabic UI.
    if (_errorCodeOf(e) == 'IMPORT_ENCODING_UNSUPPORTED') {
      return AppStrings.t('pt_encoding_help', _loc());
    }
    final backend = backendErrorMessage(e);
    if (backend != null) return backend;
    if (isConnectionError(e)) {
      return AppStrings.t('network_error_retry', _loc());
    }
    return AppStrings.t('api_error_retry', _loc());
  }

  // -------------------------------------------------------------------------
  // Export
  // -------------------------------------------------------------------------

  Future<void> _export() async {
    final loc = _loc();
    setState(() => _exportBusy = true);
    try {
      final response = await _dio.post<Uint8List>(
        '/api/v1/products/export',
        data: <String, dynamic>{
          'format': _format,
          'scope': _scope,
          'status': _status,
          'locale': loc,
          if (_scope == 'filtered' && _search.text.trim().isNotEmpty)
            'search': _search.text.trim(),
        },
        options: Options(responseType: ResponseType.bytes),
      );
      final bytes = bytesOfResponse(response.data);
      final fileName = filenameFromDisposition(
        response.headers.value('content-disposition'),
        'products.$_format',
      );
      if (!mounted) return;
      final path = await FilePicker.platform.saveFile(
        dialogTitle: AppStrings.t('dt_export_run', loc),
        fileName: fileName,
        bytes: bytes,
      );
      if (!mounted || path == null) return; // cancel is neutral
      showPosToast(
        context,
        message: AppStrings.t('dt_export_success', loc),
        detail: fileName,
        kind: PosToastKind.success,
        key: const Key('product-transfer-toast'),
      );
    } on DioException catch (e) {
      if (!mounted) return;
      showPosToast(
        context,
        message: AppStrings.t('dt_export_failed', loc),
        detail: _messageOf(decodeByteErrorEnvelope(e)),
        kind: PosToastKind.error,
        key: const Key('product-transfer-toast'),
      );
    } on Object {
      if (!mounted) return;
      showPosToast(
        context,
        message: AppStrings.t('dt_export_failed', loc),
        kind: PosToastKind.error,
        key: const Key('product-transfer-toast'),
      );
    } finally {
      if (mounted) setState(() => _exportBusy = false);
    }
  }

  // -------------------------------------------------------------------------
  // Import
  // -------------------------------------------------------------------------

  Future<void> _pickFile() async {
    final loc = _loc();
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const <String>['xlsx'],
      withData: true,
    );
    if (result == null || result.files.isEmpty) return; // cancelled
    final picked = result.files.first;
    if (!mounted) return;
    if (!_isWorkbook(picked.name)) {
      // The picker filters to .xlsx, but a typed name can still be a CSV:
      // explain it here instead of uploading a file the importer cannot use.
      setState(() {
        _fileName = null;
        _fileBytes = null;
        _report = null;
        _fileError = AppStrings.t('dt_xlsx_only', loc);
      });
      return;
    }
    Uint8List? bytes = picked.bytes;
    if (bytes == null && picked.path != null) {
      try {
        bytes = await File(picked.path!).readAsBytes();
      } catch (_) {
        bytes = null;
      }
    }
    if (!mounted) return;
    setState(() {
      _fileName = picked.name;
      _fileBytes = bytes;
      _report = null;
      _fileError =
          bytes == null ? AppStrings.t('dt_no_file', loc) : null;
    });
    if (bytes != null) await _runImport(dryRun: true);
  }

  /// Preview (dry run) and apply share this one request path.
  Future<void> _runImport({required bool dryRun}) async {
    final loc = _loc();
    final name = _fileName;
    final bytes = _fileBytes;
    if (name == null || bytes == null) {
      setState(() => _fileError = AppStrings.t('dt_no_file', loc));
      return;
    }
    setState(() {
      _fileError = null;
      _importBusy = true;
    });
    try {
      final response = await _dio.post(
        '/api/v1/products/import',
        data: FormData.fromMap(<String, dynamic>{
          'file': MultipartFile.fromBytes(bytes, filename: name),
          'dry_run': dryRun ? 'true' : 'false',
          'on_conflict': _policy,
        }),
      );
      final data = response.data;
      if (!mounted) return;
      setState(() {
        _report = data is Map<String, dynamic> ? data : null;
        _importBusy = false;
      });
      if (!dryRun) {
        ref.read(productsProvider.notifier).refresh();
        showPosToast(
          context,
          message: AppStrings.t('pt_applied', loc),
          detail: AppStrings.t('dt_apply_success', loc),
          kind: PosToastKind.success,
          key: const Key('product-transfer-toast'),
        );
      }
    } on DioException catch (e) {
      if (!mounted) return;
      final message = _messageOf(e);
      setState(() {
        _importBusy = false;
        // Keep a failed preview visible under the file name: the toast
        // disappears, the encoding/file problem must not.
        if (dryRun) _fileError = message;
      });
      final rolledBack = e.response?.statusCode == 409;
      showPosToast(
        context,
        message: AppStrings.t(
          rolledBack
              ? 'pt_rolled_back'
              : (dryRun ? 'dt_preview_failed' : 'dt_apply_failed'),
          loc,
        ),
        detail: rolledBack ? null : message,
        kind: PosToastKind.error,
        key: const Key('product-transfer-toast'),
      );
    } on Object {
      if (!mounted) return;
      setState(() => _importBusy = false);
      showPosToast(
        context,
        message: AppStrings.t(
          dryRun ? 'dt_preview_failed' : 'dt_apply_failed',
          loc,
        ),
        kind: PosToastKind.error,
        key: const Key('product-transfer-toast'),
      );
    }
  }

  Future<void> _apply() async {
    final loc = _loc();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(AppStrings.t('pt_apply_confirm_title', loc)),
        content: Text(AppStrings.t('pt_apply_confirm_message', loc)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(AppStrings.t('cancel', loc)),
          ),
          FilledButton(
            key: const Key('product-transfer-confirm-apply'),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(AppStrings.t('dt_import_apply', loc)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _runImport(dryRun: false);
  }

  Future<void> _downloadErrors() async {
    final loc = _loc();
    final name = _fileName;
    final bytes = _fileBytes;
    if (name == null || bytes == null) return;
    setState(() => _importBusy = true);
    try {
      final response = await _dio.post<Uint8List>(
        '/api/v1/products/import/error-report',
        data: FormData.fromMap(<String, dynamic>{
          'file': MultipartFile.fromBytes(bytes, filename: name),
          'on_conflict': _policy,
        }),
        options: Options(responseType: ResponseType.bytes),
      );
      final fileName = filenameFromDisposition(
        response.headers.value('content-disposition'),
        'products_import_errors.xlsx',
      );
      if (!mounted) return;
      final path = await FilePicker.platform.saveFile(
        dialogTitle: AppStrings.t('pt_download_errors', loc),
        fileName: fileName,
        bytes: bytesOfResponse(response.data),
      );
      if (!mounted || path == null) return;
      showPosToast(
        context,
        message: AppStrings.t('pt_error_report_ready', loc),
        detail: fileName,
        kind: PosToastKind.success,
        key: const Key('product-transfer-toast'),
      );
    } on DioException catch (e) {
      if (!mounted) return;
      showPosToast(
        context,
        message: AppStrings.t('pt_error_report_failed', loc),
        detail: _messageOf(decodeByteErrorEnvelope(e)),
        kind: PosToastKind.error,
        key: const Key('product-transfer-toast'),
      );
    } on Object {
      if (!mounted) return;
      showPosToast(
        context,
        message: AppStrings.t('pt_error_report_failed', loc),
        kind: PosToastKind.error,
        key: const Key('product-transfer-toast'),
      );
    } finally {
      if (mounted) setState(() => _importBusy = false);
    }
  }

  // -------------------------------------------------------------------------
  // Report rendering
  // -------------------------------------------------------------------------

  static int _asInt(Object? value) => value is num ? value.toInt() : 0;

  String _fieldLabel(String field, String loc) {
    final key = 'pt_field_$field';
    final label = AppStrings.t(key, loc);
    return label == key ? field : label;
  }

  Widget _metric(String label, int value, {bool error = false}) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: error
            ? theme.colorScheme.errorContainer
            : theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
              color: error
                  ? theme.colorScheme.onErrorContainer
                  : theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            '$value',
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
              color: error
                  ? theme.colorScheme.onErrorContainer
                  : theme.colorScheme.onSurface,
            ),
          ),
        ],
      ),
    );
  }

  Widget _reportView(String loc) {
    final theme = Theme.of(context);
    final report = _report!;
    final total = _asInt(report['total_rows']);
    final updated = _asInt(report['updated']);
    final unchanged = _asInt(report['unchanged']);
    final created = _asInt(report['created']);
    final invalid = _asInt(report['invalid']);
    final duplicates = _asInt(report['duplicates']);
    final failed = _asInt(report['failed']);
    final dryRun = report['dry_run'] == true;
    final toUpdate = (updated - unchanged).clamp(0, updated);

    final rows = ((report['rows'] as List?) ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList(growable: false);

    final changes = <MapEntry<Map<String, dynamic>, Map<String, dynamic>>>[];
    for (final row in rows) {
      for (final change in ((row['changes'] as List?) ?? const [])
          .whereType<Map<String, dynamic>>()) {
        changes.add(MapEntry(row, change));
      }
    }
    final problems = rows
        .where((row) => row['action'] == 'failed')
        .toList(growable: false);

    return ListView(
      key: const Key('product-transfer-report'),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (dryRun)
              StatusChip(
                label: AppStrings.t('preview', loc),
                tone: StatusTone.info,
                dense: true,
                testKey: const Key('product-transfer-preview-chip'),
              ),
            _metric(AppStrings.t('label_total', loc), total),
            _metric(AppStrings.t('pt_to_update', loc), toUpdate),
            _metric(AppStrings.t('pt_to_create', loc), created),
            _metric(AppStrings.t('pt_unchanged', loc), unchanged),
            _metric(
              AppStrings.t('pt_invalid', loc),
              invalid,
              error: invalid > 0,
            ),
            _metric(
              AppStrings.t('pt_duplicates', loc),
              duplicates,
              error: duplicates > 0,
            ),
            if (report['applied'] == true && failed == 0)
              StatusChip(
                label: AppStrings.t('pt_applied', loc),
                tone: StatusTone.success,
                dense: true,
                testKey: const Key('product-transfer-applied-chip'),
              ),
          ],
        ),
        const SizedBox(height: 16),
        Text(
          AppStrings.t('pt_changes_title', loc),
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 6),
        if (changes.isEmpty)
          Text(
            AppStrings.t('pt_no_changes', loc),
            key: const Key('product-transfer-no-changes'),
            style: theme.textTheme.bodySmall,
          )
        else ...[
          _changesHeader(loc),
          for (final entry in changes.take(400))
            _changeRow(entry.key, entry.value, loc),
          if (changes.length > 400)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '${changes.length - 400} …',
                style: theme.textTheme.bodySmall,
              ),
            ),
        ],
        if (problems.isNotEmpty) ...[
          const SizedBox(height: 16),
          Text(
            AppStrings.t('pt_problems_title', loc),
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
              color: theme.colorScheme.error,
            ),
          ),
          const SizedBox(height: 6),
          for (final row in problems)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(
                '#${row['row']} · ${row['name'] ?? row['barcode'] ?? ''} — '
                '${((row['messages'] as List?) ?? const []).whereType<String>().join(' · ')}',
                key: Key('product-transfer-problem-${row['row']}'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
        ],
        if (((report['warnings'] as List?) ?? const []).isNotEmpty) ...[
          const SizedBox(height: 12),
          for (final warning in ((report['warnings'] as List?) ?? const [])
              .whereType<String>())
            Text(
              '${AppStrings.t('warning', loc)}: $warning',
              style: theme.textTheme.bodySmall,
            ),
        ],
      ],
    );
  }

  Widget _changesHeader(String loc) {
    final style = Theme.of(context).textTheme.labelSmall?.copyWith(
      fontWeight: FontWeight.w700,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(
            flex: 3,
            child: Text(AppStrings.t('products', loc), style: style),
          ),
          Expanded(
            flex: 2,
            child: Text(AppStrings.t('pt_field', loc), style: style),
          ),
          Expanded(
            flex: 3,
            child: Text(AppStrings.t('pt_previous', loc), style: style),
          ),
          Expanded(
            flex: 3,
            child: Text(AppStrings.t('pt_new', loc), style: style),
          ),
        ],
      ),
    );
  }

  Widget _changeRow(
    Map<String, dynamic> row,
    Map<String, dynamic> change,
    String loc,
  ) {
    final theme = Theme.of(context);
    final style = theme.textTheme.bodySmall;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 3),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: theme.dividerColor, width: 0.5),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            flex: 3,
            child: Text(
              '${row['name'] ?? row['barcode'] ?? ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
          Expanded(
            flex: 2,
            child: Text(
              _fieldLabel('${change['field'] ?? ''}', loc),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
          Expanded(
            flex: 3,
            child: Text(
              '${change['previous'] ?? ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
          Expanded(
            flex: 3,
            child: Text(
              '${change['new'] ?? ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style?.copyWith(
                color: theme.colorScheme.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------------------
  // Tabs
  // -------------------------------------------------------------------------

  Widget _exportTab(String loc) {
    final theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          AppStrings.t('pt_export_desc', loc),
          style: theme.textTheme.bodyMedium,
        ),
        const SizedBox(height: 16),
        Wrap(
          spacing: 12,
          runSpacing: 12,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: 200,
              child: InputDecorator(
                key: const Key('pt-format'),
                decoration: InputDecoration(
                  labelText: AppStrings.t('dt_export_format', loc),
                  isDense: true,
                  border: const OutlineInputBorder(),
                ),
                child: Text(
                  AppStrings.t('dt_format_xlsx', loc),
                  key: const Key('pt-format-xlsx'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            SizedBox(
              width: 220,
              child: DropdownButtonFormField<String>(
                key: ValueKey<String>('pt-scope-$_scope'),
                initialValue: _scope,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: AppStrings.t('dt_export_scope', loc),
                  isDense: true,
                  border: const OutlineInputBorder(),
                ),
                items: [
                  DropdownMenuItem(
                    value: 'all',
                    child: Text(AppStrings.t('dt_export_scope_all', loc)),
                  ),
                  DropdownMenuItem(
                    value: 'filtered',
                    child:
                        Text(AppStrings.t('dt_export_scope_filtered', loc)),
                  ),
                ],
                onChanged: (value) {
                  if (value != null) setState(() => _scope = value);
                },
              ),
            ),
            SizedBox(
              width: 150,
              child: DropdownButtonFormField<String>(
                key: ValueKey<String>('pt-status-$_status'),
                initialValue: _status,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: AppStrings.t('status', loc),
                  isDense: true,
                  border: const OutlineInputBorder(),
                ),
                items: [
                  DropdownMenuItem(
                    value: 'active',
                    child: Text(AppStrings.t('active', loc)),
                  ),
                  DropdownMenuItem(
                    value: 'archived',
                    child: Text(AppStrings.t('archived', loc)),
                  ),
                  DropdownMenuItem(
                    value: 'all',
                    child: Text(AppStrings.t('all', loc)),
                  ),
                ],
                onChanged: (value) {
                  if (value != null) setState(() => _status = value);
                },
              ),
            ),
            if (_scope == 'filtered')
              SizedBox(
                width: 240,
                child: TextField(
                  key: const Key('product-transfer-search'),
                  controller: _search,
                  decoration: InputDecoration(
                    labelText: AppStrings.t('search', loc),
                    isDense: true,
                    border: const OutlineInputBorder(),
                    prefixIcon: const Icon(Icons.search, size: 18),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 20),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: FilledButton.icon(
            key: const Key('product-transfer-export-go'),
            onPressed: _exportBusy ? null : _export,
            icon: _exportBusy
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.download),
            label: Text(AppStrings.t('dt_export_run', loc)),
          ),
        ),
      ],
    );
  }

  Widget _importTab(String loc) {
    final theme = Theme.of(context);
    final report = _report;
    final invalid =
        report == null ? 0 : _asInt(report['invalid']) + _asInt(report['duplicates']);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                AppStrings.t('pt_import_desc', loc),
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton.tonalIcon(
                    key: const Key('product-transfer-pick'),
                    onPressed: _importBusy ? null : _pickFile,
                    icon: const Icon(Icons.folder_open),
                    label: Text(AppStrings.t('pt_choose_file', loc)),
                  ),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 320),
                    child: Text(
                      _fileName ?? AppStrings.t('pt_workbook', loc),
                      key: const Key('product-transfer-file'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _fileName == null
                          ? theme.textTheme.bodySmall
                          : theme.textTheme.bodyMedium
                              ?.copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                  if (_canUpdate)
                    SizedBox(
                      width: 230,
                      child: DropdownButtonFormField<String>(
                        key: ValueKey<String>('pt-policy-$_policy'),
                        initialValue: _policy,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: AppStrings.t('dt_import_policy', loc),
                          isDense: true,
                          border: const OutlineInputBorder(),
                        ),
                        items: [
                          DropdownMenuItem(
                            value: 'update',
                            child:
                                Text(AppStrings.t('dt_policy_update', loc)),
                          ),
                          DropdownMenuItem(
                            value: 'skip',
                            child: Text(AppStrings.t('dt_policy_skip', loc)),
                          ),
                          DropdownMenuItem(
                            value: 'reject',
                            child:
                                Text(AppStrings.t('dt_policy_reject', loc)),
                          ),
                        ],
                        onChanged: (value) {
                          if (value != null) {
                            setState(() => _policyOverride = value);
                            if (_fileBytes != null) {
                              _runImport(dryRun: true);
                            }
                          }
                        },
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                AppStrings.t('pt_preview_hint', loc),
                key: const Key('product-transfer-hint'),
                style: theme.textTheme.bodySmall,
              ),
              if (_fileError != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    _fileError!,
                    key: const Key('product-transfer-error'),
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ),
            ],
          ),
        ),
        if (_importBusy) const LinearProgressIndicator(minHeight: 3),
        Expanded(
          child: report == null
              ? Center(
                  child: Text(
                    AppStrings.t('dt_import_file', loc),
                    key: const Key('product-transfer-empty'),
                    style: theme.textTheme.bodySmall,
                  ),
                )
              : _reportView(loc),
        ),
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              if (invalid > 0)
                OutlinedButton.icon(
                  key: const Key('product-transfer-errors'),
                  onPressed: _importBusy ? null : _downloadErrors,
                  icon: const Icon(Icons.error_outline, size: 18),
                  label: Text(AppStrings.t('pt_download_errors', loc)),
                ),
              const Spacer(),
              TextButton(
                onPressed: _importBusy
                    ? null
                    : () => Navigator.of(context).pop(),
                child: Text(AppStrings.t('close', loc)),
              ),
              const SizedBox(width: 8),
              FilledButton(
                key: const Key('product-transfer-apply'),
                onPressed: _importBusy || report == null ? null : _apply,
                child: Text(AppStrings.t('dt_import_apply', loc)),
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final media = MediaQuery.sizeOf(context);
    final width = media.width < 960 ? media.width - 32 : 920.0;
    final height = media.height < 720 ? media.height - 32 : 680.0;

    final tabs = <Widget>[
      if (_canExport)
        Tab(
          key: const Key('product-transfer-tab-export'),
          text: AppStrings.t('dt_export_title', loc),
        ),
      if (_canImport)
        Tab(
          key: const Key('product-transfer-tab-import'),
          text: AppStrings.t('dt_import_title', loc),
        ),
    ];
    final views = <Widget>[
      if (_canExport) _exportTab(loc),
      if (_canImport) _importTab(loc),
    ];

    if (tabs.isEmpty) {
      return Dialog(
        child: SizedBox(
          width: width,
          height: 180,
          child: Center(
            child: Text(
              AppStrings.t('permission_denied', loc),
              key: const Key('product-transfer-denied'),
            ),
          ),
        ),
      );
    }

    return Dialog(
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: width,
        height: height,
        child: DefaultTabController(
          length: tabs.length,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 0),
                child: Row(
                  children: [
                    Icon(
                      Icons.table_view_outlined,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        AppStrings.t('pt_title', loc),
                        key: const Key('product-transfer-title'),
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      key: const Key('product-transfer-close'),
                      tooltip: AppStrings.t('close', loc),
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              ),
              TabBar(tabs: tabs),
              Expanded(child: TabBarView(children: views)),
            ],
          ),
        ),
      ),
    );
  }
}
