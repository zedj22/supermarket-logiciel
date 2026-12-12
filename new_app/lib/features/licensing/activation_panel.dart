import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/colors.dart';
import '../../core/strings.dart';
import '../../theme/app_theme.dart';
import 'activation_qr_import.dart';
import 'license_providers.dart';
import 'request_code_qr_dialog.dart';

/// The Lifetime activation surface (Phase L2-C), embedded in the
/// pre-login [LicensingScreen]: generates and shows the activation
/// request code (with copy-to-clipboard), accepts the signed `SMP1.…`
/// code, submits it through `POST /api/v1/license/activate`, and renders
/// every outcome with the localization key carried by the actual backend
/// error — success, invalid code/signature, wrong machine, unknown key,
/// already activated, rate limited and network/server failures.
///
/// Phase L2-E adds a second way to *provide* the same signed code: the
/// code can be read from a QR image the owner saved on this computer
/// (PNG/JPG, decoded locally, offline) and is then placed in the very
/// same field and submitted by the very same button. The manual entry, the
/// request-code QR, the fingerprint and the verification flow are
/// untouched.
///
/// The backend remains the enforcement authority; this panel only asks,
/// reports and refreshes. Layout stays direction-agnostic so Arabic RTL
/// mirrors correctly.
class ActivationPanel extends ConsumerStatefulWidget {
  const ActivationPanel({super.key, required this.licensed});

  /// True when the current snapshot already reports a verified Lifetime
  /// license — rendered as the "already activated" state above the form.
  final bool licensed;

  @override
  ConsumerState<ActivationPanel> createState() => _ActivationPanelState();
}

class _ActivationPanelState extends ConsumerState<ActivationPanel> {
  final TextEditingController _codeController = TextEditingController();

  /// The picked QR image, shown as a small preview when it could be read.
  Uint8List? _imagePreview;

  /// File name of [_imagePreview] (diagnostics for the operator only).
  String? _imageName;

  /// Localization key of the last import outcome, resolved at build time
  /// so the sentence follows the current locale.
  String? _importMessageKey;

  /// The exact code read from the last image — cleared as soon as the
  /// field no longer holds it.
  String? _importedCode;

  /// True while the file dialog is open or the image is being decoded.
  bool _importing = false;

  @override
  void initState() {
    super.initState();
    // First mount: know the current status (best-effort) and make sure a
    // request code is on screen without requiring a tap. Every step is
    // guarded — a disposed widget or an unreachable server must not
    // surface as an unhandled error.
    Future<void>(() async {
      if (!mounted) return;
      final controller = ref.read(activationControllerProvider.notifier);
      if (ref.read(licenseSnapshotProvider) == null) {
        await controller.ensureStatus();
      }
      if (!mounted) return;
      if (!ref.read(activationControllerProvider).hasRequest) {
        await controller.requestCode();
      }
    });
  }

