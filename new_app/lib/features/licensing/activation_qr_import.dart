// Importing a signed activation code from a QR image (Phase L2-E).
//
// The customer receives the signed `SMP1.…` code as a QR image (typically
// over WhatsApp), saves that PNG/JPG on the till and picks it here. The image
// is decoded **on this computer** — pure Dart, no network request, no online
// QR service — and the decoded text is handed to the existing activation
// controller untouched: the format, the Ed25519 signature, the hardware
// binding and `POST /api/v1/license/activate` are unchanged.
//
// This module is additive: the manual code entry, the request-code QR in
// `request_code_qr.dart`, the fingerprint and the verification flow keep
// working exactly as they do today.
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image/image.dart' as image;
import 'package:zxing_lib/common.dart';
import 'package:zxing_lib/multi.dart';
import 'package:zxing_lib/qrcode.dart';
import 'package:zxing_lib/zxing.dart';

/// Prefix of a signed activation code (mirror of the backend constant).
const String activationCodePrefix = 'SMP1';

/// Longest activation code the backend accepts (mirror of
/// `MAX_ACTIVATION_CODE_CHARS` in `new_app/backend/app/licensing/activation_code.py`).
const int maxActivationCodeChars = 512;

/// Image extensions the import accepts. The native file dialog filters on
/// these, and the picked name is re-checked once the dialog closes, so an
/// unsupported file is reported instead of being half-decoded.
const List<String> activationQrImageExtensions = <String>['png', 'jpg', 'jpeg'];

/// Longest image edge that is decoded: a 12-megapixel phone photo is
/// resized down first, which keeps detection fast while every QR module
/// still spans many pixels.
const int activationQrMaxImageEdge = 1600;

/// Quiet zone, in modules, assumed around symbols in imported images.
const int activationQrQuietZone = 4;

/// Why an image could not produce an activation code.
enum ActivationQrFailure {
  /// The bytes are not a decodable PNG/JPEG image.
  unreadableImage,

  /// The image decoded but contains no QR symbol at all.
  noCode,

  /// A QR symbol was found but its payload could not be read.
  unreadableCode,

  /// The decoded text is not a `SMP1.…` activation code.
  notActivationCode,
}

/// A readable image whose QR text cannot be used, with a diagnostic
/// description for logs/dev only (never the payload itself).
class ActivationQrImageException implements Exception {
  const ActivationQrImageException(this.failure, this.message);

  final ActivationQrFailure failure;
  final String message;

  @override
  String toString() => 'ActivationQrImageException($failure): $message';
}

/// What one imported image concluded.
sealed class ActivationQrOutcome {
  const ActivationQrOutcome();
}

/// Exactly one QR code was read and it is a signed activation code.
final class ActivationQrCode extends ActivationQrOutcome {
  const ActivationQrCode(this.code);

  /// The payload exactly as the QR symbol carried it — never trimmed,
  /// re-encoded or reconstructed.
  final String code;
}

/// More than one QR code was read: the owner must pick the intended one.
///
/// [payloads] keeps every distinct payload in reading order; only the ones
/// where [isActivationCodePayload] is true may be activated.
final class ActivationQrAmbiguous extends ActivationQrOutcome {
  const ActivationQrAmbiguous(this.payloads);

  final List<String> payloads;
}

/// The image could not provide an activation code; [failure] says why.
final class ActivationQrError extends ActivationQrOutcome {
  const ActivationQrError(this.failure);

  final ActivationQrFailure failure;
}

/// True when [text] has the shape of a signed activation code
/// (`SMP1.<base32 payload>.<base32 signature>`, within the backend cap).
///
/// This is a *shape* check only: it never verifies the signature, never
/// rewrites the code, and the backend `verify_activation_code()` remains the
/// authority on validity.
bool isActivationCodePayload(String text) {
  if (text.isEmpty || text.length > maxActivationCodeChars) return false;
  final segments = text.split('.');
  return segments.length == 3 &&
      segments[0] == activationCodePrefix &&
      segments[1].isNotEmpty &&
      segments[2].isNotEmpty;
}

/// True when [name] ends in one of [activationQrImageExtensions].
bool isSupportedActivationQrFileName(String name) {
  final dot = name.lastIndexOf('.');
  if (dot < 0 || dot == name.length - 1) return false;
  return activationQrImageExtensions.contains(
    name.substring(dot + 1).toLowerCase(),
  );
}

/// Decodes every QR symbol in [bytes] and returns their texts.
///
/// Nothing is uploaded: the image is decoded in this isolate. Throws
/// [ActivationQrImageException] when the file is not a readable image, when
/// no QR symbol is present, or when the only symbol found cannot be read.
List<String> decodeActivationQrPayloads(Uint8List bytes) {
  final image.Image? decoded;
  try {
    decoded = image.decodeImage(bytes);
  } catch (_) {
    // A truncated or damaged file throws from deep inside the decoder.
    throw const ActivationQrImageException(
      ActivationQrFailure.unreadableImage,
      'the image could not be decoded',
    );
  }
  if (decoded == null || !decoded.isValid) {
    throw const ActivationQrImageException(
      ActivationQrFailure.unreadableImage,
      'the image format is not supported',
    );
  }

  final oriented = _upright(decoded);
  final scaled = _shrink(oriented);
  final source = RGBLuminanceSource(
    scaled.width,
    scaled.height,
    _argbPixels(scaled),
  );
  final bitmap = BinaryBitmap(HybridBinarizer(source));

  final payloads = <String>[];
  try {
    final results = QRCodeMultiReader().decodeMultiple(
      bitmap,
      const DecodeHint(tryHarder: true),
    );
    for (final result in results) {
      payloads.add(result.text);
    }
  } on ReaderException {
    // The multi-symbol detector found nothing usable; the single-symbol
    // pass below distinguishes "no QR here" from "a QR that cannot be read".
  }

  if (payloads.isEmpty) {
    try {
      payloads.add(
        QRCodeReader().decode(bitmap, const DecodeHint(tryHarder: true)).text,
      );
    } on NotFoundException {
      throw const ActivationQrImageException(
        ActivationQrFailure.noCode,
        'no QR symbol was found',
      );
    } on ReaderException {
      throw const ActivationQrImageException(
        ActivationQrFailure.unreadableCode,
        'the QR symbol could not be read',
      );
    }
  }

  return _distinct(payloads);
}

