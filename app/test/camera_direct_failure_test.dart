import 'dart:async';

import 'package:dapple/camera/core/camera_driver.dart';
import 'package:dapple/camera/core/camera_registry.dart';
import 'package:dapple/camera/net/network_platform.dart';
import 'package:dapple/camera/net/trace.dart';
import 'package:dapple/camera/receiver/receiver.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/camera_fakes.dart';
import 'support/fake_camera.dart';
import 'support/session_probe.dart';

class _Platform extends TestPlatform {
  Object? joinError = StateError('camera AP unreachable');
  Object? releaseError;
  int releases = 0;
  @override
  Future<List<Map<dynamic, dynamic>>> networkAddresses() async => [
    {'iface': 'wlan0', 'ip': '192.168.1.2'},
  ];
  @override
  Future<WifiJoin> joinCameraWifi({required String ssid, required String password, String? bssid}) =>
      Future.error(joinError!);
  @override
  Future<void> releaseCameraWifi({String? leaseId}) async {
    releases++;
    if (releaseError != null) throw releaseError!;
  }

  @override
  Future<void> disconnect() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a failed direct connect brings photo receiving back and shows the original failure', () async {
    final swallowed = <String>[];
    swallowedErrorHook = (where, e, st) => swallowed.add(where);
    addTearDown(() => swallowedErrorHook = null);
    final platform = _Platform()..releaseError = StateError('release also failed');
    final fake = FakeCameraDriver(id: 'fake')..isPaired = true;
    var pauses = 0, acquires = 0;
    final session = buildSession(
      platform: platform,
      registry: CameraRegistry([fake]),
      resolveCameraNetwork: () async => const FixedRoute('192.168.1.3', '192.168.1.2'),
      pauseReceiver: () async => pauses++,
      startReceiver: () async {
        acquires++;
        return const ReceiverInfo('192.168.1.2', 2121, 'u', 'p');
      },
      receiverEnabled: () => true,
    );
    await session.initialize(reconnect: false);
    session.parts.core.device = const CameraDevice('fake-1', 'FX-100', driverId: 'fake');
    session.configured = true;
    session.slot = 1;
    session.parts.receive.autoReconnect = true;

    Object? failure;
    try {
      await session.openViewfinderNetwork(direct: true, cancelled: Completer<void>().future);
    } catch (e) {
      failure = e;
    }
    expect(failure.toString(), contains('相机直连 Wi-Fi 未能就绪'), reason: 'the join failure, not the release failure');
    expect(platform.releases, greaterThan(0));
    expect(swallowed, contains('WifiLeases.release'));
    expect(pauses, 1);

    // Receiving is restored: the pause flag is cleared and the receiver is
    // acquired again (the reconnect ran).
    for (var i = 0; i < 50 && acquires == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(session.receiverPausedForViewfinder, isFalse);
    expect(session.parts.receive.autoReconnect, isTrue);
    expect(acquires, greaterThan(0), reason: 'the receiver resumes after the failed direct connect');
    session.dispose();
  });
}
