// Phase L2-E — decoding a signed activation code out of a QR image.
//
// Pins: a valid image decodes to exactly the original `SMP1.…` string, a long
// code is never truncated, the largest in-bounds code round-trips, images
// without a QR / unreadable files / truncated files are reported with their
// own failure, several symbols in one image are all read and force a choice,
// and non-activation payloads are refused. Nothing here weakens the
// cryptographic verification: the decoder only reads text — the backend
// `verify_activation_code()` still decides whether a code is valid.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/features/licensing/activation_qr_import.dart';

import '../helpers/qr_image_fixtures.dart';

/// A realistic signed code (payload + 64-byte signature, base32).
final String _code = 'SMP1.${'A' * 64}.${'B' * 103}';

/// A long code: several times a short one, still far from the cap.
final String _long = 'SMP1.${'Q' * 300}.${'Z' * 103}';

/// The largest code the backend accepts (512 characters in total).
final String _max = 'SMP1.${'M' * 300}.${'N' * 206}';

Matcher _failsWith(ActivationQrFailure failure) => throwsA(
  isA<ActivationQrImageException>().having(
    (error) => error.failure,
    'failure',
    failure,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('decoding a saved activation QR image', () {
    test('returns exactly the original activation code', () async {
      final png = await qrImagePng(_code);

      final payloads = decodeActivationQrPayloads(png);

      expect(payloads, <String>[_code]);
      expect(payloads.single, _code);
      expect(payloads.single.length, _code.length);
    });

    test('a long activation code is not truncated', () async {
      final png = await qrImagePng(_long);

      final decoded = decodeActivationQrPayloads(png).single;

      expect(decoded, _long);
      expect(decoded, hasLength(409));
    });

    test('the largest in-bounds activation code round-trips', () async {
      final png = await qrImagePng(_max);

      final decoded = decodeActivationQrPayloads(png).single;

      expect(decoded, _max);
      expect(decoded, hasLength(512));
      expect(decoded, hasLength(maxActivationCodeChars));
    });

    test(
      'a phone-sized symbol (few pixels per module) still decodes',
      () async {
        final png = await qrImagePng(_code, modulePixels: 4);

        expect(decodeActivationQrPayloads(png), <String>[_code]);
      },
    );

    test('two activation codes are read in one image', () async {
      final other = 'SMP1.${'C' * 64}.${'D' * 103}';
      final png = await qrSheetPng(<String>[_code, other]);

      final payloads = decodeActivationQrPayloads(png);

      expect(payloads, containsAll(<String>[_code, other]));
    });
  });

  group('unusable images', () {
    test('a readable image without a QR code is reported as such', () async {
      final png = await blankImagePng();

      expect(
        () => decodeActivationQrPayloads(png),
        _failsWith(ActivationQrFailure.noCode),
      );
    });

    test('bytes that are not an image are reported as unreadable', () async {
      final notAnImage = Uint8List.fromList(
        utf8.encode('this is a text file, not a PNG'),
      );

      expect(
        () => decodeActivationQrPayloads(notAnImage),
        _failsWith(ActivationQrFailure.unreadableImage),
      );
    });

    test(
      'a truncated PNG is reported as unreadable, never as a code',
      () async {
        final png = await qrImagePng(_code);

        expect(
          () => decodeActivationQrPayloads(truncatedPng(png)),
          _failsWith(ActivationQrFailure.unreadableImage),
        );
      },
    );

    test(
      'a QR-shaped image with garbage payload is not an activation code',
      () async {
        final png = await qrShapedGarbagePng();

        // The image decodes as a picture; whatever the reader finds, it must
        // never be mistaken for an activation code and it must never be
        // reported as an unreadable *file*.
        try {
          final payloads = decodeActivationQrPayloads(png);
          expect(
            payloads.where(isActivationCodePayload),
            isEmpty,
            reason: 'garbage modules can never spell an activation code',
          );
        } on ActivationQrImageException catch (error) {
          expect(
            error.failure,
            anyOf(
              ActivationQrFailure.unreadableCode,
              ActivationQrFailure.noCode,
            ),
          );
        }
      },
    );
  });

  group('interpreting decoded payloads', () {
    test('no payload means no QR code was found', () {
      final outcome = interpretActivationQrPayloads(const <String>[]);

      expect(outcome, isA<ActivationQrError>());
      expect(
        (outcome as ActivationQrError).failure,
        ActivationQrFailure.noCode,
      );
    });

    test('one activation code is handed over exactly, untrimmed', () {
      final outcome = interpretActivationQrPayloads(<String>[_code]);

      expect(outcome, isA<ActivationQrCode>());
      expect((outcome as ActivationQrCode).code, _code);
      expect(outcome.code.codeUnits, _code.codeUnits,
          reason: 'not one character was added, dropped or re-encoded');
    });

    test('a padded payload is refused instead of being trimmed', () {
      final outcome = interpretActivationQrPayloads(<String>['  $_code  ']);

      expect(outcome, isA<ActivationQrError>());
      expect(
        (outcome as ActivationQrError).failure,
        ActivationQrFailure.notActivationCode,
        reason: 'the decoder never rewrites the payload it read',
      );
    });

    test('a non-activation payload is refused', () {
      final outcome = interpretActivationQrPayloads(<String>[
        'https://example.com/shop',
      ]);

      expect(outcome, isA<ActivationQrError>());
      expect(
        (outcome as ActivationQrError).failure,
        ActivationQrFailure.notActivationCode,
      );
    });

    test('several codes force a choice instead of activating one', () {
      final outcome = interpretActivationQrPayloads(<String>[
        'https://example.com',
        _code,
        _long,
      ]);

      expect(outcome, isA<ActivationQrAmbiguous>());
      final payloads = (outcome as ActivationQrAmbiguous).payloads;
      expect(payloads, <String>['https://example.com', _code, _long]);
      expect(payloads.where(isActivationCodePayload), hasLength(2));
    });

    test('several codes without an activation code are refused', () {
      final outcome = interpretActivationQrPayloads(<String>[
        'https://example.com',
        'WIFI:S:shop;T:WPA;P:secret;;',
      ]);

      expect(outcome, isA<ActivationQrError>());
      expect(
        (outcome as ActivationQrError).failure,
        ActivationQrFailure.notActivationCode,
      );
    });

    test('duplicate readings of one code are not ambiguous', () {
      final outcome = interpretActivationQrPayloads(<String>[_code, _code]);

      expect(outcome, isA<ActivationQrCode>());
      expect((outcome as ActivationQrCode).code, _code);
    });
  });

  group('activation code shape', () {
    test('accepts the shipped SMP1 shape', () {
      expect(isActivationCodePayload(_code), isTrue);
      expect(isActivationCodePayload(_long), isTrue);
      expect(isActivationCodePayload(_max), isTrue);
    });

    test('rejects anything that is not SMP1.<payload>.<signature>', () {
      expect(isActivationCodePayload(''), isFalse);
      expect(isActivationCodePayload('SMPr1.REQUEST.REQUEST'), isFalse);
      expect(isActivationCodePayload('smp1.$_code'), isFalse);
      expect(isActivationCodePayload('SMP1.payload'), isFalse);
      expect(isActivationCodePayload('SMP1.a.b.c'), isFalse);
      expect(isActivationCodePayload('SMP1..signature'), isFalse);
      expect(isActivationCodePayload('SMP1.payload.'), isFalse);
      expect(isActivationCodePayload('SMP1.$_code '), isFalse);
      expect(
        isActivationCodePayload('SMP1.${'A' * 300}.${'B' * 207}'),
        isFalse,
        reason: '513 characters exceeds the backend cap',
      );
    });
  });

  group('picked file names', () {
    test('accepts PNG, JPG and JPEG in any case', () {
      expect(isSupportedActivationQrFileName('code.png'), isTrue);
      expect(isSupportedActivationQrFileName('code.PNG'), isTrue);
      expect(isSupportedActivationQrFileName('whatsapp.jpg'), isTrue);
      expect(isSupportedActivationQrFileName('scan.JPEG'), isTrue);
      expect(
        isSupportedActivationQrFileName('WhatsApp Image 2026-12-03.Jpg'),
        isTrue,
      );
    });

    test('rejects every other extension', () {
      expect(isSupportedActivationQrFileName('code.gif'), isFalse);
      expect(isSupportedActivationQrFileName('code.pdf'), isFalse);
      expect(isSupportedActivationQrFileName('code.svg'), isFalse);
      expect(isSupportedActivationQrFileName('code'), isFalse);
      expect(isSupportedActivationQrFileName('code.'), isFalse);
      expect(isSupportedActivationQrFileName(''), isFalse);
    });
  });
}
