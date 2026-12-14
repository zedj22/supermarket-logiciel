// PDF preview seam (Phase 15 §6.2 E).
//
// The default implementation rasterizes the backend bytes with the
// `printing` package's `PdfPreview` (page-accurate, zoomable — preview
// shows EXACTLY what will be printed). Tests override
// [pdfPreviewProvider] with a lightweight widget so no rasterizer/plugin
// channel is required in the widget-test environment (§19.2).
//
// Raster budget: `PdfPreview` rasterizes the WHOLE page into one image at
// the dpi it is given.  Left to itself it divides the window width by the
// 80mm hint, which on a desktop window is 400-800 dpi — fine for a normal
// receipt page (~5 000 px), but a 116-line purchase receipt is ~5 000 pt
// tall and becomes a 30 000-50 000 px image.  Images beyond the GPU
// texture limit are cut, so the preview shows the products and loses
// everything below them (the totals and the footer) even though the PDF
// is complete and still on one page.  [previewRasterDpi] caps the image
// height, so the bottom of a long receipt is visible; short receipts stay
// at the maximum sharpness, unchanged.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pdf/pdf.dart';
import 'package:printing/printing.dart';

/// Longest side, in raster pixels, the preview asks the PDF engine for.
///
/// Under the 16 384 px texture limit of a desktop GPU with a safety margin.
const int kPreviewMaxRasterPixels = 12000;

/// Sharpest preview raster (the 80mm text is crisp at this size).
const double kPreviewMaxDpi = 200;

/// Lowest preview raster: a 7 metre receipt still fits the texture budget.
const double kPreviewMinDpi = 72;

final _mediaBox = RegExp(
  r'/MediaBox\s*\[\s*([-0-9.]+)\s+([-0-9.]+)\s+([-0-9.]+)\s+([-0-9.]+)\s*\]',
);

/// Page height in PDF points, read from the first `/MediaBox`.
///
/// Returns `null` when the box cannot be read; the caller then keeps the
/// historical (uncapped) resolution instead of guessing a size.
double? pdfPageHeightPoints(Uint8List bytes) {
  // The page dictionary is written before the content in every PDF the
  // backend produces (ReportLab); 512 KB is far more than it needs.
  final limit = bytes.length < 512000 ? bytes.length : 512000;
  final text = latin1.decode(bytes.sublist(0, limit), allowInvalid: true);
  final match = _mediaBox.firstMatch(text);
  if (match == null) {
    return null;
  }
  // [x0 y0 x1 y1]: the height is the corner difference, not the width.
  final y0 = double.tryParse(match.group(2)!);
  final y1 = double.tryParse(match.group(4)!);
  if (y0 == null || y1 == null) {
    return null;
  }
  final height = (y1 - y0).abs();
  return height > 0 ? height : null;
}

/// Raster resolution for one document: sharp, but never taller than
/// [kPreviewMaxRasterPixels].
double previewRasterDpi(Uint8List bytes) {
  final height = pdfPageHeightPoints(bytes);
  if (height == null) {
    return kPreviewMaxDpi;
  }
  final fits = kPreviewMaxRasterPixels * PdfPageFormat.inch / height;
  return fits.clamp(kPreviewMinDpi, kPreviewMaxDpi).toDouble();
}

/// Page format for a `paper` code (`80mm` | `A4` | `roll`).
///
/// Purely an initial viewport hint — the rasterized pages come from the
/// actual PDF bytes, so a `roll` document previews at its true media
/// size (the narrow roll80 hint is the closest built-in format).
PdfPageFormat pdfPageFormatFor(String paper) =>
    paper == 'A4' ? PdfPageFormat.a4 : PdfPageFormat.roll80;

/// Renders the preview widget for one rendered document.
abstract class PdfPreviewBuilder {
  Widget build(
    Uint8List bytes, {
    required String paper,
    required String filename,
  });
}

/// Production preview: `PdfPreview` from the `printing` package.
class PrintingPdfPreview implements PdfPreviewBuilder {
  @override
  Widget build(
    Uint8List bytes, {
    required String paper,
    required String filename,
  }) {
    return PdfPreview(
      key: const ValueKey<String>('pdf-preview'),
      build: (_) async => bytes,
      initialPageFormat: pdfPageFormatFor(paper),
      // Without this a long receipt is rasterized taller than the screen
      // texture limit and its bottom never appears in the dialog.
      dpi: previewRasterDpi(bytes),
      pdfFileName: filename,
      allowPrinting: false,
      allowSharing: false,
      canChangePageFormat: false,
      canChangeOrientation: false,
      canDebug: false,
      useActions: false,
      actions: const <Widget>[],
      dynamicLayout: false,
    );
  }
}

/// Overridable in tests (no rasterizer / no plugin channels).
final pdfPreviewProvider = Provider<PdfPreviewBuilder>((ref) {
  return PrintingPdfPreview();
});
