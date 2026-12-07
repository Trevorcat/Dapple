import 'support/session_probe.dart';
import 'dart:async';

import 'package:dapple/camera/session/camera_session.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/camera/vendors/sony/ble/sony_ble.dart';
import 'package:dapple/camera/net/network_platform.dart';
import 'package:flutter_test/flutter_test.dart';
import 'support/camera_fakes.dart';

class NetworkPlatform extends TestPlatform {
  final eventsController = StreamController<Map<dynamic, dynamic>>.broadcast();
  final order = <String>[];
  final releases = <String?>[];
  int joins = 0;
  String? saved;
  Completer<WifiJoin>? firstJoin;
  Completer<void>? releaseGate;
  List<Map<dynamic, dynamic>> addressRows = [
    {'iface': 'wlan0', 'ip': '192.168.50.139'},
  ];
  @override
  Stream<Map<dynamic, dynamic>> get events => eventsController.stream;
  @override
  Future<String?> readSecret(String key) async => saved;
  @override
  Future<void> writeSecret(String key, String value) async {
    saved = value;
  }

  @override
  Future<void> disconnect() async {}
  @override
  Future<void> releaseHotspot() async {
    order.add('releaseHotspot');
  }

  @override
  Future<WifiJoin> joinCameraWifi({
    required String ssid,
    required String password,
    String? bssid,
  }) async {
    order.add('join');
    final join = ++joins;
    if (join == 1 && firstJoin != null) return firstJoin!.future;
    return WifiJoin(
      leaseId: 'lease-$join',
      ip: '192.168.122.2',
      iface: 'wlan0',
      cameraHost: '192.168.122.1',
    );
  }

  @override
  Future<void> releaseCameraWifi({String? leaseId}) async {
    releases.add(leaseId);
    await releaseGate?.future;
  }

  @override
  Future<List<Map<dynamic, dynamic>>> networkAddresses() async => addressRows;
}

class GuardedApp extends AppState {
  GuardedApp(this.connection) : super.demo();
  final CameraSession connection;
  @override
  CameraSession? get cameraOrNull => connection;
}

class NetworkCamera extends SonyBle {
  NetworkCamera(this.native) : super(native);
  final NetworkPlatform native;
  int remoteCalls = 0, ftpWrites = 0;
  @override
  bool get paired => true;
  @override
  Future<SonyCameraAccessPoint> prepareCameraAccessPoint({
    Future<void>? cancelled,
  }) async {
    native.order.add('cameraAP');
    return const SonyCameraAccessPoint(
      ssid: 'private-camera-ssid',
      password: 'private-camera-password',
    );
  }

  @override
  Future<String> readCameraUuid() async => 'uuid:network';

  @override
  Future<void> prepareRemoteControl() async {
    remoteCalls++;
  }

  @override
  Future<void> configureFtp(SonyFtpSettings settings) async {
    ftpWrites++;
  }
}

