import 'dart:typed_data';

import 'package:dapple/camera/viewfinder/camera_settings.dart';
import 'package:dapple/camera/viewfinder/viewfinder_state.dart';
import 'package:dapple/camera/sony/ptp/sony_frame_metadata.dart';
import 'package:dapple/camera/sony/ptp/sony_liveview.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/sony_dataset.dart';
import 'support/viewfinder_fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Rig rig;
  late List<int> png;
  setUp(() async {
    rig = Rig();
    png = await testPicture(60, 40);
  });
  tearDown(() => rig.controller.dispose());

  SonyLiveViewFrame frame({List<SonyAfFrame> af = const []}) =>
      SonyLiveViewFrame(jpeg: Uint8List.fromList(png), metadata: metadataWith(af));

  Future<void> streaming() async {
    await rig.controller.start();
    expect(rig.controller.value.phase, ViewfinderPhase.waitingForFrame);
    rig.view.source.add(frame());
    await rig.until(() => rig.controller.value.phase == ViewfinderPhase.streaming);
  }

  test('connects, waits for a frame, then streams with the camera settings', () async {
    final phases = <ViewfinderPhase>[];
    rig.controller.addListener(() => phases.add(rig.controller.value.phase));
    await streaming();
    expect(phases.first, ViewfinderPhase.connecting);
    expect(phases, contains(ViewfinderPhase.waitingForFrame));
    final s = rig.controller.value;
    expect(s.frameSize, const Size(60, 40));
    expect(s.settings.byId(SettingId.shutter)!.value, '1/250');
    expect(s.message, isNull);
  });

  test('AF frames are mapped to the image and carry the lock state', () async {
    await rig.controller.start();
    rig.view.source.add(frame(af: [afFrameAt(320, 240, status: 2, w: 64, h: 48)]));
    await rig.until(() => rig.controller.value.live);
    final f = rig.controller.value.focusFrames.single;
    expect(f.locked, isTrue);
    expect(f.rect.center.dx, closeTo(0.5, 1e-9));
    expect(f.rect.center.dy, closeTo(0.5, 1e-9));
    expect(f.rect.width, closeTo(0.1, 1e-9));
    expect(rig.controller.value.hasFocusLock, isTrue);
  });

  test('a failed network shows one plain line and keeps nothing running', () async {
    rig.networkError = StateError('hotspot');
    await rig.controller.start();
    final s = rig.controller.value;
    expect(s.phase, ViewfinderPhase.failed);
    expect(s.message, isNotEmpty);
    expect(s.message, isNot(contains('PTP')));
    expect(rig.views, isEmpty);
  });

  test('setting a value writes it and shows the value the camera confirms', () async {
    await streaming();
    // The camera refuses to change ISO: the dataset it reports stays at 400.
    await rig.controller.setSetting(SettingId.iso, 800);
    await rig.until(() => rig.view.log.contains('refresh'));
    final w = rig.view.writes.single;
    expect([w.code, w.type, w.data], [53790, 6, [0x20, 0x03, 0, 0]]);
    await rig.until(() => rig.controller.value.settingsPending.isEmpty);
    expect(rig.controller.value.settings.byId(SettingId.iso)!.value, '400');
    // A value outside the camera's list is never sent.
    await rig.controller.setSetting(SettingId.iso, 12345);
    expect(rig.view.writes.length, 1);
  });

  test('a refused write says so and leaves the session', () async {
    await streaming();
    rig.view.writeError = const SonyControlRejected();
    await rig.controller.setSetting(SettingId.iso, 200);
    await rig.until(() => rig.controller.value.message != null);
    expect(rig.controller.value.phase, ViewfinderPhase.streaming);
  });

  test('shutter: touch down is S1, lift on the button is S2 down/up then S1 up', () async {
    await streaming();
    rig.controller.shutterDown();
    expect(rig.controller.value.halfPressed, isTrue);
    rig.controller.shutterUp();
    await rig.until(() => !rig.controller.value.shooting && rig.controller.value.shots == 1);
    expect(
      rig.view.log.where((l) => l.startsWith('control')).toList(),
      ['control 53953 2', 'control 53954 2', 'control 53954 1', 'control 53953 1'],
    );
    expect(rig.controller.value.halfPressed, isFalse);
  });

  test('shutter: dragging off the button and lifting releases S1 only', () async {
    await streaming();
    rig.controller.shutterDown();
    rig.controller.shutterCancel();
    await rig.until(() => rig.view.log.length >= 2);
    expect(rig.view.log, ['control 53953 2', 'control 53953 1']);
    expect(rig.controller.value.shots, 0);
    // A lift with nothing held does nothing.
    rig.controller.shutterUp();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(rig.view.log.length, 2);
  });

  test('shutter waits for the focus lock before S2', () async {
    await streaming();
    rig.controller.shutterDown();
    rig.controller.shutterUp();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(rig.view.log, ['control 53953 2']);
    rig.view.source.add(frame(af: [afFrameAt(320, 240, status: 2)]));
    await rig.until(() => rig.controller.value.shots == 1);
    expect(rig.view.log[1], 'control 53954 2');
  });

  test('a refused shutter tells the user and does not count a shot', () async {
    await streaming();
    rig.view.controlFails = true;
    rig.controller.shutterDown();
    await rig.until(() => rig.controller.value.message != null);
    expect(rig.controller.value.halfPressed, isFalse);
    expect(rig.controller.value.shots, 0);
  });

  test('touch focus sends the mapped point; tap again moves it; cancel clears it', () async {
    await streaming();
    await rig.controller.touchFocus(const Offset(0.5, 0.5));
    expect(rig.controller.value.touchPoint, const Offset(0.5, 0.5));
    // x = 0.5 * 639 -> 320, y = 0.5 * 479 -> 240; payload packs (x << 16) | y.
    expect(rig.view.commands.last.code, 53988);
    expect(rig.view.commands.last.data, [240, 0, 64, 1]);
    await rig.controller.touchFocus(const Offset(0, 1));
    expect(rig.view.commands.last.data, [0xdf, 0x01, 0, 0]);
    await rig.controller.cancelTouch();
    expect(rig.controller.value.touchPoint, isNull);
    expect(rig.view.commands.last.code, 53989);
  });

  test('movie mode: record toggles with down+up, no half press', () async {
    await rig.controller.start();
    rig.view.table = cameraProperties(mode: 31);
    await rig.controller.stop();
    // Restart so the settings load from the movie table.
    rig = Rig();
    rig.first.table = cameraProperties(mode: 31);
    await rig.controller.start();
    rig.view.source.add(frame());
    await rig.until(() => rig.controller.value.live);
    rig.controller.shutterDown();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(rig.view.commands, isEmpty);
    await rig.controller.toggleRecord();
    expect(rig.view.commands.map((c) => [c.code, c.data.first]), [
      [53960, 2],
      [53960, 1],
    ]);
  });

  test('a dropped stream reconnects, keeps the last frame, then streams again', () async {
    await streaming();
    final firstFrame = rig.controller.value.frame;
    rig.view.source.addError(StateError('dropped'));
    await rig.until(() => rig.controller.value.phase == ViewfinderPhase.reconnecting);
    expect(rig.controller.value.frame, isNotNull);
    expect(rig.controller.value.reconnectAttempt, 1);
    await rig.until(() => rig.views.length == 2 && rig.views[1].starts == 1);
    rig.views[1].source.add(frame());
    await rig.until(() => rig.controller.value.phase == ViewfinderPhase.streaming);
    expect(rig.controller.value.reconnectAttempt, 0);
    expect(identical(rig.controller.value.frame, firstFrame), isFalse);
    expect(rig.networkCloses, 1);
  });

  test('reconnecting is bounded: after the last retry the viewfinder fails', () async {
    await streaming();
    rig.view.source.addError(StateError('dropped'));
    for (var i = 1; i <= 2; i++) {
      await rig.until(() => rig.views.length == i + 1 && rig.views.last.starts == 1);
      rig.views.last.source.addError(StateError('dropped again'));
    }
    await rig.until(() => rig.controller.value.phase == ViewfinderPhase.failed);
    expect(rig.views.length, 3);
    expect(rig.controller.value.frame, isNull);
  });

  test('losing the network before any frame fails at once', () async {
    await rig.controller.start();
    rig.lost.add(null);
    await rig.until(() => rig.controller.value.phase == ViewfinderPhase.failed);
    expect(rig.views.length, 1);
  });

  test('stopping releases a held half press and the network', () async {
    await streaming();
    rig.controller.shutterDown();
    await rig.until(() => rig.view.log.isNotEmpty);
    await rig.controller.stop();
    expect(rig.view.log.last, 'control 53953 1');
    expect(rig.view.disposed, 1);
    expect(rig.networkCloses, 1);
    expect(rig.controller.value.phase, ViewfinderPhase.idle);
  });
}
