import 'package:flutter/services.dart';

/// Encrypted key/value storage in the platform keystore. Credentials and
/// identities go through here, never through preferences or logs.
abstract class SecretStore {
  Future<String?> readSecret(String key);
  Future<void> writeSecret(String key, String value);
  Future<void> deleteSecret(String key);
}

/// Android Keystore / iOS Keychain behind the generic 'dapple/ble' channel.
class ChannelSecretStore implements SecretStore {
  const ChannelSecretStore();
  static const _channel = MethodChannel('dapple/ble');
  @override
  Future<String?> readSecret(String key) =>
      _channel.invokeMethod<String>('readSecret', {'key': key});
  @override
  Future<void> writeSecret(String key, String value) async {
    await _channel.invokeMethod<dynamic>('writeSecret', {
      'key': key,
      'value': value,
    });
  }

  @override
  Future<void> deleteSecret(String key) async {
    await _channel.invokeMethod<dynamic>('deleteSecret', {'key': key});
  }
}
