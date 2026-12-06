import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/services/sony/sony_controller.dart';
import 'package:dapple/services/sony/sony_protocol.dart';
import 'package:dapple/services/sony/sony_discovery.dart';

import 'sony_controller_test.dart' show FakeGatt;

class UuidGatt extends FakeGatt {
  List<int> uuid = List.generate(16, (i) => i);
  @override
  Future<Uint8List> read(String id) => id == SonyProtocol.uuid('cca2')
      ? Future.value(Uint8List.fromList(uuid))
      : super.read(id);
}

void main() {
  test('CCA2 UUID preserves byte order and rejects partial values', () async {
    final gatt = UuidGatt();
    final camera = SonyController(gatt);
    await camera.connect(const SonyDevice('1', 'Sony'), previouslyPaired: true);
    expect(
      await camera.readCameraUuid(),
      'uuid:00010203-0405-0607-0809-0a0b0c0d0e0f',
    );
    gatt.uuid = List.filled(15, 0);
    await expectLater(camera.readCameraUuid(), throwsFormatException);
    await camera.dispose();
    await gatt.bus.close();
  });

  test('discovery accepts paired camera only and reports the source it bound', () async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final udp = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    http.listen((r) async {
      final id = r.uri.path == '/paired' ? 'uuid:paired' : 'uuid:other';
      r.response.write(
        '<root><UDN>$id</UDN><service><serviceType>urn:schemas-sony-com:service:DigitalImaging:1</serviceType><SCPDURL>/did</SCPDURL></service></root>',
      );
      await r.response.close();
    });
    final sub = udp.listen((event) {
      if (event != RawSocketEvent.read) return;
      final packet = udp.receive();
      if (packet == null) return;
      for (final path in ['other', 'paired']) {
        udp.send(
          utf8.encode(
            'HTTP/1.1 200 OK\r\nLOCATION: http://127.0.0.1:${http.port}/$path\r\n\r\n',
          ),
          packet.address,
          packet.port,
        );
      }
    });
    final routes = <String>[];
    try {
      final url = await SonyDiscovery(port: udp.port, allowLoopback: true).find(
        cameraHost: '127.0.0.1',
        sourceAddress: '127.0.0.1',
        expectedUuid: 'UUID:PAIRED',
        onReachable: (peer, local) => routes.add('$peer/$local'),
      );
      expect(url.path, '/paired');
      expect(routes, ['127.0.0.1/127.0.0.1']);
    } finally {
      await sub.cancel();
      udp.close();
      await http.close(force: true);
    }
  });

  // Regression: the camera's own address was reported as a local source, so the
  // camera was told to upload to itself and FTP reception stopped silently.
  test('local source is the interface on the camera subnet, never the peer', () {
    expect(
      SonyDiscovery.preferredLocalAddress([
        '192.168.50.139',
        '10.209.62.184',
      ], '10.209.62.15'),
      '10.209.62.184',
    );
    expect(
      SonyDiscovery.preferredLocalAddress([
        '10.209.62.15',
        '10.209.62.184',
      ], '10.209.62.15'),
      '10.209.62.184',
    );
    expect(
      SonyDiscovery.preferredLocalAddress(['10.209.62.15'], '10.209.62.15'),
      isNull,
    );
    expect(
      SonyDiscovery.preferredLocalAddress(['192.168.50.139'], '10.209.62.15'),
      isNull,
    );
    expect(
      SonyDiscovery.preferredLocalAddress([
        '10.209.62.184',
        '10.209.62.99',
      ], '10.209.62.15'),
      isNull,
    );
    expect(
      SonyDiscovery.preferredLocalAddress([
        '127.0.0.1',
        '169.254.10.20',
      ], '10.209.62.15'),
      isNull,
    );
  });
}