/// Decides what an image's decoded QR texts mean for activation.
///
/// * no text → [ActivationQrFailure.noCode];
/// * one text that is not an activation code → [ActivationQrFailure.notActivationCode];
/// * one activation code → [ActivationQrCode] with its exact text;
/// * several codes → [ActivationQrAmbiguous], so the owner chooses (a
///   symbol is never activated automatically when the image is ambiguous);
/// * several codes with no activation code among them →
///   [ActivationQrFailure.notActivationCode].
ActivationQrOutcome interpretActivationQrPayloads(Iterable<String> payloads) {
  final codes = _distinct(payloads);
  if (codes.isEmpty) {
    return const ActivationQrError(ActivationQrFailure.noCode);
  }
  final activation = <String>[
    for (final code in codes)
      if (isActivationCodePayload(code)) code,
  ];
  if (codes.length == 1) {
    return activation.isEmpty
        ? const ActivationQrError(ActivationQrFailure.notActivationCode)
        : ActivationQrCode(activation.single);
  }
  if (activation.isEmpty) {
    return const ActivationQrError(ActivationQrFailure.notActivationCode);
  }
  return ActivationQrAmbiguous(codes);
}

/// One file the owner picked, already read into memory.
class PickedActivationQrImage {
  const PickedActivationQrImage({required this.name, required this.bytes});

  final String name;
  final Uint8List bytes;
}

/// The file-dialog seam: production opens the native Windows picker,
/// tests inject a fake so no dialog (and no disk read) is needed.
typedef ActivationQrImagePicker =
    Future<PickedActivationQrImage?> Function({required String dialogTitle});

/// Opens the native file picker filtered to PNG/JPG/JPEG and reads the
/// selected bytes into memory. Returns `null` when the owner cancels — a
/// cancellation is neutral, never an error.
Future<PickedActivationQrImage?> pickActivationQrImage({
  required String dialogTitle,
}) async {
  final selection = await FilePicker.platform.pickFiles(
    dialogTitle: dialogTitle,
    type: FileType.custom,
    allowedExtensions: activationQrImageExtensions,
    withData: true,
    allowMultiple: false,
  );
  final files = selection?.files ?? const <PlatformFile>[];
  if (files.isEmpty) return null;
  final file = files.first;
  final bytes = file.bytes;
  if (bytes == null || bytes.isEmpty) return null;
  return PickedActivationQrImage(name: file.name, bytes: bytes);
}

/// The picker used by the activation panel.
final activationQrImagePickerProvider = Provider<ActivationQrImagePicker>(
  (ref) => pickActivationQrImage,
);

/// Distinct values in first-seen order.
List<String> _distinct(Iterable<String> payloads) {
  final seen = <String>{};
  return <String>[
    for (final payload in payloads)
      if (seen.add(payload)) payload,
  ];
}

/// Applies the EXIF orientation so a photo taken sideways still decodes.
image.Image _upright(image.Image frame) {
  try {
    return image.bakeOrientation(frame);
  } catch (_) {
    return frame;
  }
}

/// Caps the longest edge at [activationQrMaxImageEdge].
image.Image _shrink(image.Image frame) {
  final edge = frame.width > frame.height ? frame.width : frame.height;
  if (edge <= activationQrMaxImageEdge) return frame;
  final ratio = activationQrMaxImageEdge / edge;
  final width = (frame.width * ratio).round().clamp(
    1,
    activationQrMaxImageEdge,
  );
  final height = (frame.height * ratio).round().clamp(
    1,
    activationQrMaxImageEdge,
  );
  return image.copyResize(
    frame,
    width: width,
    height: height,
    interpolation: image.Interpolation.average,
  );
}

/// ARGB pixels for the ZXing luminance source.
///
/// A transparent background is composited onto white: a QR symbol with
/// transparent light modules must read as dark-on-white, not as an all-black
/// block (which is what premultiplied alpha would look like).
List<int> _argbPixels(image.Image frame) {
  final width = frame.width;
  final height = frame.height;
  final hadAlpha = frame.hasAlpha;
  final rgba = frame.getBytes(order: image.ChannelOrder.rgba);
  final pixels = List<int>.filled(width * height, 0xFF000000);
  for (var index = 0; index < pixels.length; index++) {
    final offset = index * 4;
    var red = rgba[offset];
    var green = rgba[offset + 1];
    var blue = rgba[offset + 2];
    if (hadAlpha) {
      final alpha = rgba[offset + 3] / 255.0;
      final paper = 255 * (1 - alpha);
      red = (red * alpha + paper).round();
      green = (green * alpha + paper).round();
      blue = (blue * alpha + paper).round();
    }
    pixels[index] = (0xFF << 24) | (red << 16) | (green << 8) | blue;
  }
  return pixels;
}
