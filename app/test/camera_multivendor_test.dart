import 'package:dapple/camera/core/camera_driver.dart';
import 'package:dapple/camera/core/camera_registry.dart';
import 'package:dapple/camera/net/camera_route.dart';
import 'package:dapple/camera/net/local_network.dart';
import 'package:dapple/camera/net/ssdp.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sony_discovery_test.dart' show cameraXml;
import 'sony_network_service_test.dart' show FakeNetworkPorts;
import 'support/camera_fakes.dart';
import 'support/fake_camera.dart';
import 'support/session_probe.dart';

class _Net extends TestPlatform {
  @override
  Future<List<Map<dynamic, dynamic>>> networkAddresses() async => [
    {'iface': 'wlan0', 'ip': '10.0.0.2'},
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('scan', () {
    test('one failing brand does not hide the other brand\'s cameras', () async {
      final a = FakeCameraDriver(id: 'alpha')..scanError = StateError('ble off');
      final b = FakeCameraDriver(id: 'beta');
      final session = buildSession(platform: _Net(), registry: CameraRegistry([a, b]));
      await session.scan();
      expect(session.error, isNull);
      final devices = (session.state.details.devices);
      expect(devices.map((d) => d.driverId), ['beta']);
      session.dispose();
    });

    test('both brands failing is an error', () async {
      final a = FakeCameraDriver(id: 'alpha')..scanError = StateError('x');
      final b = FakeCameraDriver(id: 'beta')..scanError = StateError('y');
      final session = buildSession(platform: _Net(), registry: CameraRegistry([a, b]));
      await session.scan();
      expect(session.error, isNotNull);
      session.dispose();
    });

    test('both brands succeeding list both', () async {
      final session = buildSession(
        platform: _Net(),
        registry: CameraRegistry([FakeCameraDriver(id: 'alpha'), FakeCameraDriver(id: 'beta')]),
      );
      await session.scan();
      expect(session.state.details.devices.map((d) => d.driverId), ['alpha', 'beta']);
      session.dispose();
    });
  });

  group('registry', () {
    test('an unknown driver id is not silently the first driver', () {
      final r = CameraRegistry([FakeCameraDriver(id: 'alpha'), FakeCameraDriver(id: 'beta')]);
      expect(r.forDevice(const CameraDevice('1', 'x', driverId: 'beta'))!.id, 'beta');
      expect(r.forDevice(const CameraDevice('1', 'x', driverId: 'gamma')), isNull);
      expect(r.forDevice(const CameraDevice('1', 'x')), isNull);
      expect(r.forDevice(null), isNull);
    });

    test('connecting a camera of an unknown brand fails with a message', () async {
      final session = buildSession(platform: _Net(), registry: CameraRegistry([FakeCameraDriver(id: 'alpha')]));
      await session.connect(const CameraDevice('1', 'x', driverId: 'gamma'));
      expect(session.error, contains('不支持'));
      expect(session.selectedDevice, isNull);
      session.dispose();
    });

    test('identify names the driver that recognises the description', () {
      final r = CameraRegistry([
        FakeCameraDriver(id: 'alpha')..marker = 'AAA',
        FakeCameraDriver(id: 'beta')..marker = 'BBB',
      ]);
      expect(r.identify(Uri.parse('http://10.0.0.3/'), '<x>BBB</x>'), 'beta');
      expect(() => r.identify(Uri.parse('http://10.0.0.3/'), '<x>CCC</x>'), throwsFormatException);
    });

    test('dispose disposes every driver even when one throws', () async {
      final a = FakeCameraDriver(id: 'alpha')..disposeError = StateError('boom');
      final b = FakeCameraDriver(id: 'beta');
      await expectLater(CameraRegistry([a, b]).dispose(), throwsStateError);
      expect(a.disposed, isTrue);
      expect(b.disposed, isTrue);
    });
  });

  test('a discovered route carries the id of the driver that recognised it', () async {
    final alpha = FakeCameraDriver(id: 'alpha')..marker = 'AAA';
    final beta = FakeCameraDriver(id: 'beta')..marker = 'BBB';
    final registry = CameraRegistry([alpha, beta]);
    final ports = FakeNetworkPorts()..xml = '${cameraXml()}<!--BBB-->';
    final resolver = RouteResolver(
      network: LocalNetwork(_Net()),
      ports: ports,
      discovery: SsdpDiscovery(validate: registry.checkDescription, identify: registry.identify),
      httpGet: ports.httpGet,
      validate: registry.checkDescription,
      identify: registry.identify,
    );
    final route = await resolver.resolve(manualHost: '10.0.0.20');
    expect(route.driverId, 'beta');
  });
}
