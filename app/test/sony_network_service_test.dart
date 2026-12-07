import 'dart:async';
import 'dart:io';

import 'package:dapple/camera/net/ssdp.dart';
import 'package:dapple/camera/net/camera_route.dart';
import 'package:dapple/camera/vendors/sony/sony_description.dart';
import 'package:dapple/camera/net/local_network.dart';
import 'package:dapple/camera/net/upnp_xml.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/camera_fakes.dart';
import 'sony_discovery_test.dart' show FakeSsdpSocket, cameraXml;

class FakeNetworkPorts implements RoutePorts {
  List<String> addresses = ['192.168.1.2', '10.0.0.2'];
  String? saved = '10.0.0.15';
  String xml = cameraXml();
  Object? httpError;
  final calls = <String>[];
  final remembered = <CameraRoute>[];
  @override
  Future<String?> savedCameraHost() async { calls.add('saved'); return saved; }
  @override
  Future<void> remember(CameraRoute route) async { remembered.add(route); }
  Future<String> httpGet(Uri uri) async {
    calls.add('http:$uri');
    if (httpError != null) throw httpError!;
    return xml;
  }
  @override
  void trace(String stage, [String detail = '']) { calls.add('$stage $detail'); }
}

class _FakeNet extends TestPlatform {
  _FakeNet(this.ports);
  final FakeNetworkPorts ports;
  @override
  Future<List<LocalAddress>> addresses() async {
    ports.calls.add('wifi');
    return [for (final ip in ports.addresses) LocalAddress('wlan0', ip)];
  }
}

RouteResolver makeResolver(FakeNetworkPorts ports, [SsdpDiscovery? discovery]) =>
    RouteResolver(
      network: LocalNetwork(_FakeNet(ports)),
      ports: ports,
      discovery: discovery ?? SsdpDiscovery(validate: SonyDescription.check),
      httpGet: ports.httpGet,
      validate: SonyDescription.check,
    );

