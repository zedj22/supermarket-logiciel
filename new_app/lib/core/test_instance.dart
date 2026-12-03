// Isolated test-instance launch options (development / QA only).
//
// A second KlickPOS window can run beside the installed one to exercise
// the License Manager QR activation workflow end to end. It talks to a
// second local backend (`--server-url=`) whose licensing state lives in
// its own `LICENSE_STATE_DIR`, and it keeps its own local preferences
// and credentials (`--isolated-test-instance`).
//
// Nothing here touches licensing: the backend stays the only authority
// for the trial, the license, the fingerprint and the signature check.
// The flags are runtime arguments (never build-time secrets), nothing is
// persisted, and `--server-url` accepts a loopback address only so a
// mistyped launch can never point the test window at a real store.
import 'package:flutter/foundation.dart';

/// Enables a separate local preferences/credentials namespace.
const String isolatedTestInstanceFlag = '--isolated-test-instance';

/// SharedPreferences namespace of the test instance. The installed
/// window keeps the plugin's normal `flutter.` prefix, so neither
/// window can read or overwrite the other's role, remembered server or
/// language.
const String isolatedTestInstancePrefsPrefix = 'klickpos_test_instance.';

/// Secure-storage key namespace of the test instance, so signing in or
/// out of the test window never clears the installed window's session
/// or its device token.
const String isolatedTestInstanceSecretPrefix = 'test_instance.';

/// `--server-url=http://127.0.0.1:<port>` — the isolated backend.
const String serverUrlArgumentPrefix = '--server-url=';

const Set<String> _loopbackHosts = <String>{
  '127.0.0.1',
  'localhost',
  '::1',
  '[::1]',
};

@immutable
class TestInstanceLaunchOptions {
  const TestInstanceLaunchOptions({this.serverUrl, this.isolated = false});

  /// Validated loopback base URL, or null when the flag was not given.
  final String? serverUrl;

  /// True when [isolatedTestInstanceFlag] was passed.
  final bool isolated;

  /// True for an argument list with no test-instance flag at all: a
  /// normal launch keeps every existing behaviour untouched.
  bool get isDefault => serverUrl == null && !isolated;
}

/// Parses the runtime arguments the Windows runner forwards to `main`.
///
/// Unknown arguments are ignored (Flutter itself may pass none or its
/// own switches), and a malformed `--server-url` throws [ArgumentError]
/// so a typo fails loudly at startup instead of silently booting
/// against the installed backend.
TestInstanceLaunchOptions parseTestInstanceArguments(List<String> arguments) {
  String? serverUrl;
  var isolated = false;
  for (final argument in arguments) {
    if (argument == isolatedTestInstanceFlag) {
      isolated = true;
    } else if (argument.startsWith(serverUrlArgumentPrefix)) {
      serverUrl = parseLoopbackServerBaseUrl(
        argument.substring(serverUrlArgumentPrefix.length),
      );
    }
  }
  return TestInstanceLaunchOptions(serverUrl: serverUrl, isolated: isolated);
}

/// Normalises and validates a loopback `http://` base URL.
///
/// Rejects anything that is not plain HTTP on this computer (and an
/// explicit port 0), so the test window can only ever reach a backend
/// running locally.
String parseLoopbackServerBaseUrl(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null ||
      uri.scheme != 'http' ||
      uri.host.isEmpty ||
      (uri.hasPort && uri.port == 0)) {
    throw ArgumentError.value(
      raw,
      'serverUrl',
      'must be an http://host:port base URL',
    );
  }
  if (!_loopbackHosts.contains(uri.host)) {
    throw ArgumentError.value(
      raw,
      'serverUrl',
      'must target this computer (127.0.0.1/localhost), not ${uri.host}',
    );
  }
  // Rebuilt instead of `Uri.replace`: an empty `query`/`fragment` there
  // would serialise as a literal `?#` suffix.
  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  final port = uri.hasPort ? ':${uri.port}' : '';
  return 'http://$host$port';
}

String? _runtimeServerBaseUrl;

/// Runtime base-URL override, set once by `main` from `--server-url`.
///
/// Deliberately process-local: the installed instance's remembered
/// server URL is never rewritten, so closing the test window leaves the
/// installed window's configuration exactly as it was.
String? get runtimeServerBaseUrl => _runtimeServerBaseUrl;

void setRuntimeServerBaseUrl(String? url) {
  _runtimeServerBaseUrl = url;
}
