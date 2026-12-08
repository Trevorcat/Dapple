// The real Sony driver and live view against the simulated body (tool/camera_sim).
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dapple/camera/core/camera_driver.dart';
import 'package:dapple/camera/core/camera_link.dart';
import 'package:dapple/camera/core/camera_settings.dart';
import 'package:dapple/camera/net/cancellation.dart';
import 'package:dapple/camera/vendors/sony/ble/sony_gatt.dart';
import 'package:dapple/camera/vendors/sony/sony_driver.dart';
import 'package:flutter_test/flutter_test.dart';

import '../tool/camera_sim/camera_sim.dart';

class _NoGatt implements SonyGatt {
  @override
  Stream<Map<dynamic, dynamic>> get events => const Stream.empty();
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('no Bluetooth in the simulator');
}

/// Each test file owns one loopback address, because PTP/IP is always port 15740.
/// PTP/IP is always port 15740, so every test gets its own loopback address: a retry loop left
/// over from one test can never reach the next test's simulator.
var _next = 0;
String _host = '127.0.3.1';

Future<CameraLink> _open(CameraSim sim, SonyDriver driver) async {
  final link = await driver.openLink(LinkEndpoint(
    descriptionUrl: sim.descriptionUrl,
    locate: (h, s, c) async => throw StateError('the description is known'),
    cancelled: Completer<void>().future,
    cancellation: Cancellation(),
  ));
  await link.open();
  return link;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CameraSim sim;
  late SonyDriver driver;
  CameraLink? link;
  // The test binding answers every HTTP request with 400; the simulator needs the real thing.
  setUpAll(() => HttpOverrides.global = null);

  Future<void> boot({SimEnumStyle style = SimEnumStyle.wide, int vendor = 310, String mode = 'A'}) async {
    _host = '127.0.3.${++_next}';
    sim = CameraSim(SimOptions(
      bind: InternetAddress(_host),
      httpPort: 0,
      fps: 30,
      enumStyle: style,
      vendorVersion: vendor,
      exposureMode: mode,
    ));
    await sim.start();
    driver = SonyDriver(_NoGatt());
  }

  tearDown(() async {
    final l = link;
    link = null;
    await (l?.close() ?? Future<void>.value()).timeout(const Duration(seconds: 3), onTimeout: () {});
    await sim.stop().timeout(const Duration(seconds: 3), onTimeout: () {});
  });

  test('connects, reads capabilities and settings from the simulated body', () async {
    await boot();
    link = await _open(sim, driver);
    final s = link!.settings;
    expect(s.byKey(SettingKey.iso)!.value, '400');
    expect(s.byKey(SettingKey.aperture)!.value, 'F5.6');
    expect(s.byKey(SettingKey.shutter)!.value, '1/125');
    expect(s.byKey(SettingKey.iso)!.options.length, 8);
    expect(s.batteryPercent, 87);
    expect(s.shotsRemaining, 1234);
    expect(s.exposureMode, 'A');
    // A: the camera owns the shutter speed, the photographer the aperture.
    expect(s.byKey(SettingKey.shutter)!.writable, isFalse);
    expect(s.byKey(SettingKey.aperture)!.writable, isTrue);
    expect(sim.ptp.opLog, containsAllInOrder([0x1001, 0x9210, 0x9201, 0x9202, 0x9209]));
  });

  test('the legacy 16-bit enumerations read the same', () async {
    await boot(style: SimEnumStyle.narrow, vendor: 300, mode: 'M');
    link = await _open(sim, driver);
    expect(link!.settings.exposureMode, 'M');
    expect(link!.settings.byKey(SettingKey.shutter)!.writable, isTrue);
  });

  test('changing ISO writes the property and the camera confirms it', () async {
    await boot();
    link = await _open(sim, driver);
    await link!.setSetting(SettingKey.iso, 1600);
    final after = await link!.refreshSettings();
    expect(after.byKey(SettingKey.iso)!.value, '1600');
    expect(sim.state.prop(SimCode.iso)!.value, 1600);
  });

  test('live view delivers frames with a focus frame once autofocus locks', () async {
    await boot();
    link = await _open(sim, driver);
    final frames = <LiveFrame>[];
    final sub = link!.frames.listen(frames.add);
    await _until(() => frames.length >= 5);
    expect(frames.first.focus, isEmpty);
    // JPEG signature and a decodable picture.
    expect(frames.first.jpeg.sublist(0, 2), [0xff, 0xd8]);
    final codec = await ui.instantiateImageCodec(frames.first.jpeg);
    final image = (await codec.getNextFrame()).image;
    expect((image.width, image.height), (320, 240));
    expect(await link!.halfPress(), isTrue);
    await _until(() => frames.any((f) => f.focus.any((x) => x.locked)), seconds: 5);
    final locked = frames.lastWhere((f) => f.focus.isNotEmpty);
    expect(locked.focus.single.rect.center.dx, closeTo(0.5, 0.01));
    await link!.release(fire: false);
    await sub.cancel();
  });

  test('touch focus moves the focus frame', () async {
    await boot();
    link = await _open(sim, driver);
    final frames = <LiveFrame>[];
    final sub = link!.frames.listen(frames.add);
    expect(await link!.touchFocus(const ui.Offset(0.25, 0.75)), isTrue);
    await _until(() => frames.any((f) => f.focus.isNotEmpty));
    final c = frames.lastWhere((f) => f.focus.isNotEmpty).focus.single.rect.center;
    expect(c.dx, closeTo(0.25, 0.01));
    expect(c.dy, closeTo(0.75, 0.01));
    await sub.cancel();
  });

  test('the shutter fires the camera and reports it', () async {
    await boot();
    link = await _open(sim, driver);
    await link!.halfPress();
    final outcome = await link!.release(fire: true);
    expect(outcome, ShotOutcome.fired);
    expect(sim.state.shots, 1);
  });

  test('a refused or busy property is an honest SettingRefused and the session survives', () async {
    await boot();
    sim.faults.refuseProps.add(SimCode.iso);
    sim.faults.busyProps.add(SimCode.whiteBalance);
    link = await _open(sim, driver);
    await expectLater(link!.setSetting(SettingKey.iso, 800), throwsA(isA<SettingRefused>()));
    await expectLater(link!.setSetting(SettingKey.whiteBalance, 0x0004), throwsA(isA<SettingRefused>()));
    expect(sim.state.prop(SimCode.iso)!.value, 400);
    // still usable
    await link!.setSetting(SettingKey.aperture, 800);
    expect((await link!.refreshSettings()).byKey(SettingKey.aperture)!.value, 'F8');
  });

  test('a shutter the camera does not confirm is not reported as fired', () async {
    await boot();
    sim.faults.shutterFails = true;
    link = await _open(sim, driver);
    await link!.halfPress();
    final outcome = await link!.release(fire: true);
    expect(outcome, isNot(ShotOutcome.fired));
  });

  test('a dropped connection surfaces as an error on the frame stream', () async {
    await boot();
    link = await _open(sim, driver);
    final errors = <Object>[];
    final sub = link!.frames.listen((_) {}, onError: errors.add);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    sim.dropConnections();
    await _until(() => errors.isNotEmpty, seconds: 5);
    await sub.cancel();
  });
}

Future<void> _until(bool Function() ok, {int seconds = 4}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

