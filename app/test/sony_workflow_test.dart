import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/services/ftp_ingest.dart';
import 'package:dapple/state/sony_connection.dart';
import 'package:dapple/services/sony/sony_controller.dart';

import 'sony_connection_state_test.dart' show MemorySonyPlatform, PairedCamera;

class RecordingCamera extends PairedCamera {
  RecordingCamera(super.platform);
  final writes = <SonyFtpSettings>[];
  bool reject = false;
  @override
  Future<void> configureFtp(SonyFtpSettings settings) async {
    if (reject) throw StateError('camera rejected update');
    writes.add(settings);
  }
}

void main() {
  test(
    'cancelled late receiver acquisition is released without FTP writes',
    () async {
      final platform = MemorySonyPlatform();
      final camera = RecordingCamera(platform);
      final gate = Completer<SonyReceiverInfo>();
      final started = Completer<void>();
      var running = false;
      var stops = 0;
      final state = SonyConnection(
        platform: platform,
        controller: camera,
        resolveCameraNetwork: () async =>
            const SonyCameraNetwork('192.168.1.5', '192.168.1.2'),
        startReceiver: () {
          started.complete();
          return gate.future;
        },
        stopReceiver: () async {
          running = false;
          stops++;
        },
      )..slot = 1;
      final connecting = state.connectAndReceive();
      await started.future;
      await state.stop();
      running = true;
      gate.complete(
        const SonyReceiverInfo(
          '192.168.1.2',
          2121,
          'u',
          'p',
          newlyStarted: true,
        ),
      );
      await connecting;
      expect(running, isFalse);
      expect(stops, 2);
      expect(camera.writes, isEmpty);
      state.dispose();
      await platform.source.close();
    },
  );
  test('cancel and reopen shares the in-flight camera discovery', () async {
    final platform = MemorySonyPlatform();
    final gate = Completer<SonyCameraNetwork>();
    final began = Completer<void>();
    var resolves = 0;
    final state = SonyConnection(
      platform: platform,
      controller: RecordingCamera(platform),
      resolveCameraNetwork: () {
        resolves++;
        began.complete();
        return gate.future;
      },
      startReceiver: () async =>
          throw StateError('viewfinder must preserve receiver'),
    );
    final cancelled = Completer<void>();
    final first = state.openViewfinderNetwork(
      direct: false,
      cancelled: cancelled.future,
    );
    await began.future;
    cancelled.complete();
    await expectLater(first, throwsStateError);
    final second = state.openViewfinderNetwork(
      direct: false,
      cancelled: Completer<void>().future,
    );
    await Future<void>.delayed(Duration.zero);
    expect(resolves, 1);
    gate.complete(const SonyCameraNetwork('192.168.1.5', '192.168.1.2'));
    final session = await second;
    expect(session.sourceAddress, '192.168.1.2');
    await session.close();
    state.dispose();
    await platform.source.close();
  });
  test(
    'shared route skips AP and syncs changed FTP IP with stable credentials',
    () async {
      final platform = MemorySonyPlatform();
      final camera = RecordingCamera(platform);
      var source = '192.168.1.2', starts = 0;
      var wanted = false;
      final state = SonyConnection(
        platform: platform,
        controller: camera,
        receiverEnabled: () => wanted,
        resolveCameraNetwork: () async =>
            SonyCameraNetwork('192.168.1.5', source),
        startReceiver: () async {
          starts++;
          wanted = true;
          return const SonyReceiverInfo(
            '192.168.50.139',
            2121,
            'stable-user',
            'stable-secret',
          );
        },
      )..slot = 1;
      await Future.wait([state.connectAndReceive(), state.connectAndReceive()]);
      expect(state.error, isNull);
      expect(state.networkConnected, isTrue);
      expect(state.automaticReceiveEnabled, isTrue);
      expect(starts, 1);
      expect(platform.hotspotCreates, 0);
      expect(camera.apWrites, 0);
      expect(camera.writes.single.host, source);
      await state.connectAndReceive();
      expect(camera.writes, hasLength(1));
      source = '10.209.62.184';
      platform.addresses = [
        {'iface': 'wlan0', 'ip': '192.168.50.139'},
        {'iface': 'wlan2', 'ip': source, 'hotspot': true},
      ];
      await state.connectAndReceive();
      expect(camera.writes, hasLength(2));
      expect(camera.writes.last.host, source);
      expect(camera.writes.last.user, 'stable-user');
      expect(camera.writes.last.password, 'stable-secret');
    source = '10.209.62.185';
    platform.addresses = [
        {'iface': 'wlan0', 'ip': '192.168.50.139'},
        {'iface': 'wlan2', 'ip': source, 'hotspot': true},
      ];
    camera.reject = true;
    await state.connectAndReceive();
    expect(state.configured, isFalse);
    expect(state.error, isNotNull);
      state.dispose();
      await platform.source.close();
    },
  );
  // Regression: before the route fix the camera was sent its own IP as the FTP
  // server, so it uploaded to itself and no photo ever reached the phone.
  test('camera peer address is never written as the FTP server', () async {
    final platform = MemorySonyPlatform()
      ..addresses = [
        {'iface': 'wlan0', 'ip': '192.168.50.139'},
        {'iface': 'wlan2', 'ip': '10.209.62.184', 'hotspot': true},
      ];
    final camera = RecordingCamera(platform);
    final state = SonyConnection(
      platform: platform,
      controller: camera,
      resolveCameraNetwork: () async =>
          const SonyCameraNetwork('10.209.62.15', '10.209.62.15'),
      startReceiver: () async =>
          const SonyReceiverInfo('10.209.62.184', 2121, 'u', 'p'),
    )..slot = 1;
    await state.connectAndReceive();
    expect(
      camera.writes.where((w) => w.host == '10.209.62.15'),
      isEmpty,
      reason: 'the camera must never be told to upload to itself',
    );
    expect(camera.writes.single.host, '10.209.62.184');
    expect(state.error, isNull);
    state.dispose();
    await platform.source.close();
  });
  // The address is resolved at run time; when the phone's own address on the
  // camera network changes, the camera must be rewritten without a reconnect.
  test('changed phone address is re-sent to the camera', () async {
    final platform = MemorySonyPlatform();
    final camera = RecordingCamera(platform);
    final events = StreamController<FtpEvent>.broadcast();
    var local = ['192.168.1.2'];
    final state = SonyConnection(
      platform: platform,
      controller: camera,
      receiverEvents: events.stream,
      resolveCameraNetwork: () async =>
          const SonyCameraNetwork('192.168.1.5', '192.168.1.2'),
      startReceiver: () async => SonyReceiverInfo(
        local.first,
        2121,
        'u',
        'p',
        localAddresses: local,
      ),
    )..slot = 1;
    await state.connectAndReceive();
    expect(camera.writes.single.host, '192.168.1.2');
    local = ['192.168.1.9'];
    platform.addresses = [
      {'iface': 'wlan2', 'ip': '192.168.1.9', 'hotspot': true},
    ];
    events.add(FtpEvent('addresses'));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(camera.writes, hasLength(2));
    expect(camera.writes.last.host, '192.168.1.9');
    expect(state.serverHost, '192.168.1.9');
    await events.close();
    state.dispose();
    await platform.source.close();
  });
  test(
    'old viewfinder callbacks cannot stop newer attempt or receiver',
    () async {
      final platform = MemorySonyPlatform();
      var stops = 0;
      final state = SonyConnection(
        platform: platform,
        startReceiver: () async =>
            const SonyReceiverInfo('192.168.1.2', 2121, 'u', 'p'),
        stopReceiver: () async {
          stops++;
        },
      );
      final old = Object(), current = Object();
      state.reportViewfinderPhase(SonyViewfinderPhase.connecting, owner: old);
      state.reportViewfinderPhase(
        SonyViewfinderPhase.connecting,
        owner: current,
      );
      state.reportViewfinderPhase(SonyViewfinderPhase.idle, owner: old);
      expect(state.viewfinderPhase, SonyViewfinderPhase.connecting);
      state.reportViewfinderPhase(
        SonyViewfinderPhase.streaming,
        owner: current,
      );
      expect(state.viewfinderPhase, SonyViewfinderPhase.streaming);
      expect(stops, 0);
      state.dispose();
      await platform.source.close();
    },
  );
}
