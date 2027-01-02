// Complete business backup & cross-PC restore (.kposbackup).
//
// Isolated screen under Settings.  It calls only the additive
// `/api/v1/business-backups` endpoints; the existing backup surface and
// every business workflow are untouched.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/colors.dart';
import '../../core/strings.dart';
import '../../core/widgets/page_title.dart';
import '../../l10n/locale_provider.dart';
import '../auth/permission_helpers.dart';
import '../settings/backup_models.dart' show formatBytes;
import '../settings/backup_provider.dart' show backupRestoreScope;
import 'business_backup_models.dart';
import 'business_backup_provider.dart';

class BusinessBackupScreen extends ConsumerStatefulWidget {
  const BusinessBackupScreen({super.key});

  @override
  ConsumerState<BusinessBackupScreen> createState() =>
      _BusinessBackupScreenState();
}

class _BusinessBackupScreenState extends ConsumerState<BusinessBackupScreen> {
  final _description = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  final _restorePassword = TextEditingController();

  String? _folder;
  String? _savedPath;
  String? _localErrorKey;
  PickedBackupFile? _pickedFile;
  bool _acknowledged = false;

  @override
  void initState() {
    super.initState();
    Future.microtask(() async {
      if (!ref.read(hasPermissionProvider(backupRestoreScope))) return;
      if (!mounted) return;
      await ref.read(businessBackupProvider.notifier).load();
    });
  }

  @override
  void dispose() {
    _description.dispose();
    _password.dispose();
    _confirm.dispose();
    _restorePassword.dispose();
    super.dispose();
  }

  String _loc() => ref.read(localeProvider).flutterLocale.languageCode;

  Future<void> _chooseFolder() async {
    final picker = ref.read(backupDirectoryPickerProvider);
    final path = await picker(AppStrings.t('business_backup_choose_folder', _loc()));
    if (!mounted || path == null || path.isEmpty) return;
    setState(() => _folder = path);
  }

  Future<void> _create() async {
    final password = _password.text;
    if (password.length < minBackupPasswordLength) {
      setState(() => _localErrorKey = 'business_backup_password_too_short');
      return;
    }
    if (password != _confirm.text) {
      setState(() => _localErrorKey = 'business_backup_password_mismatch');
      return;
    }
    if (_folder == null || _folder!.isEmpty) {
      setState(() => _localErrorKey = 'business_backup_folder_required');
      return;
    }
    setState(() {
      _localErrorKey = null;
      _savedPath = null;
    });
    final created = await ref.read(businessBackupProvider.notifier).createBackup(
          password: password,
          description: _description.text.trim(),
        );
    if (!mounted || created == null) return;
    try {
      final writer = ref.read(backupFileWriterProvider);
      final saved = await writer(
        directory: _folder!,
        fileName: created.filename,
        bytes: created.bytes,
      );
      if (!mounted) return;
      setState(() => _savedPath = saved);
    } on Object {
      if (!mounted) return;
      setState(() => _localErrorKey = 'business_backup_create_failed');
    }
  }

  Future<void> _pickFile() async {
    final picker = ref.read(backupFilePickerProvider);
    final picked = await picker(AppStrings.t('business_backup_pick_file', _loc()));
    if (!mounted || picked == null) return;
    setState(() {
      _pickedFile = picked;
      _acknowledged = false;
      _localErrorKey = null;
    });
    ref.read(businessBackupProvider.notifier).resetPreview();
  }

  Future<void> _verify() async {
    if (_pickedFile == null || !_pickedFile!.usable) {
      setState(() => _localErrorKey = 'business_backup_file_required');
      return;
    }
    if (_restorePassword.text.isEmpty) {
      setState(() => _localErrorKey = 'business_backup_password_required');
      return;
    }
    setState(() {
      _localErrorKey = null;
      _acknowledged = false;
    });
    await ref.read(businessBackupProvider.notifier).inspectFile(
          file: _pickedFile!,
          password: _restorePassword.text,
        );
    if (!mounted) return;
    final preview = ref.read(businessBackupProvider).inspect;
    if (preview != null && preview.schemaCompatible == false) {
      setState(() => _localErrorKey = 'business_backup_incompatible_schema');
    }
  }

