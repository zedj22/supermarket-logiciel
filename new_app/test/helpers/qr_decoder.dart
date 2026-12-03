// Test helper: an independent reader for the request-code QR symbols.
//
// The product encodes with `package:qr`; this helper goes the other way —
// from the rendered module grid back to the payload — so the tests assert
// what a phone camera would read, not what the encoder was handed.
//
// Scope: byte mode, medium error correction (`M`), versions 1..40. Outside
// that scope it throws [QrDecodeException] instead of guessing, so a change
// in the production encoding fails the test loudly rather than silently
// passing.
import 'dart:convert';
import 'dart:math' as math;

import 'package:qr/qr.dart';

class QrDecodeException implements Exception {
  QrDecodeException(this.message);

  final String message;

  @override
  String toString() => 'QrDecodeException: $message';
}

/// Alignment-pattern centres per version (the table the specification and
/// every encoder use).
const List<List<int>> _alignmentTable = <List<int>>[
  <int>[],
  <int>[6, 18],
  <int>[6, 22],
  <int>[6, 26],
  <int>[6, 30],
  <int>[6, 34],
  <int>[6, 22, 38],
  <int>[6, 24, 42],
  <int>[6, 26, 46],
  <int>[6, 28, 50],
  <int>[6, 30, 54],
  <int>[6, 32, 58],
  <int>[6, 34, 62],
  <int>[6, 26, 46, 66],
  <int>[6, 26, 48, 70],
  <int>[6, 26, 50, 74],
  <int>[6, 30, 54, 78],
  <int>[6, 30, 56, 82],
  <int>[6, 30, 58, 86],
  <int>[6, 34, 62, 90],
  <int>[6, 28, 50, 72, 94],
  <int>[6, 26, 50, 74, 98],
  <int>[6, 30, 54, 78, 102],
  <int>[6, 28, 54, 80, 106],
  <int>[6, 32, 58, 84, 110],
  <int>[6, 30, 58, 86, 114],
  <int>[6, 34, 62, 90, 118],
  <int>[6, 26, 50, 74, 98, 122],
  <int>[6, 30, 54, 78, 102, 126],
  <int>[6, 26, 52, 78, 104, 130],
  <int>[6, 30, 56, 82, 108, 134],
  <int>[6, 34, 60, 86, 112, 138],
  <int>[6, 30, 58, 86, 114, 142],
  <int>[6, 34, 62, 90, 118, 146],
  <int>[6, 30, 54, 78, 102, 126, 150],
  <int>[6, 24, 50, 76, 102, 128, 154],
  <int>[6, 28, 54, 80, 106, 132, 158],
  <int>[6, 32, 58, 84, 110, 136, 162],
  <int>[6, 26, 54, 82, 110, 138, 166],
  <int>[6, 30, 58, 86, 114, 142, 170],
];

/// Reed-Solomon block layout per version for level `M`: one or two
/// `[count, totalCodewords, dataCodewords]` triples.
const List<List<int>> _mBlocks = <List<int>>[
  <int>[1, 26, 16],
  <int>[1, 44, 28],
  <int>[1, 70, 44],
  <int>[2, 50, 32],
  <int>[2, 67, 43],
  <int>[4, 43, 27],
  <int>[4, 49, 31],
  <int>[2, 60, 38, 2, 61, 39],
  <int>[3, 58, 36, 2, 59, 37],
  <int>[4, 69, 43, 1, 70, 44],
  <int>[1, 80, 50, 4, 81, 51],
  <int>[6, 58, 36, 2, 59, 37],
  <int>[8, 59, 37, 1, 60, 38],
  <int>[4, 64, 40, 5, 65, 41],
  <int>[5, 65, 41, 5, 66, 42],
  <int>[7, 73, 45, 3, 74, 46],
  <int>[10, 74, 46, 1, 75, 47],
  <int>[9, 69, 43, 4, 70, 44],
  <int>[3, 70, 44, 11, 71, 45],
  <int>[3, 67, 41, 13, 68, 42],
  <int>[17, 68, 42],
  <int>[17, 74, 46],
  <int>[4, 75, 47, 14, 76, 48],
  <int>[6, 73, 45, 14, 74, 46],
  <int>[8, 75, 47, 13, 76, 48],
  <int>[19, 74, 46, 4, 75, 47],
  <int>[22, 73, 45, 3, 74, 46],
  <int>[3, 73, 45, 23, 74, 46],
  <int>[21, 73, 45, 7, 74, 46],
  <int>[19, 75, 47, 10, 76, 48],
  <int>[2, 74, 46, 29, 75, 47],
  <int>[10, 74, 46, 23, 75, 47],
  <int>[14, 74, 46, 21, 75, 47],
  <int>[14, 74, 46, 23, 75, 47],
  <int>[12, 75, 47, 26, 76, 48],
  <int>[6, 75, 47, 34, 76, 48],
  <int>[29, 74, 46, 14, 75, 47],
  <int>[13, 74, 46, 32, 75, 47],
  <int>[40, 75, 47, 7, 76, 48],
  <int>[18, 75, 47, 31, 76, 48],
];

