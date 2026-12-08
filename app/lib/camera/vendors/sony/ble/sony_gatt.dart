import 'package:flutter/services.dart';

import '../../../net/channel_call.dart';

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

class ChannelSonyGatt implements SonyGatt {
  const ChannelSonyGatt();
  static const _channel = MethodChannel('dapple/ble');
  static const _events = EventChannel('dapple/ble_events');
  static final Stream<Map<dynamic, dynamic>> _eventStream = _events
      .receiveBroadcastStream()
      .map((e) => e as Map<dynamic, dynamic>);
  @override
  Stream<Map<dynamic, dynamic>> get events => _eventStream;
  @override
  Future<List<SonyDevice>> scan() async => [
    for (final e in await channelCall(
          'ble.scan',
          ChannelDeadlines.scan,
          () => _channel.invokeListMethod<dynamic>('scan', sonyScanFilter),
        ) ??
        [])
      SonyDevice(e['id'] as String, e['name'] as String? ?? 'Sony'),
  ];
  @override
  Future<int> connect(String id) async {
    final m = await channelCall(
      'ble.connect',
      ChannelDeadlines.connect,
      () => _channel.invokeMapMethod<String, dynamic>('connect', {'id': id}),
    );
    return (m?['maxWriteLength'] as num?)?.toInt() ?? 20;
  }

  @override
  Future<List<String>> characteristics() async =>
      (await channelCall<List<String>?>(
        'ble.characteristics',
        ChannelDeadlines.gatt,
        () => _channel.invokeListMethod<String>('characteristics'),
      )) ??
      [];
  @override
  Future<Uint8List> read(String uuid) async =>
      await channelCall<Uint8List?>(
        'ble.read',
        ChannelDeadlines.gatt,
        () => _channel.invokeMethod<Uint8List>('read', {'uuid': uuid}),
      ) ??
      Uint8List(0);
  @override
  Future<void> write(String uuid, Uint8List value) async {
    await channelCall(
      'ble.write',
      ChannelDeadlines.gatt,
      () => _channel.invokeMethod<dynamic>('write', {'uuid': uuid, 'value': value}),
    );
  }

  @override
  Future<void> notify(String uuid, bool enabled) async {
    await channelCall(
      'ble.notify',
      ChannelDeadlines.gatt,
      () => _channel.invokeMethod<dynamic>('notify', {'uuid': uuid, 'enabled': enabled}),
    );
  }

  @override
  Future<bool> beginPairing() async =>
      await channelCall<bool?>(
        'ble.beginPairing',
        ChannelDeadlines.connect,
        () => _channel.invokeMethod<bool>('beginPairing'),
      ) ??
      false;
  @override
  Future<void> disconnect() async {
    await channelCall(
      'ble.disconnect',
      ChannelDeadlines.quick,
      () => _channel.invokeMethod<dynamic>('disconnect'),
    );
  }

}

/// What the generic Bluetooth plugin looks for when scanning for a Sony: its
/// two GATT service UUIDs or a model name. (Native code knows no brand.)
const sonyScanFilter = <String, dynamic>{
  'services': [
    '8000cc00-cc00-ffff-ffff-ffffffffffff',
    '8000ee00-ee00-ffff-ffff-ffffffffffff',
  ],
  'names': ['ILCE', 'Sony'],
  'fallbackName': 'Sony',
};