  Future<void> _restore() async {
    final loc = _loc();
    final state = ref.read(businessBackupProvider);
    final preview = state.inspect;
    if (_pickedFile == null ||
        preview == null ||
        !preview.canRestore ||
        !_acknowledged) {
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('business-restore-dialog'),
        title: Text(AppStrings.t('business_backup_confirm_title', loc)),
        content: Text(
          '${AppStrings.t('business_backup_warning', loc)}\n\n'
          '${AppStrings.t('business_backup_confirm_replace', loc)}\n\n'
          '${preview.filename}',
        ),
        actions: [
          TextButton(
            key: const Key('business-restore-dialog-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(AppStrings.t('cancel', loc)),
          ),
          FilledButton(
            key: const Key('business-restore-dialog-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(AppStrings.t('business_backup_restore_button', loc)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await ref.read(businessBackupProvider.notifier).restoreFile(
          file: _pickedFile!,
          password: _restorePassword.text,
        );
  }

  @override
  Widget build(BuildContext context) {
    final loc = ref.watch(localeProvider).flutterLocale.languageCode;
    final canManage = ref.watch(hasPermissionProvider(backupRestoreScope));
    final state = ref.watch(businessBackupProvider);
    final theme = Theme.of(context);

    if (!canManage) {
      return Center(
        child: Text(
          AppStrings.t('permission_denied', loc),
          key: const Key('business-backup-denied'),
        ),
      );
    }

    return SingleChildScrollView(
      key: const Key('business-backup-screen'),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PageTitle(
            title: AppStrings.t('business_backup_title', loc),
            titleKey: const Key('business-backup-title'),
            trailing: OutlinedButton.icon(
              key: const Key('business-backup-refresh'),
              onPressed: state.busy
                  ? null
                  : () => ref.read(businessBackupProvider.notifier).load(),
              icon: const Icon(Icons.refresh),
              label: Text(AppStrings.t('business_backup_refresh', loc)),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            AppStrings.t('business_backup_subtitle', loc),
            key: const Key('business-backup-subtitle'),
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: 8),
          Text(
            AppStrings.t('business_backup_license_note', loc),
            key: const Key('business-backup-license-note'),
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 12),
          _createCard(theme, loc, state),
          const SizedBox(height: 16),
          _restoreCard(theme, loc, state),
          if (state.items.isNotEmpty) ...[
            const SizedBox(height: 16),
            _catalogueCard(theme, loc, state),
          ],
          const SizedBox(height: 24),
        ],
      ),
    );
  }

  Widget _errorBanner(ThemeData theme, String? text, {required Key key}) {
    if (text == null || text.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.error_outline, size: 18, color: theme.colorScheme.error),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              key: key,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _createCard(
    ThemeData theme,
    String loc,
    BusinessBackupState state,
  ) {
    const createErrorKeys = <String>{
      'business_backup_password_too_short',
      'business_backup_password_mismatch',
      'business_backup_folder_required',
      'business_backup_create_failed',
    };
    final errorText = _localErrorKey != null &&
            createErrorKeys.contains(_localErrorKey)
        ? AppStrings.t(_localErrorKey!, loc)
        : state.lastErrorKey == 'business_backup_create_failed'
            ? state.errorMessage
            : null;
    final created = state.created;
    return Card(
      key: const Key('business-backup-create-card'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              AppStrings.t('business_backup_create_section', loc),
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('business-backup-description'),
              controller: _description,
              enabled: !state.busy,
              maxLength: 500,
              decoration: InputDecoration(
                labelText: AppStrings.t('business_backup_description', loc),
              ),
            ),
            TextField(
              key: const Key('business-backup-password'),
              controller: _password,
              enabled: !state.busy,
              obscureText: true,
              decoration: InputDecoration(
                labelText: AppStrings.t('business_backup_password', loc),
                helperText: AppStrings.t('business_backup_password_hint', loc),
                helperMaxLines: 3,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const Key('business-backup-password-confirm'),
              controller: _confirm,
              enabled: !state.busy,
              obscureText: true,
              decoration: InputDecoration(
                labelText: AppStrings.t('business_backup_password_confirm', loc),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${AppStrings.t('business_backup_folder', loc)}: '
                    '${_folder ?? AppStrings.t('business_backup_no_folder', loc)}',
                    key: const Key('business-backup-folder'),
                    style: theme.textTheme.bodySmall,
                  ),
                ),
                OutlinedButton.icon(
                  key: const Key('business-backup-choose-folder'),
                  onPressed: state.busy ? null : _chooseFolder,
                  icon: const Icon(Icons.folder_open, size: 18),
                  label: Text(AppStrings.t('business_backup_choose_folder', loc)),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (state.createBusy)
              Row(
                key: const Key('business-backup-progress'),
                children: [
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      AppStrings.t('business_backup_creating', loc),
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                ],
              )
            else
              FilledButton.icon(
                key: const Key('business-backup-create'),
                onPressed: state.busy ? null : _create,
                icon: const Icon(Icons.lock_outline),
                label: Text(AppStrings.t('business_backup_create_button', loc)),
              ),
            _errorBanner(
              theme,
              errorText,
              key: const Key('business-backup-error'),
            ),
            if (created != null && _savedPath != null)
              Padding(
                padding: const EdgeInsets.only(top: 14),
                child: Container(
                  key: const Key('business-backup-result'),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.success.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        AppStrings.t('business_backup_created_title', loc),
                        style: theme.textTheme.titleSmall,
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '${AppStrings.t('business_backup_saved_to', loc)}: '
                        '$_savedPath',
                        key: const Key('business-backup-saved-path'),
                        style: theme.textTheme.bodySmall,
                      ),
                      Text(
                        '${AppStrings.t('business_backup_file_size', loc)}: '
                        '${formatBytes(created.summary.size)}',
                        style: theme.textTheme.bodySmall,
                      ),
                      Text(
                        '${AppStrings.t('business_backup_created_at', loc)}: '
                        '${formatBackupTimestamp(created.summary.createdAt)}',
                        style: theme.textTheme.bodySmall,
                      ),
                      Text(
                        AppStrings.t('business_backup_integrity_ok', loc),
                        key: const Key('business-backup-integrity'),
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _restoreCard(
    ThemeData theme,
    String loc,
    BusinessBackupState state,
  ) {
    final preview = state.inspect;
    final restoreError = _localErrorKey != null &&
            _localErrorKey!.startsWith('business_backup_') &&
            _localErrorKey != 'business_backup_create_failed' &&
            _localErrorKey != 'business_backup_password_too_short' &&
            _localErrorKey != 'business_backup_password_mismatch' &&
            _localErrorKey != 'business_backup_folder_required'
        ? AppStrings.t(_localErrorKey!, loc)
        : (state.lastErrorKey != null &&
                state.lastErrorKey != 'business_backup_create_failed')
            ? state.errorMessage
            : null;
    final result = state.restoreResult;
    return Card(
      key: const Key('business-backup-restore-card'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              AppStrings.t('business_backup_restore_section', loc),
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: Text(
                    _pickedFile?.name ??
                        AppStrings.t('business_backup_no_file', loc),
                    key: const Key('business-restore-filename'),
                    style: theme.textTheme.bodySmall,
                  ),
                ),
                OutlinedButton.icon(
                  key: const Key('business-restore-pick'),
                  onPressed: state.busy ? null : _pickFile,
                  icon: const Icon(Icons.attach_file, size: 18),
                  label: Text(AppStrings.t('business_backup_pick_file', loc)),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('business-restore-password'),
              controller: _restorePassword,
              enabled: !state.busy,
              obscureText: true,
              decoration: InputDecoration(
                labelText: AppStrings.t('business_backup_password', loc),
              ),
            ),
            const SizedBox(height: 12),
            if (state.inspectBusy || state.restoreBusy)
              Row(
                key: const Key('business-restore-progress'),
                children: [
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      AppStrings.t(
                        state.restoreBusy
                            ? 'business_backup_restoring'
                            : 'business_backup_verifying',
                        loc,
                      ),
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                ],
              )
            else
              FilledButton.icon(
                key: const Key('business-restore-verify'),
                onPressed: state.busy ? null : _verify,
                icon: const Icon(Icons.verified_outlined),
                label: Text(AppStrings.t('business_backup_verify', loc)),
              ),
            if (preview != null) _previewBox(theme, loc, preview),
            _errorBanner(
              theme,
              restoreError,
              key: const Key('business-restore-error'),
            ),
            if (preview != null) ...[
              const SizedBox(height: 12),
              Text(
                AppStrings.t('business_backup_warning', loc),
                key: const Key('business-restore-warning'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: AppColors.error,
                  fontWeight: FontWeight.w600,
                ),
              ),
              CheckboxListTile(
                key: const Key('business-restore-ack'),
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _acknowledged,
                onChanged: state.busy
                    ? null
                    : (value) => setState(() => _acknowledged = value ?? false),
                title: Text(
                  AppStrings.t('business_backup_ack', loc),
                  style: theme.textTheme.bodySmall,
                ),
              ),
              FilledButton.icon(
                key: const Key('business-restore-confirm'),
                style: FilledButton.styleFrom(
                  backgroundColor: theme.colorScheme.error,
                ),
                onPressed: state.busy ||
                        !preview.canRestore ||
                        !_acknowledged
                    ? null
                    : _restore,
                icon: const Icon(Icons.settings_backup_restore),
                label: Text(
                  AppStrings.t('business_backup_restore_button', loc),
                ),
              ),
            ],
            if (result != null)
              Padding(
                padding: const EdgeInsets.only(top: 14),
                child: Container(
                  key: const Key('business-restore-result'),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.success.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        AppStrings.t('business_backup_restore_success', loc),
                        style: theme.textTheme.titleSmall,
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '${AppStrings.t('business_backup_safety_backup', loc)}: '
                        '${result.safetyBackupFilename}',
                        key: const Key('business-restore-safety'),
                        style: theme.textTheme.bodySmall,
                      ),
                      Text(
                        '${AppStrings.t('business_backup_assets_restored', loc)}: '
                        '${result.assetsRestored}',
                        style: theme.textTheme.bodySmall,
                      ),
                      Text(
                        AppStrings.t('business_backup_relogin', loc),
                        key: const Key('business-restore-relogin'),
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _previewBox(ThemeData theme, String loc, BusinessBackupInspect p) {
    Widget row(String labelKey, String value, {Key? key}) => Padding(
          padding: const EdgeInsets.only(top: 3),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 190,
                child: Text(
                  AppStrings.t(labelKey, loc),
                  style: theme.textTheme.bodySmall,
                ),
              ),
              Expanded(
                child: Text(
                  value,
                  key: key,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        );
    return Container(
      key: const Key('business-restore-preview'),
      margin: const EdgeInsets.only(top: 14),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            AppStrings.t('business_backup_preview_title', loc),
            style: theme.textTheme.titleSmall,
          ),
          const SizedBox(height: 4),
          row(
            'business_backup_source_version',
            p.appVersion ?? '—',
            key: const Key('business-restore-app-version'),
          ),
          row(
            'business_backup_backup_date',
            formatBackupTimestamp(p.createdAt),
            key: const Key('business-restore-date'),
          ),
          row(
            'business_backup_business_name',
            p.businessName.isEmpty ? '—' : p.businessName,
            key: const Key('business-restore-business-name'),
          ),
          row(
            'business_backup_products',
            formatBackupCount(p.counts['products']),
            key: const Key('business-restore-count-products'),
          ),
          row(
            'business_backup_sales',
            formatBackupCount(p.counts['sales']),
            key: const Key('business-restore-count-sales'),
          ),
          row(
            'business_backup_purchases',
            formatBackupCount(p.counts['purchases']),
            key: const Key('business-restore-count-purchases'),
          ),
          row(
            'business_backup_customers',
            formatBackupCount(p.counts['customers']),
            key: const Key('business-restore-count-customers'),
          ),
          row(
            'business_backup_suppliers',
            formatBackupCount(p.counts['suppliers']),
            key: const Key('business-restore-count-suppliers'),
          ),
          row(
            'business_backup_assets',
            '${p.assetCount}',
            key: const Key('business-restore-assets'),
          ),
          const SizedBox(height: 8),
          Text(
            AppStrings.t('business_backup_impact', loc),
            key: const Key('business-restore-impact'),
            style: theme.textTheme.bodySmall,
          ),
          if (p.migrationRequired)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                AppStrings.t('business_backup_migration_note', loc),
                key: const Key('business-restore-migration'),
                style: theme.textTheme.bodySmall,
              ),
            ),
          for (final warning in p.warnings)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                warning,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: AppColors.warning,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _catalogueCard(
    ThemeData theme,
    String loc,
    BusinessBackupState state,
  ) {
    return Card(
      key: const Key('business-backup-catalogue'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              AppStrings.t('business_backup_summary_line', loc),
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            for (final item in state.items)
              ListTile(
                key: Key('business-backup-item-${item.id}'),
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.inventory_2_outlined, size: 20),
                title: Text(
                  item.filename,
                  style: theme.textTheme.bodySmall,
                ),
                subtitle: Text(
                  '${formatBackupTimestamp(item.createdAt)} · '
                  '${formatBytes(item.size)}'
                  '${item.description.isEmpty ? '' : ' · ${item.description}'}',
                  style: theme.textTheme.bodySmall,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
