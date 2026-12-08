import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'channel_call.dart';
import 'local_network.dart';

/// Credentials and address of the phone's own hotspot.
class HotspotInfo {
  const HotspotInfo(this.ssid, this.password, this.ip);
  final String ssid, password, ip;
}

/// A joined camera access point: the phone's address on it and the camera's.
class WifiJoin {
  const WifiJoin({required this.leaseId, this.ip, this.iface, this.cameraHost});
  final String? leaseId, ip, iface, cameraHost;
}

class NetworkLost {
  const NetworkLost(this.leaseId, this.reason);
  final String leaseId, reason;
}

/// Native network capabilities. Android and iOS implement them behind the
/// 'dapple/net' channel; desktop platforms only enumerate addresses.
abstract class NetworkPlatform {
  Future<List<LocalAddress>> addresses();
  Future<HotspotInfo> createHotspot();
  Future<void> releaseHotspot();
  Future<WifiJoin> joinCameraWifi({
    required String ssid,
    required String password,
    String? bssid,
  });
  Future<void> releaseCameraWifi({String? leaseId});
  Stream<NetworkLost> get lost;
}

class ChannelNetworkPlatform implements NetworkPlatform {
  const ChannelNetworkPlatform();
  static const _channel = MethodChannel('dapple/net');
  static const _events = EventChannel('dapple/net_events');
  static final Stream<NetworkLost> _lost = _events
      .receiveBroadcastStream()
      .map((e) => e as Map<dynamic, dynamic>)
      .where((e) => e['type'] == 'networkLost' && e['leaseId'] is String)
      .map((e) => NetworkLost(e['leaseId'] as String, '${e['reason'] ?? ''}'));

  @override
  Stream<NetworkLost> get lost => _lost;

  @override
  Future<List<LocalAddress>> addresses() async => [
    for (final a
        in (await channelCall(
              'net.addresses',
              ChannelDeadlines.quick,
              () => _channel.invokeListMethod<dynamic>('addresses'),
            ) ??
            const []))
      LocalAddress(
        (a as Map)['iface'] as String,
        a['ip'] as String,
        hotspot: a['hotspot'] as bool?,
      ),
  ];

  @override
  Future<HotspotInfo> createHotspot() async {
    final m =
        await channelCall(
          'net.createHotspot',
          ChannelDeadlines.hotspot,
          () => _channel.invokeMapMethod<String, dynamic>('createHotspot'),
        ) ??
        {};
    return HotspotInfo(
      m['ssid'] as String? ?? '',
      m['password'] as String? ?? '',
      m['ip'] as String? ?? '',
    );
  }

  @override
  Future<void> releaseHotspot() async {
    await channelCall(
      'net.releaseHotspot',
      ChannelDeadlines.quick,
      () => _channel.invokeMethod<dynamic>('releaseHotspot'),
    );
  }

  @override
  Future<WifiJoin> joinCameraWifi({
    required String ssid,
    required String password,
    String? bssid,
  }) async {
    final m =
        await channelCall(
          'net.joinCameraWifi',
          ChannelDeadlines.join,
          () => _channel.invokeMapMethod<String, dynamic>('joinCameraWifi', {
            'ssid': ssid,
            'password': password,
            'bssid': ?bssid,
          }),
        ) ??
        {};
    return WifiJoin(
      leaseId: m['leaseId'] as String?,
      ip: m['ip'] as String?,
      iface: m['iface'] as String?,
      cameraHost: m['cameraHost'] as String?,
    );
  }

  @override
  Future<void> releaseCameraWifi({String? leaseId}) async {
    await channelCall(
      'net.releaseCameraWifi',
      ChannelDeadlines.quick,
      () => _channel.invokeMethod<dynamic>('releaseCameraWifi', {'leaseId': ?leaseId}),
    );
  }
}

/// Address enumeration through dart:io, for desktop platforms and tests.
class DartNetworkPlatform implements NetworkPlatform {
  const DartNetworkPlatform();
  @override
  Stream<NetworkLost> get lost => const Stream<NetworkLost>.empty();

  @override
  Future<List<LocalAddress>> addresses() async => [
    for (final iface in await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    ))
      for (final ip in iface.addresses) LocalAddress(iface.name, ip.address),
  ];

  @override
  Future<HotspotInfo> createHotspot() =>
      Future.error(PlatformException(code: 'unsupported'));
  @override
  Future<void> releaseHotspot() async {}
  @override
  Future<WifiJoin> joinCameraWifi({
    required String ssid,
    required String password,
    String? bssid,
  }) => Future.error(PlatformException(code: 'unsupported'));
  @override
  Future<void> releaseCameraWifi({String? leaseId}) async {}
}
