// Phase L2-E — QR image fixtures for the activation-code import tests.
//
// The tests need real PNG files the way a customer would have them: a
// single symbol saved from WhatsApp, one sheet holding several symbols, a
// blank picture, and a damaged file. Every fixture is rasterized with
// `dart:ui` (the same encoder the request-code QR already uses), so the
// decoder under test reads actual pixels — never a module grid handed to it
// by the encoder.
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:qr/qr.dart';

/// Quiet zone, in modules, kept around every fixture symbol.
const int _quietZone = 4;

const ui.Color _paper = ui.Color(0xFFFFFFFF);
const ui.Color _ink = ui.Color(0xFF000000);

/// A PNG holding [payload] as one QR symbol.
Future<Uint8List> qrImagePng(String payload, {int modulePixels = 8}) async {
  final matrix = QrImage(
    QrCode.fromData(data: payload, errorCorrectLevel: QrErrorCorrectLevel.M),
  );
  final side = (matrix.moduleCount + _quietZone * 2) * modulePixels;
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  _paintPaper(canvas, side.toDouble(), side.toDouble());
  _paintQr(canvas, matrix, modulePixels, 0, 0);
  return _rasterize(recorder, side, side);
}

/// One PNG holding every payload in [payloads] as its own QR symbol,
/// laid out in a row with a white gap between the symbols.
Future<Uint8List> qrSheetPng(
  List<String> payloads, {
  int modulePixels = 8,
}) async {
  final matrices = <QrImage>[
    for (final payload in payloads)
      QrImage(
        QrCode.fromData(
          data: payload,
          errorCorrectLevel: QrErrorCorrectLevel.M,
        ),
      ),
  ];
  const margin = 24;
  const gap = 48;
  final sides = <int>[
    for (final matrix in matrices)
      (matrix.moduleCount + _quietZone * 2) * modulePixels,
  ];
  final width =
      margin * 2 +
      sides.fold<int>(0, (total, side) => total + side) +
      gap * (matrices.length - 1);
  final height = margin * 2 + sides.reduce(math.max);

  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  _paintPaper(canvas, width.toDouble(), height.toDouble());
  var left = margin.toDouble();
  for (var index = 0; index < matrices.length; index++) {
    _paintQr(canvas, matrices[index], modulePixels, left, margin.toDouble());
    left += sides[index] + gap;
  }
  return _rasterize(recorder, width, height);
}

/// A plain white picture: a readable image with no QR symbol in it.
Future<Uint8List> blankImagePng({int width = 240, int height = 240}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  _paintPaper(canvas, width.toDouble(), height.toDouble());
  return _rasterize(recorder, width, height);
}

/// A QR-shaped picture: three finder patterns with deterministic noise
/// where the payload would be. A detector may find it; it can never decode
/// to a valid activation code.
Future<Uint8List> qrShapedGarbagePng({
  int modulePixels = 8,
  int modules = 29,
}) async {
  final side = (modules + _quietZone * 2) * modulePixels;
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  _paintPaper(canvas, side.toDouble(), side.toDouble());

  final ink = ui.Paint()
    ..color = _ink
    ..isAntiAlias = false;
  final unit = modulePixels.toDouble();
  final origin = _quietZone * unit;

  void module(int row, int col) {
    canvas.drawRect(
      ui.Rect.fromLTWH(origin + col * unit, origin + row * unit, unit, unit),
      ink,
    );
  }

  bool inFinder(int row, int col) {
    final corners = <List<int>>[
      <int>[0, 0],
      <int>[0, modules - 7],
      <int>[modules - 7, 0],
    ];
    for (final corner in corners) {
      if (row >= corner[0] &&
          row < corner[0] + 7 &&
          col >= corner[1] &&
          col < corner[1] + 7) {
        return true;
      }
    }
    return false;
  }

  // Three finder patterns (7×7: border ring plus 3×3 core).
  for (final corner in <List<int>>[
    <int>[0, 0],
    <int>[0, modules - 7],
    <int>[modules - 7, 0],
  ]) {
    for (var row = 0; row < 7; row++) {
      for (var col = 0; col < 7; col++) {
        final border = row == 0 || row == 6 || col == 0 || col == 6;
        final core = row >= 2 && row <= 4 && col >= 2 && col <= 4;
        if (border || core) module(corner[0] + row, corner[1] + col);
      }
    }
  }

  // Deterministic pseudo-random noise elsewhere: a checksum/format failure
  // for any reader, never a valid symbol.
  var seed = 0x2545F491;
  for (var row = 0; row < modules; row++) {
    for (var col = 0; col < modules; col++) {
      seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF;
      if (inFinder(row, col) || (seed >> 18) & 1 == 0) continue;
      module(row, col);
    }
  }

  return _rasterize(recorder, side, side);
}

/// [png] cut short, the way an interrupted transfer leaves a file on disk.
Uint8List truncatedPng(Uint8List png) =>
    Uint8List.fromList(png.sublist(0, png.length ~/ 3));

void _paintPaper(ui.Canvas canvas, double width, double height) {
  canvas.drawRect(
    ui.Rect.fromLTWH(0, 0, width, height),
    ui.Paint()
      ..color = _paper
      ..isAntiAlias = false,
  );
}

void _paintQr(
  ui.Canvas canvas,
  QrImage matrix,
  int modulePixels,
  double left,
  double top,
) {
  final ink = ui.Paint()
    ..color = _ink
    ..isAntiAlias = false;
  final unit = modulePixels.toDouble();
  for (var row = 0; row < matrix.moduleCount; row++) {
    for (var col = 0; col < matrix.moduleCount; col++) {
      if (!matrix.isDark(row, col)) continue;
      canvas.drawRect(
        ui.Rect.fromLTWH(
          left + (col + _quietZone) * unit,
          top + (row + _quietZone) * unit,
          unit,
          unit,
        ),
        ink,
      );
    }
  }
}

Future<Uint8List> _rasterize(
  ui.PictureRecorder recorder,
  int width,
  int height,
) async {
  final picture = recorder.endRecording();
  final rendered = await picture.toImage(width, height);
  try {
    final data = await rendered.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) {
      throw StateError('the QR image fixture could not be encoded');
    }
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } finally {
    rendered.dispose();
    picture.dispose();
  }
}
