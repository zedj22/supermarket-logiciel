// Release-mode safety net: the friendly fallback widget must not *hide* a
// programming error.  Every unexpected build error is appended to a small
// local file the operator (or support) can read without a debugger.
//
// The file lives under `%LOCALAPPDATA%\KlickPos\logs\` on Windows and under
// the system temp directory elsewhere.  Writing is best-effort: a failure to
// log must never break the fallback UI.
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Absolute path of the local error log.
///
/// [environment] is injectable so tests never depend on the real machine.
String localErrorLogPath([Map<String, String>? environment]) {
  final env = environment ?? Platform.environment;
  final base = env['LOCALAPPDATA'];
  final root = (base == null || base.trim().isEmpty)
      ? Directory.systemTemp.path
      : base;
  return <String>[
    root,
    'KlickPos',
    'logs',
    'flutter_errors.log',
  ].join(Platform.pathSeparator);
}

/// Append one formatted error to [path] (created on demand).
///
/// Rotates to `.1` once the file exceeds [maxBytes] so it cannot grow without
/// bound on a till that stays open for months.
Future<void> appendErrorLog(
  String message,
  StackTrace? stack, {
  String? path,
  int maxBytes = 512 * 1024,
}) async {
  try {
    final file = File(path ?? localErrorLogPath());
    await file.parent.create(recursive: true);
    if (await file.exists() && await file.length() > maxBytes) {
      final rotated = File('${file.path}.1');
      if (await rotated.exists()) await rotated.delete();
      await file.rename(rotated.path);
    }
    final entry = StringBuffer()
      ..writeln('[${DateTime.now().toIso8601String()}] $message')
      ..writeln(stack ?? '')
      ..writeln();
    await file.writeAsString(entry.toString(), mode: FileMode.append, flush: true);
  } catch (_) {
    // Never let logging break the UI path.
  }
}

/// `ErrorWidget.builder` handler wrapper: logs, then shows the safe panel.
Future<void> logFlutterErrorDetails(FlutterErrorDetails details) {
  return appendErrorLog(
    details.exceptionAsString(),
    details.stack,
  );
}