void main() {
  test('saved host uses HTTP directly, validates identity and remembers', () async {
    final ports = FakeNetworkPorts();
    final service = makeResolver(ports, SsdpDiscovery(validate: SonyDescription.check, 
      socketFactory: (_) async => throw StateError('SSDP must not run'),
    ));
    final route = await service.resolve(expectedUdn: 'UUID:PAIRED');
    expect(route.source, RouteSource.savedHost);
    expect(route.localAddress, '10.0.0.2');
    expect(route.cameraHost, '10.0.0.15');
    expect(route.descriptionUrl, Uri.parse('http://10.0.0.15:64321/dd.xml'));
    expect(route.udn, 'uuid:paired');
    expect(ports.remembered, [route]);
  });

  test('manual precedes saved host and SSDP', () async {
    final ports = FakeNetworkPorts();
    final route = await makeResolver(ports).resolve(
      manualHost: '10.0.0.20', expectedUdn: 'uuid:paired');
    expect(route.source, RouteSource.manual);
    expect(route.cameraHost, '10.0.0.20');
    expect(ports.calls, isNot(contains('saved')));
    expect(ports.remembered, [route]);
  });

  test('invalid manual input is rejected before any IO', () async {
    for (final host in ['', 'camera.local', '127.0.0.1', '0.0.0.0',
        '256.1.1.1', '10.0.0.15:64321', 'http://10.0.0.15', '224.0.0.1', '::1']) {
      final ports = FakeNetworkPorts();
      await expectLater(makeResolver(ports).resolve(manualHost: host),
          throwsA(isA<RouteFailure>()
              .having((e) => e.stage, 'stage', 'manual')
              .having((e) => e.reason, 'reason', 'invalid_host')));
      expect(ports.calls.where((s) => s == 'wifi' || s == 'saved' || s.startsWith('http:')), isEmpty);
    }
  });

  test('saved UDN mismatch falls through to SSDP and reports trace', () async {
    final ports = FakeNetworkPorts()..xml = cameraXml('uuid:other');
    var binds = 0;
    final discovery = SsdpDiscovery(validate: SonyDescription.check, socketFactory: (_) async {
      binds++;
      final socket = FakeSsdpSocket();
      socket.onSend = socket.reply;
      return socket;
    }, httpGet: (_) async => cameraXml());
    final route = await makeResolver(ports, discovery)
        .resolve(expectedUdn: 'uuid:paired');
    expect(binds, 2);
    expect(route.source, RouteSource.ssdp);
    expect(route.localAddress, '10.0.0.2');
    expect(ports.calls.join('\n'), contains('saved_host reason=udn_mismatch'));
    expect(ports.remembered, [route]);
  });

  test('refresh skips saved host but still honors manual', () async {
    final ports = FakeNetworkPorts();
    final route = await makeResolver(ports).resolve(
      refresh: true, manualHost: '10.0.0.20');
    expect(route.source, RouteSource.manual);
    expect(ports.calls, isNot(contains('saved')));
  });

  test('local selection requires one distinct local /24 match and excludes peer', () {
    for (final addresses in [
      ['10.0.0.15'], ['192.168.1.2'], ['10.0.0.2', '10.0.0.3'],
      ['127.0.0.1', '169.254.0.1'],
    ]) {
      expect(addressOnSubnet(addresses, '10.0.0.15'), isNull);
    }
    expect(addressOnSubnet(
      ['10.0.0.15', '10.0.0.2', '10.0.0.2'], '10.0.0.15'), '10.0.0.2');
  });

  test('failed local selection cannot be returned from saved host or SSDP', () async {
    for (final addresses in [['10.0.0.15'], ['10.0.0.2', '10.0.0.3'], ['192.168.1.2']]) {
      final ports = FakeNetworkPorts()..addresses = addresses;
      final discovery = SsdpDiscovery(validate: SonyDescription.check, 
        timeout: const Duration(milliseconds: 5), retries: 0,
        socketFactory: (_) async {
          final socket = FakeSsdpSocket();
          socket.onSend = socket.reply;
          return socket;
        }, httpGet: (_) async => cameraXml(),
      );
      await expectLater(makeResolver(ports, discovery).resolve(),
          throwsA(isA<RouteFailure>().having((e) => e.stage, 'stage', 'ssdp')));
      expect(ports.remembered, isEmpty);
      expect(ports.calls.join('\n'), contains('saved_host reason=local_address_unavailable'));
    }
  });

  test('HTTP failure falls through and final failure has stage/reason and trace', () async {
    final ports = FakeNetworkPorts()..httpError = TimeoutException('secret');
    final discovery = SsdpDiscovery(validate: SonyDescription.check, 
      timeout: const Duration(milliseconds: 5), retries: 0,
      socketFactory: (_) async => FakeSsdpSocket(),
    );
    await expectLater(makeResolver(ports, discovery).resolve(
      manualHost: '10.0.0.20'), throwsA(isA<RouteFailure>()
        .having((e) => e.stage, 'stage', 'ssdp')
        .having((e) => e.reason, 'reason', 'timeout')));
    final trace = ports.calls.join('\n');
    expect(trace, contains('manual reason=timeout'));
    expect(trace, contains('saved_host reason=timeout'));
    expect(trace, contains('ssdp reason=timeout'));
    expect(trace, isNot(contains('secret')));
  });

  test('refresh actually bypasses the saved HTTP fast path', () async {
    final ports = FakeNetworkPorts();
    final discovery = SsdpDiscovery(validate: SonyDescription.check, socketFactory: (_) async {
      final socket = FakeSsdpSocket();
      socket.onSend = socket.reply;
      return socket;
    }, httpGet: (_) async => cameraXml());
    final route = await makeResolver(ports, discovery).resolve(refresh: true);
    expect(route.source, RouteSource.ssdp);
    expect(ports.calls.where((s) => s == 'saved' || s.startsWith('http:')), isEmpty);
  });

  test('description HTTP refuses redirects instead of following another camera', () async {
    var targetHits = 0;
    final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    target.listen((request) async {
      targetHits++;
      request.response.write('<root/>');
      await request.response.close();
    });
    final redirect = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    redirect.listen((request) async {
      request.response.statusCode = 302;
      request.response.headers.set(
        'location',
        'http://127.0.0.1:${target.port}/dd.xml',
      );
      await request.response.close();
    });
    addTearDown(() async {
      await redirect.close(force: true);
      await target.close(force: true);
    });
    await expectLater(
      localHttpGet(
        Uri.parse('http://127.0.0.1:${redirect.port}/dd.xml'),
      ),
      throwsA(isA<Exception>()),
    );
    expect(targetHits, 0);
  });
}
