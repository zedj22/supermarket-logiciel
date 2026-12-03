import 'package:flutter_test/flutter_test.dart';
import 'package:supermarket_pos/core/test_instance.dart';

void main() {
  group('parseTestInstanceArguments', () {
    test('a normal launch keeps the default options', () {
      final options = parseTestInstanceArguments(const <String>[]);

      expect(options.isDefault, isTrue);
      expect(options.isolated, isFalse);
      expect(options.serverUrl, isNull);
    });

    test('parses the isolated flag and the loopback backend URL', () {
      final options = parseTestInstanceArguments(<String>[
        '--server-url=http://127.0.0.1:8001',
        isolatedTestInstanceFlag,
      ]);

      expect(options.isDefault, isFalse);
      expect(options.isolated, isTrue);
      expect(options.serverUrl, 'http://127.0.0.1:8001');
    });

    test('ignores unrelated arguments', () {
      final options = parseTestInstanceArguments(<String>['--foo', 'bar']);

      expect(options.isDefault, isTrue);
    });
  });

  group('parseLoopbackServerBaseUrl', () {
    test('accepts loopback hosts', () {
      expect(
        parseLoopbackServerBaseUrl('http://localhost:8010'),
        'http://localhost:8010',
      );
      expect(
        parseLoopbackServerBaseUrl('http://127.0.0.1:8001'),
        'http://127.0.0.1:8001',
      );
      expect(
        parseLoopbackServerBaseUrl('http://[::1]:8001'),
        'http://[::1]:8001',
      );
    });

    test('refuses a remote host so a test window cannot point at a store', () {
      expect(
        () => parseLoopbackServerBaseUrl('http://192.168.1.10:8000'),
        throwsArgumentError,
      );
    });

    test('refuses a non-http scheme and a zero port', () {
      expect(
        () => parseLoopbackServerBaseUrl('https://127.0.0.1:8001'),
        throwsArgumentError,
      );
      expect(
        () => parseLoopbackServerBaseUrl('http://127.0.0.1:0'),
        throwsArgumentError,
      );
    });
  });

  test('the runtime override is process-local and can be cleared', () {
    expect(runtimeServerBaseUrl, isNull);

    setRuntimeServerBaseUrl('http://127.0.0.1:8001');
    expect(runtimeServerBaseUrl, 'http://127.0.0.1:8001');

    setRuntimeServerBaseUrl(null);
    expect(runtimeServerBaseUrl, isNull);
  });

  test('the test-instance namespaces are distinct from the installed ones', () {
    expect(isolatedTestInstancePrefsPrefix, isNotEmpty);
    expect(isolatedTestInstanceSecretPrefix, isNotEmpty);
    expect(
      isolatedTestInstancePrefsPrefix,
      isNot(equals(isolatedTestInstanceSecretPrefix)),
    );
  });
}
