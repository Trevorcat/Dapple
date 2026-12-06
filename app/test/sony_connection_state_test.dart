import 'dart:async';
import 'dart:convert';

import 'package:dapple/state/sony_connection.dart';
import 'package:dapple/services/ftp_ingest.dart';
import 'package:dapple/services/sony/sony_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';

class MemorySonyPlatform extends ChannelSonyCameraPlatform {
  String? saved;
  int scans = 0, releases = 0, disconnects = 0;
  Completer<Map<String, dynamic>>? hotspot;
  int hotspotCreates = 0;
  Object? hotspotError;
  List<Map<dynamic, dynamic>> addresses = [
    {'iface': 'wlan2', 'ip': '192.168.1.2', 'hotspot': true},
  ];
  final source = StreamController<Map<dynamic, dynamic>>.broadcast();
  @override
  Stream<Map<dynamic, dynamic>> get events => source.stream;
  @override
  Future<String?> readSecret(String key) async => saved;
  @override
  Future<void> writeSecret(String key, String value) async {
    saved = value;
  }

  @override
  Future<List<SonyDevice>> scan() async {
    scans++;
    return [];
  }

  @override
  Future<void> disconnect() async {
    disconnects++;
  }

  @override
  Future<void> releaseHotspot() async {
    releases++;
  }

  @override
  Future<Map<String, dynamic>> createHotspot() {
    hotspotCreates++;
    if (hotspotError != null) return Future.error(hotspotError!);
    return hotspot!.future;
  }

  @override
  Future<List<Map<dynamic, dynamic>>> networkAddresses() async => addresses;
}

class PairedCamera extends SonyController {
  PairedCamera(super.platform) {
    slots = [''];
  }
  int apWrites = 0, ftpWrites = 0;
  int connects = 0, remotePreparations = 0;
  bool connectionPaired = true;
  Completer<void>? remoteGate;
  Completer<void>? apGate;
  Object? apError;
  @override
  bool get paired => connectionPaired;
  @override
  Future<void> connect(
    SonyDevice device, {
    bool previouslyPaired = false,
  }) async {
    connects++;
    connectionPaired = true;
  }

  @override
  Future<void> prepareRemoteControl() async {
    remotePreparations++;
    await remoteGate?.future;
  }

  @override
  Future<void> configureAccessPoint({
    required String ssid,
    required String password,
  }) async {
    apWrites++;
    await apGate?.future;
    if (apError != null) throw apError!;
  }

  @override
  Future<void> configureFtp(SonyFtpSettings settings) async {
    ftpWrites++;
  }
}

