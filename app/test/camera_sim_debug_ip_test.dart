// The debug-only "use the camera at this IP" route: no Bluetooth, no discovery, still the
// manual-address checks (same /24, description proves a Sony camera).
import 'dart:async';

import 'package:dapple/camera/net/camera_route.dart';
import 'package:dapple/camera/net/local_network.dart';
import 'package:dapple/camera/net/ssdp.dart';
import 'package:dapple/camera/vendors/sony/sony_description.dart';
import 'package:flutter_test/flutter_test.dart';

import '../tool/camera_sim/faults.dart';
import '../tool/camera_sim/http_server.dart';
import '../tool/camera_sim/sim_state.dart';
import 'support/camera_fakes.dart';

class _Lan extends TestPlatform {
  @override
  Future<List<Map<dynamic, dynamic>>> networkAddresses() async => [
    {'iface': 'wlan0', 'ip': '192.168.77.2'},
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('debugConnectToIp reaches the simulator route without Bluetooth', () async {
    final platform = _Lan();
    final asked = <Uri>[];
    final description = SimHttpServer(SimCameraState(), SimFaults()).description('192.168.77.9');
    final resolver = RouteResolver(
      network: LocalNetwork(platform),
      discovery: SsdpDiscovery(timeout: const Duration(milliseconds: 50), retries: 0, validate: SonyDescription.check),
      validate: SonyDescription.check,
      httpGet: (url) async {
        asked.add(url);
        return description;
      },
    );
    final session = buildSession(platform: platform, networkService: resolver);
    session.debugConnectToIp('192.168.77.9');
    final network = await session.parts.link.open(direct: false, cancelled: Completer<void>().future);
    expect(network.cameraHost, '192.168.77.9');
    expect(network.sourceAddress, '192.168.77.2');
    expect(network.descriptionUrl, Uri.parse('http://192.168.77.9:64321/dd.xml'));
    expect(asked.single.port, 64321);
    await network.close();
    session.dispose();
  });
}
