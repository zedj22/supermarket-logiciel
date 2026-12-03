import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class SecureCredentialStorage {
  /// Key namespace of an isolated test instance — empty for every normal
  /// launch, so production keys are byte-for-byte the old ones.
  ///
  /// The test window then keeps its own session and device token: signing
  /// in or out there can never clear the installed window's credentials.
  static String keyNamespace = '';

  static const _keyToken = 'auth_access_token';
  static const _keyUserId = 'auth_user_id';
  static const _keyUserName = 'auth_user_name';
  static const _keyUserRoles = 'auth_user_roles';
  static const _keyUserPermissions = 'auth_user_permissions';

  /// Phase 16 device token (§12.2): issued once by admin approval, kept in
  /// the platform keystore, and deliberately OUTSIDE [clearAll] — pairing
  /// survives logout because the device identity and the user session are
  /// independent layers (§9.3).
  static const _keyDeviceToken = 'device_token';

  final FlutterSecureStorage _storage;

  SecureCredentialStorage({FlutterSecureStorage? storage})
      : _storage = storage ?? const FlutterSecureStorage();

  String _key(String key) => '$keyNamespace$key';

  Future<void> saveToken(String token) async {
    await _storage.write(key: _key(_keyToken), value: token);
  }

  Future<String?> readToken() async {
    return _storage.read(key: _key(_keyToken));
  }

  Future<void> saveUserId(String userId) async {
    await _storage.write(key: _key(_keyUserId), value: userId);
  }

  Future<String?> readUserId() async {
    return _storage.read(key: _key(_keyUserId));
  }

  Future<void> saveUserName(String name) async {
    await _storage.write(key: _key(_keyUserName), value: name);
  }

  Future<String?> readUserName() async {
    return _storage.read(key: _key(_keyUserName));
  }

  Future<void> saveUserRoles(List<String> roles) async {
    await _storage.write(key: _key(_keyUserRoles), value: roles.join(','));
  }

  Future<List<String>> readUserRoles() async {
    final raw = await _storage.read(key: _key(_keyUserRoles));
    if (raw == null || raw.isEmpty) return [];
    return raw.split(',');
  }

  Future<void> saveUserPermissions(List<String> permissions) async {
    await _storage.write(
        key: _key(_keyUserPermissions), value: permissions.join(','));
  }

  Future<List<String>> readUserPermissions() async {
    final raw = await _storage.read(key: _key(_keyUserPermissions));
    if (raw == null || raw.isEmpty) return [];
    return raw.split(',');
  }

  Future<void> clearAll() async {
    await _storage.delete(key: _key(_keyToken));
    await _storage.delete(key: _key(_keyUserId));
    await _storage.delete(key: _key(_keyUserName));
    await _storage.delete(key: _key(_keyUserRoles));
    await _storage.delete(key: _key(_keyUserPermissions));
  }

  // -- Phase 16 device link (kept across logout) --------------------------

  Future<void> saveDeviceToken(String token) async {
    await _storage.write(key: _key(_keyDeviceToken), value: token);
  }

  Future<String?> readDeviceToken() async {
    return _storage.read(key: _key(_keyDeviceToken));
  }

  Future<void> clearDeviceToken() async {
    await _storage.delete(key: _key(_keyDeviceToken));
  }

  Future<bool> hasToken() async {
    final token = await readToken();
    return token != null && token.isNotEmpty;
  }
}
