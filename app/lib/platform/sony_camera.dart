import 'package:flutter/services.dart';

class SonyDevice {
  const SonyDevice(this.id, this.name);
  final String id, name;
}

abstract class SonyGatt {
  Stream<Map<dynamic, dynamic>> get events;
  Future<List<SonyDevice>> scan();
  Future<int> connect(String id);
  Future<List<String>> characteristics();
  Future<Uint8List> read(String uuid);
  Future<void> write(String uuid, Uint8List value);
  Future<void> notify(String uuid, bool enabled);
  Future<void> disconnect();
  Future<bool> beginPairing() async => false;
}

class ChannelSonyCameraPlatform implements SonyGatt {
  const ChannelSonyCameraPlatform();
  static const _channel = MethodChannel('dapple/sony');
  static const _events = EventChannel('dapple/sony_events');
  static final Stream<Map<dynamic, dynamic>> _eventStream = _events
      .receiveBroadcastStream()
      .map((e) => e as Map<dynamic, dynamic>);
  @override
  Stream<Map<dynamic, dynamic>> get events => _eventStream;
  @override
  Future<List<SonyDevice>> scan() async => [
    for (final e in await _channel.invokeListMethod<dynamic>('scan') ?? [])
      SonyDevice(e['id'] as String, e['name'] as String? ?? 'Sony'),
  ];
  @override
  Future<int> connect(String id) async {
    final m = await _channel.invokeMapMethod<String, dynamic>('connect', {
      'id': id,
    });
    return (m?['maxWriteLength'] as num?)?.toInt() ?? 20;
  }

  @override
  Future<List<String>> characteristics() async =>
      (await _channel.invokeListMethod<String>('characteristics')) ?? [];
  @override
  Future<Uint8List> read(String uuid) async =>
      await _channel.invokeMethod<Uint8List>('read', {'uuid': uuid}) ??
      Uint8List(0);
  @override
  Future<void> write(String uuid, Uint8List value) async {
    await _channel.invokeMethod<dynamic>('write', {
      'uuid': uuid,
      'value': value,
    });
  }

  @override
  Future<void> notify(String uuid, bool enabled) async {
    await _channel.invokeMethod<dynamic>('notify', {
      'uuid': uuid,
      'enabled': enabled,
    });
  }

  @override
  Future<bool> beginPairing() async =>
      await _channel.invokeMethod<bool>('beginPairing') ?? false;
  @override
  Future<void> disconnect() async {
    await _channel.invokeMethod<dynamic>('disconnect');
  }

  Future<Map<String, dynamic>> createHotspot() async =>
      await _channel.invokeMapMethod<String, dynamic>('createHotspot') ?? {};
  Future<void> releaseHotspot() async {
    await _channel.invokeMethod<dynamic>('releaseHotspot');
  }

  Future<Map<String, dynamic>> joinCameraWifi({
    required String ssid,
    required String password,
    String? bssid,
  }) async =>
      await _channel.invokeMapMethod<String, dynamic>('joinCameraWifi', {
        'ssid': ssid,
        'password': password,
        'bssid': ?bssid,
      }) ??
      {};

  Future<void> releaseCameraWifi({String? leaseId}) async {
    await _channel.invokeMethod<dynamic>('releaseCameraWifi', {
      'leaseId': ?leaseId,
    });
  }

  Future<List<Map<dynamic, dynamic>>> networkAddresses() async =>
      (await _channel.invokeListMethod<dynamic>('networkAddresses') ?? [])
          .cast<Map<dynamic, dynamic>>();
  Future<String?> readSecret(String key) =>
      _channel.invokeMethod<String>('readSecret', {'key': key});
  Future<void> writeSecret(String key, String value) async {
    await _channel.invokeMethod<dynamic>('writeSecret', {
      'key': key,
      'value': value,
    });
  }

  Future<void> deleteSecret(String key) async {
    await _channel.invokeMethod<dynamic>('deleteSecret', {'key': key});
  }
}
