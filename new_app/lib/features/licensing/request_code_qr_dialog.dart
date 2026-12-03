// The activation request QR dialog (Phase L2-D).
//
// Opened from the Lifetime activation panel once a request code exists: the
// exact code the panel already shows is drawn as a QR symbol, so the owner
// can scan it with a phone instead of retyping it. The code is copied and
// encoded locally, on this machine — nothing here is sent anywhere, and the
// request's format, the fingerprint, signing and activation are unchanged.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr/qr.dart';

import '../../core/responsive/responsive.dart';
import '../../core/strings.dart';
import '../licensing/request_code_qr.dart';

/// Opens the QR dialog for [requestCode] — the request code the activation
/// panel generated, passed through untouched.
Future<void> showRequestCodeQrDialog(
  BuildContext context, {
  required String requestCode,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => RequestCodeQrDialog(requestCode: requestCode),
  );
}

class RequestCodeQrDialog extends ConsumerStatefulWidget {
  const RequestCodeQrDialog({super.key, required this.requestCode});

  /// The exact `SMPr1.…` request code to display; never transformed.
  final String requestCode;

  @override
  ConsumerState<RequestCodeQrDialog> createState() =>
      _RequestCodeQrDialogState();
}

class _RequestCodeQrDialogState extends ConsumerState<RequestCodeQrDialog> {
  /// The symbol, or `null` when this code cannot be encoded at all.
  QrImage? _image;

  /// Inline confirmation/failure sentence shown under the symbol.
  String? _status;

  bool _saving = false;

  @override
  void initState() {
    super.initState();
    try {
      _image = buildRequestQrImage(widget.requestCode);
    } on RequestQrException {
      _image = null;
    }
  }

  String get _loc => Localizations.localeOf(context).languageCode;

  Future<void> _copy() async {
    final loc = _loc;
    await Clipboard.setData(ClipboardData(text: widget.requestCode));
    if (!mounted) return;
    setState(() => _status = AppStrings.t('license_activation_copied', loc));
  }

  Future<void> _save() async {
    if (_image == null || _saving) return;
    final loc = _loc;
    setState(() {
      _saving = true;
      _status = null;
    });
    try {
      final path = await ref.read(requestQrExporterProvider)(
        requestCode: widget.requestCode,
        fileName: requestQrFileName,
        dialogTitle: AppStrings.t('license_activation_qr_save', loc),
      );
      if (!mounted) return;
      setState(() {
        _saving = false;
        // A cancelled file dialog (null) stays neutral — no message.
        _status = path == null
            ? null
            : AppStrings.t('license_activation_qr_saved', loc);
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _status = AppStrings.t('license_activation_qr_failed', loc);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final loc = _loc;
    final image = _image;

    return AlertDialog(
      key: const Key('request-qr-dialog'),
      title: Text(
        AppStrings.t('license_activation_qr_title', loc),
        key: const Key('request-qr-title'),
      ),
      content: ResponsiveDialogBody(
        maxWidth: 420,
        preferredHeight: 520,
        scrollable: true,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (image != null)
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 320),
                  child: AspectRatio(
                    aspectRatio: 1,
                    child: Container(
                      key: const Key('request-qr-symbol'),
                      // Always a clean white sheet behind the symbol: the
                      // dialog surface is dark in the dark/grey themes and a
                      // QR needs light modules to scan.
                      color: Colors.white,
                      padding: const EdgeInsets.all(8),
                      child: CustomPaint(
                        painter: RequestQrPainter(image: image),
                        size: Size.infinite,
                      ),
                    ),
                  ),
                ),
              )
            else
              Text(
                AppStrings.t('license_activation_qr_failed', loc),
                key: const Key('request-qr-unavailable'),
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            const SizedBox(height: 12),
            Text(
              AppStrings.t('license_activation_qr_instruction', loc),
              key: const Key('request-qr-instruction'),
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium,
            ),
            if (_status != null) ...[
              const SizedBox(height: 8),
              Text(
                _status!,
                key: const Key('request-qr-status'),
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const Key('request-qr-copy'),
          onPressed: image == null ? null : _copy,
          child: Text(AppStrings.t('license_activation_copy', loc)),
        ),
        TextButton(
          key: const Key('request-qr-save'),
          onPressed: (image == null || _saving) ? null : _save,
          child: Text(AppStrings.t('license_activation_qr_save', loc)),
        ),
        ElevatedButton(
          key: const Key('request-qr-close'),
          onPressed: () => Navigator.of(context).pop(),
          child: Text(AppStrings.t('license_activation_qr_close', loc)),
        ),
      ],
    );
  }
}