  @override
  void dispose() {
    _codeController.dispose();
    super.dispose();
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    final loc = Localizations.localeOf(context).languageCode;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 2),
        content: Text(
          AppStrings.t('license_activation_copied', loc),
          key: const Key('license-activation-copied-snack'),
        ),
      ),
    );
  }

  Future<void> _submit(ActivationState state) async {
    final accepted = await ref
        .read(activationControllerProvider.notifier)
        .activate(_codeController.text);
    if (!mounted) return;
    if (accepted) {
      _codeController.clear();
      setState(() {
        _importedCode = null;
        _importMessageKey = null;
        _imagePreview = null;
        _imageName = null;
      });
    }
  }

  String _loc() => Localizations.localeOf(context).languageCode;

  /// The localization key for one decoding failure.
  String _failureKey(ActivationQrFailure failure) => switch (failure) {
    ActivationQrFailure.unreadableImage =>
      'license_activation_qr_import_unreadable',
    ActivationQrFailure.noCode => 'license_activation_qr_import_no_code',
    ActivationQrFailure.unreadableCode =>
      'license_activation_qr_import_unreadable_code',
    ActivationQrFailure.notActivationCode =>
      'license_activation_qr_import_not_activation',
  };

  /// Places exactly [code] in the activation field, ready to be submitted
  /// by the existing Activate button. Nothing is activated here: an image
  /// never triggers a submission on its own.
  void _acceptCode(String code) {
    _codeController.text = code;
    setState(() {
      _importedCode = code;
      _importMessageKey = 'license_activation_qr_import_ready';
    });
  }

  /// Asks the owner which code to use when the image holds several QR
  /// symbols. Only real activation codes are selectable; cancelling keeps
  /// the field as it was.
  Future<String?> _chooseActivationCode(List<String> payloads, String loc) {
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('license-activation-qr-choice'),
        title: Text(
          AppStrings.t('license_activation_qr_import_ambiguous_title', loc),
        ),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  AppStrings.t(
                    'license_activation_qr_import_ambiguous_body',
                    loc,
                  ),
                ),
                const SizedBox(height: 12),
                for (var index = 0; index < payloads.length; index++)
                  _QrChoiceTile(
                    payload: payloads[index],
                    index: index,
                    loc: loc,
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            key: const Key('license-activation-qr-choice-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(
              AppStrings.t(
                'license_activation_qr_import_ambiguous_cancel',
                loc,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Opens the picker, decodes the chosen image on this machine and hands
  /// the resulting activation code to the existing field.
  Future<void> _importQrImage() async {
    if (_importing) return;
    if (ref.read(activationControllerProvider).phase ==
        ActivationPhase.submitting) {
      return;
    }
    final loc = _loc();
    setState(() {
      _importing = true;
      _importMessageKey = null;
    });
    try {
      final picked = await ref.read(activationQrImagePickerProvider)(
        dialogTitle: AppStrings.t('license_activation_qr_import_dialog', loc),
      );
      if (!mounted) return;
      if (picked == null) return; // the owner cancelled: neutral

      setState(() {
        _imagePreview = picked.bytes;
        _imageName = picked.name;
        _importedCode = null;
      });

      if (!isSupportedActivationQrFileName(picked.name)) {
        setState(
          () => _importMessageKey = 'license_activation_qr_import_unsupported',
        );
        return;
      }

      final outcome = interpretActivationQrPayloads(
        decodeActivationQrPayloads(picked.bytes),
      );
      if (!mounted) return;
      switch (outcome) {
        case ActivationQrCode(:final code):
          _acceptCode(code);
        case ActivationQrAmbiguous(:final payloads):
          setState(() => _importing = false);
          final chosen = await _chooseActivationCode(payloads, loc);
          if (!mounted) return;
          if (chosen != null && chosen.isNotEmpty) {
            _acceptCode(chosen);
          }
        case ActivationQrError(:final failure):
          setState(() => _importMessageKey = _failureKey(failure));
      }
    } on ActivationQrImageException catch (error) {
      if (mounted) {
        setState(() => _importMessageKey = _failureKey(error.failure));
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _importMessageKey = 'license_activation_qr_import_unreadable',
        );
      }
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final loc = Localizations.localeOf(context).languageCode;
    final state = ref.watch(activationControllerProvider);
    final submitting = state.phase == ActivationPhase.submitting;
    final requesting = state.phase == ActivationPhase.requesting;
    final failure = state.phase == ActivationPhase.failure;
    final success = state.phase == ActivationPhase.success;
    final importDisabled = submitting || _importing;

    return Card(
      key: const Key('license-activation-panel'),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: theme.dividerColor.withValues(alpha: 0.6)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.add_task, color: theme.colorScheme.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    AppStrings.t('license_activation_title', loc),
                    key: const Key('license-activation-title'),
                    style: theme.textTheme.titleMedium,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              AppStrings.t('license_activation_intro', loc),
              key: const Key('license-activation-intro'),
              style: AppTheme.secondary(theme),
            ),
            if (widget.licensed) ...[
              const SizedBox(height: 12),
              _NoticeBox(
                color: AppColors.success,
                icon: Icons.verified,
                text: AppStrings.t('license_activation_already', loc),
                textKey: const Key('license-activation-already'),
              ),
            ],
            const SizedBox(height: 16),
            // ---- Request code (generated, copyable) --------------------
            if (requesting && !state.hasRequest)
              const Center(
                child: Padding(
                  padding: EdgeInsets.all(8),
                  child: CircularProgressIndicator(
                    key: Key('license-activation-request-progress'),
                  ),
                ),
              )
            else ...[
              SizedBox(
                height: 40,
                child: ElevatedButton.icon(
                  key: const Key('license-activation-request-button'),
                  onPressed: requesting
                      ? null
                      : () => ref
                            .read(activationControllerProvider.notifier)
                            .requestCode(),
                  icon: const Icon(Icons.manage_search),
                  label: Text(AppStrings.t('license_activation_request', loc)),
                ),
              ),
              if (state.hasRequest) ...[
                const SizedBox(height: 12),
                _CopyableRow(
                  label: AppStrings.t('license_activation_request_label', loc),
                  labelKey: const Key('license-activation-request-label'),
                  value: state.requestCode!,
                  valueKey: const Key('license-activation-request-code'),
                  copyKey: const Key('license-activation-copy-request'),
                  onPressed: () => _copy(state.requestCode!),
                ),
                // Phase L2-D: the same request code as a scannable QR
                // symbol. Additive — the code above, its copy action and
                // the request flow are untouched.
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    key: const Key('license-activation-qr-button'),
                    onPressed: () => showRequestCodeQrDialog(
                      context,
                      requestCode: state.requestCode!,
                    ),
                    icon: const Icon(Icons.qr_code_2, size: 18),
                    label: Text(
                      AppStrings.t('license_activation_qr', loc),
                      key: const Key('license-activation-qr-label'),
                    ),
                  ),
                ),
                if (state.fingerprintDisplayCode != null) ...[
                  const SizedBox(height: 8),
                  _CopyableRow(
                    label: AppStrings.t(
                      'license_activation_fingerprint_label',
                      loc,
                    ),
                    labelKey: const Key('license-activation-fingerprint-label'),
                    value: state.fingerprintDisplayCode!,
                    valueKey: const Key('license-activation-fingerprint'),
                    copyKey: const Key('license-activation-copy-fingerprint'),
                    onPressed: () => _copy(state.fingerprintDisplayCode!),
                  ),
                ],
              ],
            ],
            const SizedBox(height: 16),
            // ---- Signed activation code entry --------------------------
            TextField(
              key: const Key('license-activation-input'),
              controller: _codeController,
              minLines: 2,
              maxLines: 4,
              autocorrect: false,
              enableSuggestions: false,
              textInputAction: TextInputAction.done,
              onChanged: (value) {
                if (_importedCode == null || value == _importedCode) return;
                setState(() {
                  _importedCode = null;
                  if (_importMessageKey ==
                      'license_activation_qr_import_ready') {
                    _importMessageKey = null;
                  }
                });
              },
              decoration: InputDecoration(
                labelText: AppStrings.t('license_activation_code_label', loc),
                hintText: AppStrings.t('license_activation_code_hint', loc),
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            // ---- Phase L2-E: the same signed code, typed or read from a
            // saved QR image. Both actions share one row on a normal window
            // width and stack on a narrow one, so the panel never grows
            // taller until an image has actually been read.
            LayoutBuilder(
              builder: (context, constraints) {
                final activate = SizedBox(
                  height: 44,
                  child: ElevatedButton(
                    key: const Key('license-activation-submit'),
                    onPressed: submitting ? null : () => _submit(state),
                    child: submitting
                        ? const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(
                              strokeWidth: 2.5,
                              key: Key('license-activation-progress'),
                            ),
                          )
                        : Text(AppStrings.t('license_activation_submit', loc)),
                  ),
                );
                final import = Tooltip(
                  message: AppStrings.t(
                    'license_activation_qr_import_intro',
                    loc,
                  ),
                  child: SizedBox(
                    height: 44,
                    child: OutlinedButton.icon(
                      key: const Key('license-activation-import-qr'),
                      onPressed: importDisabled ? null : _importQrImage,
                      icon: _importing
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.2,
                                key: Key('license-activation-import-progress'),
                              ),
                            )
                          : const Icon(Icons.image_outlined, size: 20),
                      label: Text(
                        AppStrings.t(
                          _importing
                              ? 'license_activation_qr_import_reading'
                              : 'license_activation_qr_import',
                          loc,
                        ),
                      ),
                    ),
                  ),
                );
                if (constraints.maxWidth < 440) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [activate, const SizedBox(height: 8), import],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: activate),
                    const SizedBox(width: 12),
                    import,
                  ],
                );
              },
            ),
            if (failure && state.errorMessageKey != null) ...[
              const SizedBox(height: 12),
              Text(
                AppStrings.t(state.errorMessageKey!, loc),
                key: const Key('license-activation-error'),
                textAlign: TextAlign.start,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
            if (success) ...[
              const SizedBox(height: 12),
              _NoticeBox(
                color: AppColors.success,
                icon: Icons.check_circle_outline,
                text: AppStrings.t('license_activation_success', loc),
                textKey: const Key('license-activation-success'),
                trailing: _activatedOnText(context, loc),
                trailingKey: const Key('license-activation-success-date'),
              ),
            ],
            if (_imagePreview != null) ...[
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // White sheet behind the thumbnail: the card surface is
                  // dark in the dark/grey themes and a QR needs light
                  // modules to be recognizable at a glance.
                  Container(
                    key: const Key('license-activation-qr-preview'),
                    color: Colors.white,
                    padding: const EdgeInsets.all(4),
                    child: Image.memory(
                      _imagePreview!,
                      width: 72,
                      height: 72,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                      // A file the platform cannot render is simply not
                      // previewed: the decoded outcome above already
                      // explains why it could not be used.
                      errorBuilder: (context, error, stack) =>
                          const SizedBox(width: 72, height: 72),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          AppStrings.t(
                            'license_activation_qr_import_preview',
                            loc,
                          ),
                          style: AppTheme.secondary(theme),
                        ),
                        if (_imageName != null)
                          Text(
                            _imageName!,
                            key: const Key(
                              'license-activation-qr-preview-name',
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall,
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
            if (_importedCode != null) ...[
              const SizedBox(height: 12),
              _CopyableRow(
                label: AppStrings.t('license_activation_qr_import_code', loc),
                labelKey: const Key('license-activation-import-code-label'),
                value: _importedCode!,
                valueKey: const Key('license-activation-import-code'),
                copyKey: const Key('license-activation-import-copy'),
                onPressed: () => _copy(_importedCode!),
              ),
            ],
            if (_importMessageKey != null) ...[
              const SizedBox(height: 8),
              Text(
                AppStrings.t(_importMessageKey!, loc),
                key: const Key('license-activation-import-status'),
                textAlign: TextAlign.start,
                style: _importMessageKey == 'license_activation_qr_import_ready'
                    ? theme.textTheme.bodyMedium?.copyWith(
                        color: AppColors.success,
                        fontWeight: FontWeight.w600,
                      )
                    : theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.error,
                      ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  String? _activatedOnText(BuildContext context, String loc) {
    final snapshot = ref.read(licenseSnapshotProvider);
    final activatedAt = snapshot?.activatedAt;
    if (activatedAt == null) return null;
    final date = activatedAt.toLocal().toString().split('T').first;
    return AppStrings.t(
      'license_activation_activated_on',
      loc,
    ).replaceAll('{date}', date);
  }
}

/// One QR symbol found in an imported image, during the "which code?"
/// step. Only a real activation code is selectable.
class _QrChoiceTile extends StatelessWidget {
  const _QrChoiceTile({
    required this.payload,
    required this.index,
    required this.loc,
  });

  final String payload;
  final int index;
  final String loc;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final usable = isActivationCodePayload(payload);
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 10),
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: theme.dividerColor.withValues(alpha: 0.6)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              AppStrings.t(
                usable
                    ? 'license_activation_qr_import_code'
                    : 'license_activation_qr_import_ambiguous_ignore',
                loc,
              ),
              style: AppTheme.secondary(theme),
            ),
            const SizedBox(height: 4),
            SelectableText(
              payload,
              key: Key('license-activation-qr-choice-$index'),
              maxLines: 3,
              style: theme.textTheme.bodySmall?.copyWith(
                fontFamily: 'monospace',
              ),
            ),
            const SizedBox(height: 4),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton(
                key: Key('license-activation-qr-choice-use-$index'),
                onPressed: usable
                    ? () => Navigator.of(context).pop(payload)
                    : null,
                child: Text(
                  AppStrings.t(
                    'license_activation_qr_import_ambiguous_use',
                    loc,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Tinted information strip used for the "already activated" and
/// "activation succeeded" states.
class _NoticeBox extends StatelessWidget {
  const _NoticeBox({
    required this.color,
    required this.icon,
    required this.text,
    required this.textKey,
    this.trailing,
    this.trailingKey,
  });

  final Color color;
  final IconData icon;
  final String text;
  final Key textKey;
  final String? trailing;
  final Key? trailingKey;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.tint(color, theme.brightness),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: color),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  text,
                  key: textKey,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          if (trailing != null) ...[
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 26),
              child: Text(
                trailing!,
                key: trailingKey,
                style: AppTheme.secondary(theme),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Label + selectable long value + copy action, RTL-safe (the Row flips
/// with the ambient directionality).
class _CopyableRow extends StatelessWidget {
  const _CopyableRow({
    required this.label,
    required this.labelKey,
    required this.value,
    required this.valueKey,
    required this.copyKey,
    required this.onPressed,
  });

  final String label;
  final Key labelKey;
  final String value;
  final Key valueKey;
  final Key copyKey;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label, key: labelKey, style: AppTheme.secondary(theme)),
        const SizedBox(height: 2),
        Row(
          children: [
            Expanded(
              child: SelectableText(
                value,
                key: valueKey,
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            IconButton(
              key: copyKey,
              onPressed: onPressed,
              tooltip: AppStrings.t(
                'license_activation_copy',
                Localizations.localeOf(context).languageCode,
              ),
              icon: const Icon(Icons.copy, size: 18),
            ),
          ],
        ),
      ],
    );
  }
}
