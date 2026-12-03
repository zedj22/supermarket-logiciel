// Phase L2-D — the activation request code as a QR symbol.
//
// Pins: generation from the request code, a round trip through the rendered
// symbol (decoded back to exactly the original string), long codes that grow
// the symbol instead of being truncated, a fresh code producing a different
// symbol, and the PNG the Save action writes (signature, square resolution,
// determinism).
//
// The decoder lives in test/helpers/qr_decoder.dart and reads the module
// grid the way a camera would — the encoder is never asked what it encoded.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qr/qr.dart';
import 'package:supermarket_pos/features/licensing/request_code_qr.dart';

import '../helpers/qr_decoder.dart';

const _requestCode = 'SMPr1.ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';

/// Longest string the activation request can carry (backend bound).
final _maxCode = 'SMPr1.${'A' * 508}';

/// A realistic long code: several times the size of a short one.
final _longCode = 'SMPr1.${'Q' * 200}';

String _signature(QrImage image) {
  final buffer = StringBuffer();
  for (var row = 0; row < image.moduleCount; row++) {
    for (var col = 0; col < image.moduleCount; col++) {
      buffer.write(image.isDark(row, col) ? '1' : '0');
    }
  }
  return buffer.toString();
}

int _int32(Uint8List bytes, int offset) =>
    (bytes[offset] << 24) |
    (bytes[offset + 1] << 16) |
    (bytes[offset + 2] << 8) |
    bytes[offset + 3];

const List<int> _pngSignature = <int>[137, 80, 78, 71, 13, 10, 26, 10];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('buildRequestQrImage', () {
    test('encodes the request code at medium error correction', () {
      final image = buildRequestQrImage(_requestCode);

      expect(image.errorCorrectLevel, QrErrorCorrectLevel.M);
      expect(image.typeNumber * 4 + 17, image.moduleCount);
      expect(
        image.typeNumber,
        inInclusiveRange(1, 5),
        reason: 'the smallest version that fits is selected',
      );
      // The three finder patterns are where a reader looks for them.
      expect(image.isDark(0, 0), isTrue);
      expect(image.isDark(3, 3), isTrue);
      expect(image.isDark(image.moduleCount - 1, 0), isTrue);
      expect(image.isDark(0, image.moduleCount - 1), isTrue);
    });

    test('grows the symbol instead of dropping characters', () {
      final short = buildRequestQrImage(_requestCode);
      final long = buildRequestQrImage(_longCode);

      expect(long.typeNumber, greaterThan(short.typeNumber));
      expect(long.moduleCount, greaterThan(short.moduleCount));
      expect(long.typeNumber * 4 + 17, long.moduleCount);
    });

    test('refuses an empty request code', () {
      expect(() => buildRequestQrImage(''), throwsA(isA<RequestQrException>()));
    });
  });

  group('decoding the rendered symbol', () {
    test('returns exactly the original request code', () {
      final image = buildRequestQrImage(_requestCode);

      expect(decodeQrPayload(image), _requestCode);
    });

    test('a long request code is not truncated', () {
      final image = buildRequestQrImage(_longCode);

      final decoded = decodeQrPayload(image);
      expect(decoded, _longCode);
      expect(decoded.length, _longCode.length);
      expect(decoded, hasLength(206));
    });

    test('the largest in-bounds request code round-trips', () {
      final image = buildRequestQrImage(_maxCode);

      final decoded = decodeQrPayload(image);
      expect(decoded, _maxCode);
      expect(decoded.length, 514);
    });

    test('a new request code produces a different symbol', () {
      final first = buildRequestQrImage(_requestCode);
      final second = buildRequestQrImage('SMPr1.ZZZZYYYYXXXX');

      expect(_signature(first), isNot(_signature(second)));
      expect(decodeQrPayload(first), _requestCode);
      expect(decodeQrPayload(second), 'SMPr1.ZZZZYYYYXXXX');
    });

    test('a regenerated code of the same text encodes the same symbol', () {
      final first = buildRequestQrImage(_requestCode);
      final second = buildRequestQrImage(_requestCode);

      expect(_signature(first), _signature(second));
    });
  });

  group('encodeRequestQrPng', () {
    test('creates a valid, square PNG with whole-pixel modules', () async {
      final bytes = await encodeRequestQrPng(_requestCode);

      expect(bytes.sublist(0, 8), _pngSignature);
      // IHDR: length(4) type(4) width(4) height(4) at offset 8.
      expect(bytes.sublist(12, 16), utf8Bytes('IHDR'));
      final width = _int32(bytes, 16);
      final height = _int32(bytes, 20);
      expect(width, height, reason: 'a QR symbol must stay square');
      expect(width, greaterThanOrEqualTo(512));
      expect(
        width % (buildRequestQrImage(_requestCode).moduleCount + 8),
        0,
        reason: 'modules are whole pixels, so nothing is resampled',
      );
    });

    test('is the same PNG for the same request code', () async {
      final first = await encodeRequestQrPng(_requestCode);
      final second = await encodeRequestQrPng(_requestCode);

      expect(second, first);
    });

    test('a different request code produces different PNG bytes', () async {
      final first = await encodeRequestQrPng(_requestCode);
      final second = await encodeRequestQrPng('SMPr1.OTHERREQUEST');

      expect(second, isNot(first));
    });
  });
}

/// `IHDR` as the ASCII bytes the chunk type always carries.
List<int> utf8Bytes(String text) => <int>[
  for (final unit in text.codeUnits) unit,
];
