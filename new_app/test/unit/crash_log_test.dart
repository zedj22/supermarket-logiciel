// The release fallback must leave a readable trace of the original error.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/crash_log.dart';

void main() {
  test('localErrorLogPath lives under LOCALAPPDATA/KlickPos/logs', () {
    final path = localErrorLogPath({
      'LOCALAPPDATA': r'C:\Users\till\AppData\Local',
    });
    expect(path, contains('KlickPos'));
    expect(path, contains('logs'));
    expect(path, endsWith('flutter_errors.log'));
    expect(path, startsWith(r'C:\Users\till\AppData\Local'));
  });

  test('falls back to the temp directory without LOCALAPPDATA', () {
    final path = localErrorLogPath(<String, String>{});
    expect(path, contains('KlickPos'));
    expect(path, endsWith('flutter_errors.log'));
  });

  test('appends the message and stack, then rotates when too large', () async {
    final dir = await Directory.systemTemp.createTemp('klickpos_log_test');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}${Platform.pathSeparator}flutter_errors.log';

    await appendErrorLog(
      'first failure',
      StackTrace.fromString('at build'),
      path: path,
      maxBytes: 5,
    );
    await appendErrorLog(
      'second failure',
      StackTrace.fromString('at rebuild'),
      path: path,
      maxBytes: 5,
    );

    final current = File(path);
    expect(await current.exists(), isTrue);
    final text = await current.readAsString();
    expect(text, contains('second failure'));
    expect(text, contains('at rebuild'));

    final rotated = File('$path.1');
    expect(await rotated.exists(), isTrue,
        reason: 'the previous contents must be kept, not discarded');
    expect(await rotated.readAsString(), contains('first failure'));
  });

  test('logging never throws on an unwritable path', () async {
    await appendErrorLog('x', null, path: '\u0000invalid');
    // Reaching this line is the assertion: no exception escaped.
  });
}