void main() {
  test(
    'automatic hotspot errors explain the next action without platform jargon',
    () async {
      final platform = MemorySonyPlatform()
        ..hotspotError = PlatformException(code: 'hotspot_unsupported');
      final state = SonyConnection(
        platform: platform,
        controller: PairedCamera(platform),
        automaticHotspot: true,
        startReceiver: () async =>
            const SonyReceiverInfo('192.168.1.2', 2121, 'u', 'p'),
      )..slot = 1;
      await state.configure();
      expect(state.error, contains('Dapple 没能自动开启手机热点'));
      expect(state.error, contains('个人热点'));
      expect(state.error, isNot(contains('固定')));
      expect(state.error, isNot(contains('此系统')));
      state.dispose();
      await platform.source.close();
    },
  );
  test('hotspot failures retain a safe network-stage explanation without platform payloads', () async {
    final platform = MemorySonyPlatform()
      ..hotspotError = PlatformException(
        code: 'hotspot',
        message: 'password=secret-credential',
      );
    final camera = PairedCamera(platform);
    final state =
        SonyConnection(
            platform: platform,
            controller: camera,
            automaticHotspot: true,
            startReceiver: () async =>
                const SonyReceiverInfo('192.168.1.2', 2121, 'u', 'p'),
          )
          ..slot = 1
          ..configured = true;
    await expectLater(
      state.prepareViewfinder(),
      throwsA(
        isA<SonyPreparationFailure>().having(
          (error) => error.userMessage,
          'safe message',
          contains('手机热点连接没有建立'),
        ),
      ),
    );
    expect(state.error, isNot(contains('secret-credential')));
    expect(state.configured, isFalse);
    expect(camera.remotePreparations, 0);
    state.dispose();
    await Future<void>.delayed(Duration.zero);
    await platform.source.close();
  });
  test('viewfinder preparation restores BLE and runtime network before sharing remote permission', () async {
    final platform = MemorySonyPlatform()
      ..saved = jsonEncode({
        'deviceId': 'camera-1',
        'deviceName': 'ILCE-7RM5',
        'paired': true,
        'ssid': 'remembered-wifi',
        'usePhoneHotspot': false,
      });
    final camera = PairedCamera(platform)
      ..connectionPaired = false
      ..remoteGate = Completer<void>();
    var receiverStarts = 0, receiverStops = 0;
    final state = SonyConnection(
      platform: platform,
      controller: camera,
      startReceiver: () async {
        receiverStarts++;
        return const SonyReceiverInfo('192.168.1.2', 2121, 'u', 'p');
      },
      stopReceiver: () async {
        receiverStops++;
      },
    );
    final first = state.prepareViewfinder(), second = state.prepareViewfinder();
    await Future<void>.delayed(Duration.zero);
    expect(camera.connects, 1);
    expect(camera.remotePreparations, 1);
    expect(receiverStarts, 1);
    expect(receiverStops, 0);
    expect(platform.releases, 0);
    camera.remoteGate!.complete();
    await Future.wait([first, second]);
    expect(camera.apWrites, 1);
    expect(camera.ftpWrites, 1);
    state.dispose();
    await Future<void>.delayed(Duration.zero);
    await platform.source.close();
  });
  test('cold viewfinder start recreates a missing hotspot despite saved configured state', () async {
    final platform = MemorySonyPlatform()
      ..saved = jsonEncode({
        'deviceId': 'camera-1',
        'deviceName': 'ILCE-7RM5',
        'paired': true,
        'configured': true,
        'usePhoneHotspot': true,
        'slot': 1,
        'serverHost': '192.168.0.2',
        'cameraHost': '192.168.0.5',
      })
      ..hotspot = (Completer<Map<String, dynamic>>()
        ..complete({
          'ssid': 'current-ap',
          'password': 'password',
          'ip': '192.168.1.2',
        }));
    final camera = PairedCamera(platform)..connectionPaired = false;
    final state = SonyConnection(
      platform: platform,
      controller: camera,
      startReceiver: () async =>
          const SonyReceiverInfo('192.168.1.2', 2121, 'u', 'p'),
    );
    await state.prepareViewfinder();
    expect(platform.hotspotCreates, 1);
    expect(state.hotspotOwned, isTrue);
    expect(state.serverHost, '192.168.1.2');
    expect(state.cameraHost, isEmpty);
    expect(camera.ftpWrites, 1);
    expect(camera.remotePreparations, 1);
    state.dispose();
    await Future<void>.delayed(Duration.zero);
    await platform.source.close();
  });
  test('failed runtime configuration prevents remote preparation even if profile says configured', () async {
    final platform = MemorySonyPlatform()
      ..saved = jsonEncode({
        'configured': true,
        'slot': 1,
        'ssid': 'wifi',
        'usePhoneHotspot': false,
      });
    final camera = PairedCamera(platform)
      ..apError = StateError('camera refused AP');
    final state = SonyConnection(
      platform: platform,
      controller: camera,
      startReceiver: () async =>
          const SonyReceiverInfo('192.168.1.2', 2121, 'u', 'p'),
    );
    await expectLater(state.prepareViewfinder(), throwsStateError);
    expect(state.configured, isFalse);
    expect(camera.remotePreparations, 0);
    expect(camera.ftpWrites, 0);
    state.dispose();
    await Future<void>.delayed(Duration.zero);
    await platform.source.close();
  });
  test('viewfinder waits for an active configuration instead of racing its busy state', () async {
    final platform = MemorySonyPlatform();
    final camera = PairedCamera(platform)..apGate = Completer<void>();
    final state =
        SonyConnection(
            platform: platform,
            controller: camera,
            startReceiver: () async =>
                const SonyReceiverInfo('192.168.1.2', 2121, 'u', 'p'),
          )
          ..ssid = 'wifi'
          ..slot = 1;
    final configuring = state.configure();
    final preparing = state.prepareViewfinder();
    await Future<void>.delayed(Duration.zero);
    expect(camera.remotePreparations, 0);
    camera.apGate!.complete();
    await configuring;
    await preparing;
    expect(camera.apWrites, 1);
    expect(camera.remotePreparations, 1);
    state.dispose();
    await Future<void>.delayed(Duration.zero);
    await platform.source.close();
  });
  test(
    'restored profile does not overwrite an active receiver peer snapshot',
    () async {
      final platform = MemorySonyPlatform()
        ..saved = jsonEncode({'cameraHost': '192.168.0.9'});
      final state = SonyConnection(
        platform: platform,
        initialReceiverStatus: FtpStatus(
          running: true,
          authenticated: 1,
          peers: ['192.168.1.5'],
        ),
        startReceiver: () async =>
            const SonyReceiverInfo('192.168.1.2', 2121, 'dapple', 'password'),
      );
      await state.initialize(reconnect: false);
      expect(state.ftpAuthenticated, isTrue);
      expect(state.cameraHost, '192.168.1.5');
      state.dispose();
      await Future<void>.delayed(Duration.zero);
      await platform.source.close();
    },
  );
  test(
    'a cleared camera slot invalidates a matching saved FTP profile',
    () async {
      final platform = MemorySonyPlatform()
        ..saved = jsonEncode({
          'deviceId': 'camera-1',
          'deviceName': 'ILCE-7RM5',
          'slot': 1,
          'ssid': 'saved-ap',
          'password': 'saved-password',
          'usePhoneHotspot': false,
          'paired': true,
          'configured': true,
          'apProfile': jsonEncode(['saved-ap', 'saved-password']),
          'ftpProfile': jsonEncode([
            1,
            '192.168.1.2',
            2121,
            'dapple',
            'password',
          ]),
        });
      final camera = PairedCamera(platform);
      final state = SonyConnection(
        platform: platform,
        controller: camera,
        startReceiver: () async =>
            const SonyReceiverInfo('192.168.1.2', 2121, 'dapple', 'password'),
      );
      await state.initialize(reconnect: false);
      await state.connect(state.selectedDevice!, restore: true);
      await state.configure();
      expect(camera.ftpWrites, 1);
      state.dispose();
      await Future<void>.delayed(Duration.zero);
      await platform.source.close();
    },
  );
  test(
    'restores a device without scanning or claiming FTP authentication',
    () async {
      final platform = MemorySonyPlatform()
        ..saved = jsonEncode({
          'deviceId': 'camera-1',
          'deviceName': 'ILCE-7RM5',
          'slot': 3,
          'ssid': 'saved-ap',
          'password': 'saved-password',
          'usePhoneHotspot': false,
          'paired': true,
          'configured': false,
        });
      final state = SonyConnection(
        platform: platform,
        startReceiver: () async =>
            const SonyReceiverInfo('192.168.1.2', 2121, 'dapple', 'password'),
      );
      await state.initialize(reconnect: false);
      expect(state.selectedDevice?.id, 'camera-1');
      expect(state.slot, 3);
      expect(state.ssid, 'saved-ap');
      expect(state.ftpAuthenticated, isFalse);
      expect(platform.scans, 0);
      state.dispose();
      await Future<void>.delayed(Duration.zero);
      await platform.source.close();
    },
  );

  test('selects an existing Dapple slot before an empty slot and never an unrelated slot', () {
    expect(SonyConnection.safeSlot(['Studio', '', 'Dapple']), 3);
    expect(SonyConnection.safeSlot(['Studio', '\u0000', 'Other']), isNull);
    expect(SonyConnection.safeSlot(['Studio', 'Other']), isNull);
  });

  test(
    'occupied or sentinel slots cannot be configured without confirmation',
    () async {
      final platform = MemorySonyPlatform();
      final camera = PairedCamera(platform)..slots = ['FTP1', '\u0000'];
      var receiverStarts = 0;
      final state = SonyConnection(
        platform: platform,
        controller: camera,
        automaticHotspot: false,
        startReceiver: () async {
          receiverStarts++;
          return const SonyReceiverInfo(
            '192.168.1.2',
            2121,
            'dapple',
            'password',
          );
        },
      )..ssid = 'wifi';
      state.slot = 1;
      await state.configure(force: true);
      expect(camera.apWrites, 0);
      expect(camera.ftpWrites, 0);
      expect(receiverStarts, 0);
      expect(state.error, contains('确认'));
      state.slot = 2;
      await state.configure(force: true);
      expect(camera.ftpWrites, 0);
      expect(state.error, isNotNull);
      state.dispose();
      await Future<void>.delayed(Duration.zero);
      await platform.source.close();
    },
  );

  test(
    'overwrite approval is tied to slot name and expires on reconnect',
    () async {
      final platform = MemorySonyPlatform();
      final camera = PairedCamera(platform)
        ..slots = ['FTP1', 'Studio', '\u0000'];
      final state =
          SonyConnection(
              platform: platform,
              controller: camera,
              automaticHotspot: false,
              startReceiver: () async => const SonyReceiverInfo(
                '192.168.1.2',
                2121,
                'dapple',
                'password',
              ),
            )
            ..slot = 2
            ..ssid = 'wifi';
      expect(state.confirmSlotOverwrite(1, 'Studio'), isFalse);
      expect(state.confirmSlotOverwrite(2, 'Studio'), isTrue);
      await state.configure();
      expect(camera.ftpWrites, 1);
      camera.slots[1] = 'Changed';
      await state.configure(force: true);
      expect(camera.ftpWrites, 1);
      expect(state.slotNeedsConfirmation, isTrue);
      expect(state.confirmSlotOverwrite(2, 'Changed'), isTrue);
      await state.connect(
        const SonyDevice('camera-1', 'ILCE-7RM5'),
        restore: true,
      );
      state.slot = 2;
      await state.configure(force: true);
      expect(camera.ftpWrites, 1);
      expect(state.slotNeedsConfirmation, isTrue);
      state.slot = 3;
      expect(state.confirmSlotOverwrite(3, '\u0000'), isFalse);
      state.dispose();
      await Future<void>.delayed(Duration.zero);
      await platform.source.close();
    },
  );

  test('TCP clients alone do not mean authenticated camera', () async {
    final platform = MemorySonyPlatform();
    final ftp = StreamController<FtpEvent>.broadcast();
    final state = SonyConnection(
      platform: platform,
      startReceiver: () async =>
          const SonyReceiverInfo('192.168.1.2', 2121, 'dapple', 'password'),
      receiverEvents: ftp.stream,
    );
    ftp.add(FtpEvent('clients', count: 1));
    await Future<void>.delayed(Duration.zero);
    expect(state.ftpAuthenticated, isFalse);
    state.dispose();
    await Future<void>.delayed(Duration.zero);
    await ftp.close();
    await platform.source.close();
  });

  test(
    'one of two authenticated sessions closing does not disconnect the camera',
    () async {
      final platform = MemorySonyPlatform();
      final ftp = StreamController<FtpEvent>.broadcast();
      final state = SonyConnection(
        platform: platform,
        startReceiver: () async =>
            const SonyReceiverInfo('192.168.1.2', 2121, 'dapple', 'password'),
        receiverEvents: ftp.stream,
      );
      ftp.add(FtpEvent('authenticated', peer: '192.168.1.5'));
      ftp.add(FtpEvent('authenticated', peer: '192.168.1.5'));
      ftp.add(FtpEvent('clientDisconnected', peer: '192.168.1.5'));
      await Future<void>.delayed(Duration.zero);
      expect(state.ftpAuthenticated, isTrue);
      state.dispose();
      await Future<void>.delayed(Duration.zero);
      await ftp.close();
      await platform.source.close();
    },
  );

  test(
    'cancelling during hotspot creation releases the late reservation',
    () async {
      final platform = MemorySonyPlatform()
        ..hotspot = Completer<Map<String, dynamic>>();
      final state = SonyConnection(
        platform: platform,
        controller: PairedCamera(platform),
        automaticHotspot: true,
        startReceiver: () async =>
            const SonyReceiverInfo('192.168.1.2', 2121, 'dapple', 'password'),
      )..slot = 1;
      final configuring = state.configure();
      await Future<void>.delayed(Duration.zero);
      await state.disconnect();
      platform.hotspot!.complete({
        'ssid': 'ap',
        'password': 'password',
        'ip': '192.168.1.2',
      });
      await configuring;
      expect(platform.releases, 1);
      expect(state.hotspotOwned, isFalse);
      expect(state.configured, isFalse);
      state.dispose();
      await Future<void>.delayed(Duration.zero);
      await platform.source.close();
    },
  );

  test('unchanged repeat connection reuses config and explicit update can rewrite it', () async {
    final platform = MemorySonyPlatform(),
        camera = PairedCamera(MemorySonyPlatform());
    final state =
        SonyConnection(
            platform: platform,
            controller: camera,
            automaticHotspot: false,
            startReceiver: () async => const SonyReceiverInfo(
              '192.168.1.2',
              2121,
              'dapple',
              'password',
            ),
          )
          ..slot = 1
          ..ssid = 'saved-ap'
          ..password = 'saved-password';
    await state.configure();
    await state.configure();
    expect(camera.apWrites, 1);
    expect(camera.ftpWrites, 1);
    await state.configure(force: true);
    expect(camera.apWrites, 2);
    expect(camera.ftpWrites, 2);
    state.dispose();
    await Future<void>.delayed(Duration.zero);
    await platform.source.close();
  });
}
