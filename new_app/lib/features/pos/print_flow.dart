// Shared "preview → Windows print dialog" flow.
//
// The POS sale-detail screen has always done this in two steps: show the
// backend PDF in the shared preview, then hand the SAME bytes to
// [PrintService.printPdf] (the `printing` plugin, implemented on Windows
// as the native `PrintDlg(PD_PRINTSETUP)` dialog).
//
// Purchase invoices / return-adjusted statements used only the first
// step: the preview closed and its result was dropped, so the Windows
// dialog never opened and nothing printed. This helper completes the
// flow for every non-sale document and reports failures as a visible
// localized toast — it never swallows an exception and never reports
// success on failure.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/strings.dart';
import '../../l10n/locale_provider.dart';
import 'pos_toast.dart';
import 'print_preview_dialog.dart';
import 'print_service.dart';

/// Shows the document preview, then prints the confirmed bytes through
/// the system print dialog.
///
/// Returns when the flow ends: cancelled preview (neutral, no toast),
/// successful print, or a shown error toast.
Future<void> showDocumentPrintFlow(
  BuildContext context, {
  required String documentType,
  required String documentId,
  String initialPaper = '80mm',
  List<String>? papers,
}) async {
  // Captured before the preview route opens; it survives the dialog and
  // lets the helper read providers without a WidgetRef parameter.
  final container = ProviderScope.containerOf(context, listen: false);

  final result = await showPrintPreviewDialog(
    context,
    documentType: documentType,
    documentId: documentId,
    initialPaper: initialPaper,
    papers: papers,
  );
  // Preview dismissed / cancelled — neutral, exactly like POS (§16.2).
  if (result == null || !context.mounted) return;

  final loc = container.read(localeProvider).flutterLocale.languageCode;
  try {
    await container
        .read(printServiceProvider)
        .printPdf(result.bytes, paper: result.paper, filename: result.filename);
  } on PrintServiceException catch (e) {
    if (!context.mounted) return;
    showPosToast(
      context,
      message: e.code != null
          ? AppStrings.t(e.code!, loc)
          : AppStrings.t('print_failed', loc),
      detail: e.message.isEmpty ? null : e.message,
      kind: PosToastKind.error,
      key: const Key('print-failed-toast'),
    );
  } catch (e) {
    if (!context.mounted) return;
    // Unexpected plugin failure: still visible, never silent.
    showPosToast(
      context,
      message: AppStrings.t('print_failed', loc),
      detail: '$e',
      kind: PosToastKind.error,
      key: const Key('print-failed-toast'),
    );
  }
}