void main() {
  test('upstream Wi-Fi plus a system hotspot discovers across both networks instead of selecting the upstream interface', () async {
    final native = NetworkPlatform()
      ..addressRows = [
        {'iface': 'wlan0', 'ip': '192.168.50.139'},
        {'iface': 'wlan2', 'ip': '10.209.62.184'},
      ];
    final state = buildSession(
      platform: native,
      controller: NetworkCamera(native),
      resolveCameraNetwork: () async =>
          const FixedRoute('10.209.62.15', '10.209.62.184'),
      startReceiver: () async =>
          throw StateError('must not change photo reception'),
    );
    final session = await state.openViewfinderNetwork(
      direct: false,
      cancelled: Completer<void>().future,
    );
    expect(
      session.sourceAddress,
      '10.209.62.184',
      reason: 'the verified route comes from the shared network resolver',
    );
    expect(native.joins, 0);
    await session.close();
    state.dispose();
    await Future<void>.delayed(Duration.zero);
    await native.eventsController.close();
  });
  test('shared Wi-Fi ignores an old hotspot profile and does not configure FTP or AP slots', () async {
    final native = NetworkPlatform();
    final camera = NetworkCamera(native);
    final state =
        buildSession(
            platform: native,
            controller: camera,
            resolveCameraNetwork: () async =>
                const FixedRoute('192.168.50.15', '192.168.50.139'),
            automaticHotspot: true,
            startReceiver: () async => throw StateError('must not start FTP'),
          )
          ..serverHost = '10.94.74.77'
          ..cameraHost = '10.94.74.15';
    final session = await state.openViewfinderNetwork(
      direct: false,
      cancelled: Completer<void>().future,
    );
    expect(session.sourceAddress, '192.168.50.139');
    expect(session.cameraHost, '192.168.50.15');
    expect(native.order, isEmpty);
    expect(camera.ftpWrites, 0);
    expect(camera.remoteCalls, 1);
    await session.close();
    state.dispose();
    await Future<void>.delayed(Duration.zero);
    await native.eventsController.close();
  });
  test(
    'FTP stays blocked until asynchronous camera network release finishes',
    () async {
      final native = NetworkPlatform(),
          camera = NetworkCamera(NetworkPlatform());
      final state = buildSession(
        platform: native,
        controller: camera,
        startReceiver: () async => throw StateError('must not start FTP'),
        stopReceiver: () async {},
      );
      final session = await state.openViewfinderNetwork(
        direct: true,
        cancelled: Completer<void>().future,
      );
      native.releaseGate = Completer<void>();
      final closing = session.close();
      await Future<void>.delayed(Duration.zero);
      expect(state.cameraWifiInUse, isTrue);
      final app = GuardedApp(state)..settings.ftpEnabled = true;
      await app.setFtpEnabled(true);
      expect(
        app.settings.ftpEnabled,
        isTrue,
        reason: 'a temporary network conflict must preserve receive preference',
      );
      expect(app.ftpError, contains('先停止取景'));
      expect(app.ftpRunning, isFalse);
      await app.setFtpEnabled(false); // stopping is always allowed
      native.releaseGate!.complete();
      await closing;
      expect(state.cameraWifiInUse, isFalse);
      app.dispose();
      state.dispose();
      await Future<void>.delayed(Duration.zero);
      await native.eventsController.close();
    },
  );
  test(
    'a loss immediately after join is replayed to a later page listener',
    () async {
      final native = NetworkPlatform();
      final state = buildSession(
        platform: native,
        controller: NetworkCamera(native),
        resolveCameraNetwork: () async =>
            const FixedRoute('10.209.62.15', '10.209.62.184'),
        startReceiver: () async => throw StateError('must not start FTP'),
        stopReceiver: () async {},
      );
      final session = await state.openViewfinderNetwork(
        direct: true,
        cancelled: Completer<void>().future,
      );
      native.eventsController.add({
        'type': 'networkLost',
        'leaseId': 'lease-1',
        'reason': 'lost',
      });
      await Future<void>.delayed(Duration.zero);
      await session.networkLost.first.timeout(const Duration(seconds: 1));
      await session.close();
      state.dispose();
      await Future<void>.delayed(Duration.zero);
      await native.eventsController.close();
    },
  );
  test('direct viewfinder pauses FTP and joins camera AP without CCA3 or FTP provisioning', () async {
    final native = NetworkPlatform(), cancelled = Completer<void>();
    final camera = NetworkCamera(native);
    final state = buildSession(
      platform: native,
      controller: camera,
      startReceiver: () async => throw StateError('must not start FTP'),
      stopReceiver: () async {
        native.order.add('stopFTP');
      },
    );
    final session = await state.openViewfinderNetwork(
      direct: true,
      cancelled: cancelled.future,
    );
    expect(native.order, ['stopFTP', 'releaseHotspot', 'cameraAP', 'join']);
    expect(camera.remoteCalls, 0);
    expect(camera.ftpWrites, 0);
    expect(state.receiverPausedForViewfinder, isTrue);
    expect(session.sourceAddress, '192.168.122.2');
    expect(session.cameraHost, '192.168.122.1');
    expect(native.saved, isNot(contains('private-camera-')));
    await state.configure();
    expect(camera.ftpWrites, 0);
    expect(state.error, contains('先停止取景'));
    await session.close();
    expect(native.releases, ['lease-1']);
    expect(state.receiverPausedForViewfinder, isTrue);
    state.dispose();
    await Future<void>.delayed(Duration.zero);
    await native.eventsController.close();
  });
  test('late cancelled join and old networkLost cannot release a new camera network', () async {
    final native = NetworkPlatform()
      ..firstJoin = Completer<WifiJoin>();
    final state = buildSession(
      platform: native,
      controller: NetworkCamera(native),
      resolveCameraNetwork: () async =>
          const FixedRoute('10.209.62.15', '10.209.62.184'),
      startReceiver: () async => throw StateError('must not start FTP'),
      stopReceiver: () async {},
    );
    final firstCancelled = Completer<void>();
    final first = state.openViewfinderNetwork(
      direct: true,
      cancelled: firstCancelled.future,
    );
    final firstFailure = expectLater(first, throwsStateError);
    await Future<void>.delayed(Duration.zero);
    firstCancelled.complete();
    await firstFailure;
    final second = await state.openViewfinderNetwork(
      direct: true,
      cancelled: Completer<void>().future,
    );
    var lost = 0;
    final lostSub = second.networkLost.listen((_) {
      lost++;
    });
    native.firstJoin!.complete(
      const WifiJoin(leaseId: 'lease-1', ip: '192.168.122.2', iface: 'wlan0'),
    );
    native.eventsController.add({
      'type': 'networkLost',
      'leaseId': 'lease-1',
      'reason': 'lost',
    });
    await Future<void>.delayed(Duration.zero);
    expect(lost, 0);
    expect(native.releases, isNot(contains('lease-2')));
    native.eventsController.add({
      'type': 'networkLost',
      'leaseId': 'lease-2',
      'reason': 'lost',
    });
    await Future<void>.delayed(Duration.zero);
    expect(lost, 1);
    await lostSub.cancel();
    await second.close();
    expect(native.releases.last, 'lease-2');
    state.dispose();
    await Future<void>.delayed(Duration.zero);
    await native.eventsController.close();
  });
}
