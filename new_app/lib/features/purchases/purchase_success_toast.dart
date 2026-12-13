// Purchase success notification — the one purchase toast that offers the
// invoice's Print action.
//
// It reuses the shared POS toast (`showPosToast`, same card, success green,
// icon and bottom placement) with ONE deliberate difference: it times out.
// Material keeps a snackbar that carries an action on screen until the user
// dismisses it (`persist = persist ?? action != null`), which left the
// purchase success toast up forever in front of the purchases list. Passing
// `persist: false` with an explicit 4 s duration restores an automatic
// dismissal while the Print action (and the close button, when the message
// is long enough to show one) keep working for as long as the card is
// visible.
//
// Only this success notification opts out — error/warning/info toasts keep
// their existing lifetimes and behaviour.
import 'package:flutter/material.dart';

import '../../core/strings.dart';
import '../pos/pos_toast.dart';
import '../pos/print_flow.dart';

/// How long the purchase success toast stays visible before dismissing
/// itself. Manual dismissal (close button / swipe down) stays available the
/// whole time.
const Duration kPurchaseSuccessToastDuration = Duration(seconds: 4);

/// Shows the purchase success toast: localized message, the purchase
/// invoice number as the second line, and an explicit Print action.
///
/// [context] must outlive the purchase dialog (callers pass the Navigator's
/// context) so the Print action can open the preview after the form closed.
/// [purchaseId] null (a payload without an id) shows no print action.
void showPurchaseSuccessToast(
  BuildContext context, {
  required String message,
  required String loc,
  required Key toastKey,
  required Key printActionKey,
  String? invoiceNumber,
  String? purchaseId,
}) {
  showPosToast(
    context,
    message: message,
    detail: invoiceNumber,
    kind: PosToastKind.success,
    key: toastKey,
    duration: kPurchaseSuccessToastDuration,
    persist: false,
    // Printing stays an explicit action — never automatic.
    actionLabel: purchaseId == null ? null : AppStrings.t('print', loc),
    actionKey: printActionKey,
    onAction: purchaseId == null
        ? null
        // Same completed preview → Windows print flow as purchase detail:
        // confirm prints the SAME bytes, cancel stays neutral.
        : () => showDocumentPrintFlow(
            context,
            documentType: 'purchase',
            documentId: purchaseId,
            initialPaper: 'A4',
            papers: const ['A4', '80mm'],
          ),
  );
}