/// Decodes the payload of [image] — the string a reader would return.
String decodeQrPayload(QrImage image) {
  final n = image.moduleCount;
  if (n < 21 || (n - 17) % 4 != 0) {
    throw QrDecodeException('not a QR module count: $n');
  }
  final version = (n - 17) ~/ 4;
  if (version < 1 || version > 40) {
    throw QrDecodeException('unsupported QR version: $version');
  }

  final format = _readFormat(image);
  // The five data bits sit in the top of the 15-bit field: two error-level
  // bits, then three mask-pattern bits.
  final level = (format >> 13) & 0x3;
  if (level != 0) {
    throw QrDecodeException('error correction level $level is not M');
  }
  final mask = (format >> 10) & 0x7;

  final functions = _functionCells(version);
  final words = _readCodewords(image, functions, mask);
  final data = _concatData(version, words);
  return _parseByteMode(data, version);
}

/// Reads the 15 format bits from both copies and returns the unmasked value
/// (`errorLevel << 3 | mask`).
int _readFormat(QrImage image) {
  final n = image.moduleCount;

  int read(bool vertical) {
    var bits = 0;
    for (var i = 0; i < 15; i++) {
      final int row;
      final int col;
      if (vertical) {
        if (i < 6) {
          row = i;
          col = 8;
        } else if (i < 8) {
          row = i + 1;
          col = 8;
        } else {
          row = n - 15 + i;
          col = 8;
        }
      } else {
        row = 8;
        if (i < 8) {
          col = n - i - 1;
        } else if (i < 9) {
          col = 15 - i;
        } else {
          col = 14 - i;
        }
      }
      if (image.isDark(row, col)) bits |= 1 << i;
    }
    return bits;
  }

  final vertical = read(true);
  final horizontal = read(false);
  if (vertical != horizontal) {
    throw QrDecodeException('the two format copies disagree');
  }
  // Stored as `format ^ 0x5412` (the fixed mask of the specification).
  return vertical ^ 0x5412;
}

/// Marks every module a symbol of [version] reserves for function patterns
/// (finders, separators, alignment, timing, format and version areas).
List<List<bool>> _functionCells(int version) {
  final n = version * 4 + 17;
  final cells = List<List<bool>>.generate(
    n,
    (_) => List<bool>.filled(n, false),
  );

  void mark(int row, int col) {
    if (row < 0 || n <= row || col < 0 || n <= col) return;
    cells[row][col] = true;
  }

  void probe(int row, int col) {
    for (var r = -1; r <= 7; r++) {
      for (var c = -1; c <= 7; c++) {
        mark(row + r, col + c);
      }
    }
  }

  probe(0, 0);
  probe(n - 7, 0);
  probe(0, n - 7);

  for (final row in _alignmentTable[version - 1]) {
    for (final col in _alignmentTable[version - 1]) {
      // A pattern that overlaps a finder is not drawn at all.
      if (cells[row][col]) continue;
      for (var r = -2; r <= 2; r++) {
        for (var c = -2; c <= 2; c++) {
          mark(row + r, col + c);
        }
      }
    }
  }

  for (var r = 8; r < n - 8; r++) {
    mark(r, 6);
  }
  for (var c = 8; c < n - 8; c++) {
    mark(6, c);
  }

  for (var i = 0; i < 15; i++) {
    if (i < 6) {
      mark(i, 8);
    } else if (i < 8) {
      mark(i + 1, 8);
    } else {
      mark(n - 15 + i, 8);
    }
    if (i < 8) {
      mark(8, n - i - 1);
    } else if (i < 9) {
      mark(8, 7);
    } else {
      mark(8, 14 - i);
    }
  }
  mark(n - 8, 8);

  if (version >= 7) {
    for (var i = 0; i < 18; i++) {
      mark(i ~/ 3, i % 3 + n - 11);
      mark(i % 3 + n - 11, i ~/ 3);
    }
  }
  return cells;
}

