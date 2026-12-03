// QR Code for the Lifetime activation request code (Phase L2-D).
//
// The owner copies the `SMPr1.…` request code out of this screen, sends it to
// the vendor for signing and receives the signed `SMP1.…` code back. Typing
// that string by hand is the step these helpers remove: the very same request
// code — never a URL, a JSON wrapper or any transformed value — is encoded as
// a QR symbol the owner scans with a phone.
//
// Everything is generated locally on the till (the `qr` package, pure Dart).
// Nothing is uploaded, fetched or logged: the request code never leaves this
// process except through the owner's own clipboard or Save dialog.
//
// This module is presentation only. It reads an already generated request
// code and draws it — the request-code format, the fingerprint, signing,
// activation and the backend contract are untouched.
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr/qr.dart';

/// Quiet zone, in modules, kept around every symbol.
///
/// The QR specification asks for four light modules on every side; fewer than
/// that and some phone cameras refuse to lock onto the symbol.
const int requestQrQuietZone = 4;

/// Default file name offered by the Save action.
const String requestQrFileName = 'KlickPOS_Request_QR.png';

/// A request code that cannot be encoded, or a symbol that cannot be
/// rasterized. [message] is diagnostic English for the logs/dev only — the
/// dialog never shows it, and it never contains the request code itself.
class RequestQrException implements Exception {
  const RequestQrException(this.message);

  final String message;

  @override
  String toString() => 'RequestQrException: $message';
}

/// Builds the QR symbol for [requestCode].
///
/// The payload is the request code string exactly as the activation flow
/// produced it. Medium error correction (`M`, the level the specification
/// recommends for data of this size) is used, and the smallest version that
/// fits is selected by the encoder — long codes grow the symbol instead of
/// being truncated. An empty or oversized code throws [RequestQrException]
/// rather than producing a QR that scans as something else.
QrImage buildRequestQrImage(String requestCode) {
  if (requestCode.isEmpty) {
    throw const RequestQrException('the activation request code is empty');
  }
  final QrCode qrCode;
  try {
    qrCode = QrCode.fromData(
      data: requestCode,
      errorCorrectLevel: QrErrorCorrectLevel.M,
    );
  } on InputTooLongException {
    throw const RequestQrException(
      'the activation request code does not fit in a QR symbol',
    );
  }
  return QrImage(qrCode);
}

/// Paints a [QrImage] as a white sheet with hard-edged black modules.
///
/// The module edge is a whole number of logical pixels (`floor`), so the
/// symbol is never scaled by a fraction and never blurred by resampling; any
/// leftover space stays white, which only widens the quiet zone.
class RequestQrPainter extends CustomPainter {
  const RequestQrPainter({
    required this.image,
    this.quietZone = requestQrQuietZone,
  });

  final QrImage image;
  final int quietZone;

  static const Color _ink = Color(0xFF000000);
  static const Color _paper = Color(0xFFFFFFFF);

  @override
  void paint(Canvas canvas, Size size) {
    final paper = Paint()
      ..color = _paper
      ..isAntiAlias = false;
    final ink = Paint()
      ..color = _ink
      ..isAntiAlias = false;
    canvas.drawRect(Offset.zero & size, paper);

    final total = image.moduleCount + quietZone * 2;
    final side = math.min(size.width, size.height);
    final module = math.max(1.0, (side / total).floorToDouble());
    final extent = module * total;
    final left = ((size.width - extent) / 2).floorToDouble();
    final top = ((size.height - extent) / 2).floorToDouble();

    for (var row = 0; row < image.moduleCount; row++) {
      for (var col = 0; col < image.moduleCount; col++) {
        if (!image.isDark(row, col)) continue;
        canvas.drawRect(
          Rect.fromLTWH(
            left + (quietZone + col) * module,
            top + (quietZone + row) * module,
            module,
            module,
          ),
          ink,
        );
      }
    }
  }

  @override
  bool shouldRepaint(RequestQrPainter oldDelegate) =>
      oldDelegate.image != image || oldDelegate.quietZone != quietZone;
}

/// Rasterizes [requestCode] as a PNG.
///
/// The image is a square of whole-pixel modules (about [pixels] wide, never
/// scaled by a fraction): 1024px is sharp when printed and well above the
/// ~40px/module a phone camera needs. Nothing is written to disk here — the
/// Save action asks the owner where to put these bytes, and only then.
Future<Uint8List> encodeRequestQrPng(
  String requestCode, {
  int pixels = 1024,
}) async {
  final image = buildRequestQrImage(requestCode);
  final total = image.moduleCount + requestQrQuietZone * 2;
  final module = math.max(1, pixels ~/ total);
  final side = module * total;

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  RequestQrPainter(
    image: image,
  ).paint(canvas, Size(side.toDouble(), side.toDouble()));
  final picture = recorder.endRecording();
  try {
    final rendered = await picture.toImage(side, side);
    try {
      final data = await rendered.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) {
        throw const RequestQrException('the QR image could not be encoded');
      }
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } finally {
      rendered.dispose();
    }
  } finally {
    picture.dispose();
  }
}

/// Renders and saves the request-code QR. Returns the chosen path, or `null`
/// when the owner cancelled the file dialog (a cancellation is neutral).
typedef RequestQrExporter =
    Future<String?> Function({
      required String requestCode,
      required String fileName,
      required String dialogTitle,
    });

/// Production exporter: rasterize, then ask where to put the PNG.
///
/// `file_picker` writes [bytes] itself on desktop, so no path is opened or
/// written by this app and no partial file is ever left behind.
Future<String?> saveRequestQrPngToFile({
  required String requestCode,
  required String fileName,
  required String dialogTitle,
}) async {
  final bytes = await encodeRequestQrPng(requestCode);
  return FilePicker.platform.saveFile(
    dialogTitle: dialogTitle,
    fileName: fileName,
    bytes: bytes,
    type: FileType.custom,
    allowedExtensions: const <String>['png'],
  );
}

/// The Save seam of the QR dialog: production renders and writes the PNG
/// through the owner's file dialog, tests inject a fake so no file dialog
/// (and no physical disk write) is needed.
final requestQrExporterProvider = Provider<RequestQrExporter>(
  (ref) => saveRequestQrPngToFile,
);
