// Preview raster budget for long 80mm documents.
//
// `PdfPreview` rasterizes a whole page into one image.  A 4-product
// purchase receipt is ~412 pt tall and previews sharply; a 116-product one
// is ~4 881 pt tall and, at the resolution `PdfPreview` picks on its own,
// becomes an image tens of thousands of pixels high.  Such an image is cut
// by the screen texture limit, so the dialog loses the totals at the
// bottom even though the PDF is one complete page.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:printing/printing.dart';
import 'package:supermarket_pos/features/pos/pdf_preview.dart';

/// Minimal PDF with the same `/MediaBox` line ReportLab writes.
Uint8List _pdf(double heightPt, {double widthPt = 226.77165354330708}) {
  final body = '%PDF-1.4\n'
      '1 0 obj\n'
      '<< /Type /Page /MediaBox [ 0 0 $widthPt $heightPt ] >>\n'
      'endobj\n%%EOF\n';
  return Uint8List.fromList(latin1.encode(body));
}

/// Real page heights measured on the backend documents.
const double _invoice4 = 411.88;
const double _statement4 = 539.62;
const double _invoice116 = 4880.68;
const double _statement116 = 5008.42;

double _rasterHeight(double pagePt, double dpi) => pagePt * dpi / 72.0;

void main() {
  test('reads the page height from the MediaBox', () {
    expect(pdfPageHeightPoints(_pdf(411.88)), closeTo(_invoice4, 0.01));
    expect(pdfPageHeightPoints(_pdf(5008.42)), closeTo(_statement116, 0.01));
    expect(pdfPageHeightPoints(Uint8List.fromList(utf8.encode('%PDF-1.4'))),
        isNull);
  });

  test('a small receipt keeps the sharpest preview', () {
    for (final height in <double>[_invoice4, _statement4]) {
      final dpi = previewRasterDpi(_pdf(height));
      expect(dpi, kPreviewMaxDpi);
      expect(_rasterHeight(height, dpi), lessThan(2000));
    }
  });

  test('a 116-product receipt stays inside the texture budget', () {
    for (final height in <double>[_invoice116, _statement116]) {
      final dpi = previewRasterDpi(_pdf(height));
      expect(dpi, lessThan(kPreviewMaxDpi));
      expect(_rasterHeight(height, dpi),
          lessThanOrEqualTo(kPreviewMaxRasterPixels + 0.5));
      // Still readable on a ~680 px wide dialog page.
      expect(dpi, greaterThan(100));
    }
  });

  test('the old uncapped resolution would be far too tall', () {
    // How `PdfPreview` picks its own dpi: window width x dpr / 80mm.
    const windowWidth = 1366.0;
    const pageWidthPt = 226.77165354330708;
    final uncapped = windowWidth / pageWidthPt * 72;
    expect(uncapped, greaterThan(400));
    expect(_rasterHeight(_statement116, uncapped), greaterThan(20000));
  });

  test('a very long receipt is still rendered whole', () {
    const height = 20000.0; // ~7 m of roll
    final dpi = previewRasterDpi(_pdf(height));
    expect(dpi, kPreviewMinDpi);
    expect(_rasterHeight(height, dpi), greaterThan(12000));
    expect(_rasterHeight(height, dpi), height); // 1 px per point at 72 dpi
  });

  test('the preview widget carries the capped resolution', () {
    final widget = PrintingPdfPreview().build(
      _pdf(_statement116),
      paper: '80mm',
      filename: 'purchase.pdf',
    ) as PdfPreview;
    final dpi = widget.dpi;
    expect(dpi, isNotNull);
    expect(_rasterHeight(_statement116, dpi!),
        lessThanOrEqualTo(kPreviewMaxRasterPixels + 0.5));

    final small = PrintingPdfPreview().build(
      _pdf(_invoice4),
      paper: '80mm',
      filename: 'purchase.pdf',
    ) as PdfPreview;
    expect(small.dpi, kPreviewMaxDpi);
  });
}