/// Unmasks and reads the interleaved codeword stream, in placement order.
List<int> _readCodewords(QrImage image, List<List<bool>> functions, int mask) {
  final n = image.moduleCount;
  final words = <int>[];
  var current = 0;
  var bitIndex = 7;
  var inc = -1;
  var row = n - 1;

  for (var col = n - 1; col > 0; col -= 2) {
    if (col == 6) col--;
    for (;;) {
      for (var c = 0; c < 2; c++) {
        final cell = col - c;
        if (functions[row][cell]) continue;
        var dark = image.isDark(row, cell);
        if (_maskAt(mask, row, cell)) dark = !dark;
        if (dark) current |= 1 << bitIndex;
        bitIndex--;
        if (bitIndex == -1) {
          words.add(current);
          current = 0;
          bitIndex = 7;
        }
      }
      row += inc;
      if (row < 0 || n <= row) {
        row -= inc;
        inc = -inc;
        break;
      }
    }
  }
  return words;
}

bool _maskAt(int mask, int i, int j) => switch (mask) {
  0 => (i + j).isEven,
  1 => i.isEven,
  2 => j % 3 == 0,
  3 => (i + j) % 3 == 0,
  4 => ((i ~/ 2) + (j ~/ 3)).isEven,
  5 => (i * j) % 2 + (i * j) % 3 == 0,
  6 => ((i * j) % 2 + (i * j) % 3).isEven,
  7 => ((i * j) % 3 + (i + j) % 2).isEven,
  _ => throw QrDecodeException('bad mask $mask'),
};

/// Undoes the block interleaving and returns the data codewords in order.
List<int> _concatData(int version, List<int> words) {
  final triples = _mBlocks[version - 1];
  final dataPerBlock = <int>[];
  final ecPerBlock = <int>[];
  for (var i = 0; i < triples.length; i += 3) {
    for (var j = 0; j < triples[i]; j++) {
      ecPerBlock.add(triples[i + 1] - triples[i + 2]);
      dataPerBlock.add(triples[i + 2]);
    }
  }
  final total = <int>[
    for (var i = 0; i < dataPerBlock.length; i++)
      dataPerBlock[i] + ecPerBlock[i],
  ].fold<int>(0, (a, b) => a + b);
  if (words.length < total) {
    throw QrDecodeException('read ${words.length} codewords, expected $total');
  }

  final blocks = List<List<int>>.generate(dataPerBlock.length, (_) => <int>[]);
  var index = 0;
  final maxData = dataPerBlock.reduce(math.max);
  for (var i = 0; i < maxData; i++) {
    for (var b = 0; b < dataPerBlock.length; b++) {
      if (i < dataPerBlock[b]) blocks[b].add(words[index++]);
    }
  }
  final maxEc = ecPerBlock.reduce(math.max);
  for (var i = 0; i < maxEc; i++) {
    for (var b = 0; b < ecPerBlock.length; b++) {
      if (i < ecPerBlock[b]) index++;
    }
  }
  return <int>[for (final block in blocks) ...block];
}

/// Parses a byte-mode payload (mode `0100`) from the data codewords.
String _parseByteMode(List<int> data, int version) {
  var consumed = 0;

  int read(int bits) {
    var value = 0;
    for (var i = 0; i < bits; i++) {
      final byte = consumed ~/ 8;
      if (byte >= data.length) {
        throw QrDecodeException('the payload ends inside a field');
      }
      final bit = (data[byte] >> (7 - consumed % 8)) & 1;
      value = (value << 1) | bit;
      consumed++;
    }
    return value;
  }

  final mode = read(4);
  if (mode != 4) {
    throw QrDecodeException('mode $mode is not byte mode (0100)');
  }
  final length = read(version < 10 ? 8 : 16);
  final bytes = <int>[for (var i = 0; i < length; i++) read(8)];
  return utf8.decode(bytes);
}
