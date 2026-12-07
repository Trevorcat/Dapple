import 'package:dapple/camera/receiver/ftp_backend.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/camera/net/local_network.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('FTP never advertises a cellular or VPN address to the camera', () {
    expect(preferredAddress([LocalAddress('rmnet_data0', '10.0.0.2'), LocalAddress('tun0', '10.8.0.1')]), isNull);
  });

  test('interface enumeration order does not change the camera address', () {
    final a = LocalAddress('ap0', '192.168.43.1');
    final b = LocalAddress('ap1', '192.168.44.1');
    expect(preferredAddress([a, b])?.ip, a.ip);
    expect(preferredAddress([b, a])?.ip, a.ip);
  });

  test('hotspot wins over Wi-Fi, and unusable IPv4 addresses are ignored', () {
    final hotspot = LocalAddress('swlan0', '192.168.55.1');
    expect(preferredAddress([LocalAddress('wlan0', '192.168.1.20'), hotspot])?.ip, hotspot.ip);
    expect(preferredAddress([LocalAddress('ap0', '169.254.3.1'), LocalAddress('ap1', '0.0.0.0')]), isNull);
  });

  test('native status hides cellular and VPN addresses in settings too', () async {
    const channel = MethodChannel('dapple/ftp');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => {
      'addresses': [
        {'iface': 'rmnet_data0', 'ip': '10.0.0.2'},
        {'iface': 'tun0', 'ip': '10.8.0.1'},
        {'iface': 'swlan0', 'ip': '192.168.55.1'},
      ],
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final status = await ChannelFtpBackend().status();
    expect(status.addresses.map((a) => a.ip), ['192.168.55.1']);
  });

  test('completion keeps the requested name when a duplicate is saved separately', () {
    final event = FtpEvent.fromMap({'type': 'done', 'name': 'DSC00001_1.ARW', 'sourceName': 'DSC00001.ARW'});
    expect(event.name, 'DSC00001_1.ARW');
    expect(event.sourceName, 'DSC00001.ARW');
    expect(FtpEvent.fromMap({'type': 'done', 'name': 'DSC00001.ARW'}).sourceName, isNull);
  });

  test('OPPO wlan2 hotspot reported by Android takes priority over home Wi-Fi', () async {
    const channel = MethodChannel('dapple/ftp');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => {
      'addresses': [
        {'iface': 'wlan0', 'ip': '192.168.50.139', 'hotspot': false},
        {'iface': 'wlan2', 'ip': '10.208.144.60', 'hotspot': true},
      ],
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final status = await ChannelFtpBackend().status();
    expect(preferredAddress(status.addresses)?.ip, '10.208.144.60');
    expect(preferredAddress(status.addresses)?.isHotspot, isTrue);
  });
}
