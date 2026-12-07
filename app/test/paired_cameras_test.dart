import 'dart:convert';

import 'package:dapple/camera/core/camera_driver.dart';
import 'package:dapple/camera/session/paired_cameras.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/camera_fakes.dart';

void main() {
  const legacyKey = 'sony.alpha7rv.profile.v1';
  final legacy = jsonEncode({
    'deviceId': 'AA:BB',
    'deviceName': 'ILCE-7RM5',
    'slot': 2,
    'ssid': 'home',
    'password': 'pw',
    'cameraHost': '192.168.1.3',
    'paired': true,
    'configured': true,
  });

  test('nothing stored: no camera', () async {
    final store = PairedCameraStore(KeyedSecrets(), legacy: const {legacyKey: "sony"});
    expect(await store.load(), isNull);
    expect(await store.all(), isEmpty);
  });

  test('the single-camera profile of earlier builds migrates into the list once', () async {
    final secrets = KeyedSecrets()..values[legacyKey] = legacy;
    final store = PairedCameraStore(secrets, legacy: const {legacyKey: "sony"});
    final p = (await store.load())!;
    expect(p.device!.id, 'AA:BB');
    expect(p.device!.name, 'ILCE-7RM5');
    expect(p.device!.driverId, 'sony');
    expect(p.slot, 2);
    expect(p.ssid, 'home');
    expect(p.configured, isTrue);
    // The new key exists afterwards, and the list has exactly that camera.
    expect(secrets.values.containsKey(PairedCameraStore.key), isTrue);
    expect((await store.all()).length, 1);
    // A second read does not migrate again (the old value may be gone).
    secrets.values.remove(legacyKey);
    expect((await store.load())!.device!.id, 'AA:BB');
  });

  test('cameras are stored per driver and camera id; save makes it current', () async {
    final store = PairedCameraStore(KeyedSecrets(), legacy: const {legacyKey: "sony"});
    await store.save(const CameraProfile(device: CameraDevice('1', 'A', driverId: 'sony'), paired: true));
    await store.save(const CameraProfile(device: CameraDevice('1', 'B', driverId: 'fuji'), paired: true));
    expect((await store.all()).length, 2, reason: 'same id, different driver');
    expect((await store.load())!.device!.driverId, 'fuji');
    await store.save(const CameraProfile(device: CameraDevice('1', 'A2', driverId: 'sony'), paired: true, slot: 3));
    final all = await store.all();
    expect(all.length, 2);
    expect(all.firstWhere((p) => p.device!.driverId == 'sony').device!.name, 'A2');
    expect((await store.load())!.slot, 3);
  });

  test('saved camera host only when it is a usable address', () async {
    final store = PairedCameraStore(KeyedSecrets(), legacy: const {legacyKey: "sony"});
    await store.save(const CameraProfile(device: CameraDevice('1', 'A', driverId: 'sony'), cameraHost: '192.168.1.3'));
    expect(await store.savedCameraHost(), '192.168.1.3');
    await store.save(const CameraProfile(device: CameraDevice('1', 'A', driverId: 'sony'), cameraHost: 'not-an-ip'));
    expect(await store.savedCameraHost(), isNull);
  });
}
