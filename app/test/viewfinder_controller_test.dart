import 'dart:async';
import 'dart:typed_data';

import 'package:dapple/camera/core/camera_link.dart';
import 'package:dapple/camera/core/camera_settings.dart';
import 'package:dapple/camera/viewfinder/viewfinder_state.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_camera.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Rig rig;
  setUp(() => rig = Rig());
  tearDown(() => rig.controller.dispose());

  Future<void> streaming() async {
    await rig.controller.start();
    expect(rig.controller.value.phase, ViewfinderPhase.waitingForFrame);
    rig.link.source.add(await fakeFrame());
    await rig.until(() => rig.controller.value.phase == ViewfinderPhase.streaming);
  }

  test('connects, waits for a frame, then streams with the camera settings', () async {
    final phases = <ViewfinderPhase>[];
    rig.controller.addListener(() => phases.add(rig.controller.value.phase));
    await streaming();
    expect(phases.first, ViewfinderPhase.connecting);
    expect(phases, contains(ViewfinderPhase.waitingForFrame));
    final s = rig.controller.value;
    expect(s.frameSize, const Size(600, 400));
    expect(s.settings.byKey(SettingKey.shutter)!.value, '1/250');
    expect(s.message, isNull);
  });

  test('AF frames travel with their picture and carry the lock state', () async {
    await rig.controller.start();
    rig.link.source.add(await fakeFrame(
      focus: [const FocusFrame(Rect.fromLTWH(0.45, 0.45, 0.1, 0.1), locked: true)],
    ));
    await rig.until(() => rig.controller.value.live);
    expect(rig.controller.value.focusFrames.single.locked, isTrue);
    expect(rig.controller.value.hasFocusLock, isTrue);
  });

  test('a failed network shows one plain line and keeps nothing running', () async {
    rig.networkError = StateError('hotspot');
    await rig.controller.start();
    final s = rig.controller.value;
    expect(s.phase, ViewfinderPhase.failed);
    expect(s.message, isNotEmpty);
    expect(s.message, isNot(contains('PTP')));
    expect(rig.links, isEmpty);
  });

  test('setting a value writes it and shows the value the camera confirms', () async {
    await streaming();
    // The camera keeps ISO 400 whatever is asked: the value shown is its own.
    await rig.controller.setSetting(SettingKey.iso, 4);
    await rig.until(() => rig.link.log.contains('refresh'));
    expect(rig.link.log.first, 'set iso 4');
    await rig.until(() => rig.controller.value.settingsPending.isEmpty);
    expect(rig.controller.value.settings.byKey(SettingKey.iso)!.value, '400');
    // A value outside the camera's list is never sent.
    await rig.controller.setSetting(SettingKey.iso, 99);
    expect(rig.link.log.where((l) => l.startsWith('set')).length, 1);
    // Nor is a setting the camera will not accept.
    await rig.controller.setSetting(SettingKey.exposureComp, 0);
    expect(rig.link.log.where((l) => l.startsWith('set')).length, 1);
  });

  test('a refused write says so and leaves the session', () async {
    await streaming();
    rig.link.writeError = const SettingRefused();
    await rig.controller.setSetting(SettingKey.iso, 2);
    await rig.until(() => rig.controller.value.message != null);
    expect(rig.controller.value.phase, ViewfinderPhase.streaming);
  });

  test('shutter: touch down is a half press, lift on the button shoots', () async {
    await streaming();
    rig.controller.shutterDown();
    expect(rig.controller.value.halfPressed, isTrue);
    rig.controller.shutterUp();
    await rig.until(() => rig.controller.value.shots == 1);
    expect(rig.link.log, ['half', 'shoot']);
    expect(rig.controller.value.halfPressed, isFalse);
    expect(rig.controller.value.shooting, isFalse);
  });

  test('shutter: dragging off the button and lifting cancels without a shot', () async {
    await streaming();
    rig.controller.shutterDown();
    rig.controller.shutterCancel();
    await rig.until(() => rig.link.log.length >= 2);
    expect(rig.link.log, ['half', 'cancel']);
    expect(rig.controller.value.shots, 0);
    rig.controller.shutterUp();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(rig.link.log.length, 2);
  });

  test('manual focus does not wait for a lock', () async {
    rig = Rig(settings: fakeSettings(focus: 'MF'));
    await streaming();
    rig.controller.shutterDown();
    rig.controller.shutterUp();
    await rig.until(() => rig.controller.value.shots == 1);
    expect(rig.link.log, ['half', 'shoot mf']);
  });

  test('a refused shutter tells the user and does not count a shot', () async {
    await streaming();
    rig.link.outcome = ShotOutcome.refused;
    rig.controller.shutterDown();
    rig.controller.shutterUp();
    await rig.until(() => rig.controller.value.message != null);
    expect(rig.controller.value.shots, 0);
    // A half press the camera did not take stays silent and lets go.
    rig.link.commandsFail = true;
    rig.controller.shutterDown();
    await rig.until(() => !rig.controller.value.halfPressed);
    expect(rig.controller.value.message, isNull);
  });

  test('touch focus passes the image point; tap again moves it; cancel clears it', () async {
    await streaming();
    await rig.controller.touchFocus(const Offset(0.5, 0.25));
    expect(rig.controller.value.touchPoint, const Offset(0.5, 0.25));
    await rig.controller.touchFocus(const Offset(0, 1));
    await rig.controller.cancelTouch();
    expect(rig.controller.value.touchPoint, isNull);
    expect(rig.link.log, ['touch 0.50,0.25', 'touch 0.00,1.00', 'untouch']);
  });

  test('movie mode: record toggles, no half press', () async {
    rig = Rig(settings: fakeSettings(movie: true));
    await streaming();
    rig.controller.shutterDown();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(rig.link.log, isEmpty);
    await rig.controller.toggleRecord();
    expect(rig.link.log.first, 'record');
  });

  test('a dropped stream reconnects, keeps the last frame, then streams again', () async {
    await streaming();
    final firstFrame = rig.controller.value.frame;
    rig.link.source.addError(StateError('dropped'));
    await rig.until(() => rig.controller.value.phase == ViewfinderPhase.reconnecting);
    expect(rig.controller.value.frame, isNotNull);
    expect(rig.controller.value.reconnectAttempt, 1);
    await rig.until(() => rig.links.length == 2 && rig.links[1].opened);
    rig.links[1].source.add(await fakeFrame());
    await rig.until(() => rig.controller.value.phase == ViewfinderPhase.streaming);
    expect(rig.controller.value.reconnectAttempt, 0);
    expect(identical(rig.controller.value.frame, firstFrame), isFalse);
    expect(rig.networkCloses, 1);
  });

  test('reconnecting is bounded: after the last retry the viewfinder fails', () async {
    await streaming();
    rig.link.source.addError(StateError('dropped'));
    for (var i = 1; i <= 2; i++) {
      await rig.until(() => rig.links.length == i + 1 && rig.links.last.opened);
      rig.links.last.source.addError(StateError('dropped again'));
    }
    await rig.until(() => rig.controller.value.phase == ViewfinderPhase.failed);
    expect(rig.links.length, 3);
    expect(rig.controller.value.frame, isNull);
  });

  test('losing the network before any frame fails at once', () async {
    await rig.controller.start();
    rig.lost.add(null);
    await rig.until(() => rig.controller.value.phase == ViewfinderPhase.failed);
    expect(rig.links.length, 1);
  });

  test('stopping releases a held half press, the link and the network', () async {
    await streaming();
    rig.controller.shutterDown();
    await rig.until(() => rig.link.log.isNotEmpty);
    await rig.controller.stop();
    expect(rig.link.log.last, 'cancel');
    expect(rig.link.closed, isTrue);
    expect(rig.networkCloses, 1);
    expect(rig.controller.value.phase, ViewfinderPhase.idle);
  });

  group('robustness', () {
    test('a press while the camera is busy is queued: the release goes out after the pending press', () async {
      await streaming();
      rig.link.halfGate = Completer<void>();
      rig.controller.shutterDown();
      await rig.until(() => rig.link.log.contains('half'));
      rig.controller.shutterCancel();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(rig.link.log, ['half'], reason: 'the release waits for the pending press');
      rig.link.halfGate!.complete();
      await rig.until(() => rig.link.log.contains('cancel'));
      expect(rig.link.log, ['half', 'cancel']);
    });

    test('pointer cancellation releases focus exactly once', () async {
      await streaming();
      rig.controller.shutterDown();
      rig.controller.shutterCancel();
      rig.controller.shutterCancel();
      rig.controller.shutterUp();
      await rig.until(() => rig.link.log.contains('cancel'));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(rig.link.log, ['half', 'cancel']);
    });

    test('stopping during a shot waits for the S2 release before the link closes', () async {
      await streaming();
      rig.link.shootGate = Completer<void>();
      rig.controller.shutterDown();
      rig.controller.shutterUp();
      await rig.until(() => rig.link.log.contains('shoot'));
      final stopped = rig.controller.stop();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(rig.link.closed, isFalse);
      rig.link.shootGate!.complete();
      await stopped;
      expect(rig.link.closed, isTrue);
      expect(rig.link.log.first, 'half');
    });

    test('an explicit rejection and a timeout are reported differently', () async {
      await streaming();
      rig.link.outcome = ShotOutcome.refused;
      rig.controller.shutterDown();
      rig.controller.shutterUp();
      await rig.until(() => rig.controller.value.message != null);
      final refused = rig.controller.value.message;
      rig.link.outcome = ShotOutcome.unknown;
      rig.controller.shutterDown();
      rig.controller.shutterUp();
      await rig.until(() => rig.controller.value.message?.contains('不要直接重拍') == true);
      expect(rig.controller.value.message, contains('不要直接重拍'));
      expect(refused, isNot(contains('不要直接重拍')));
    });

    test('focus failures stay silent; a shutter failure reports once and does not retry', () async {
      await streaming();
      rig.link.commandsFail = true;
      rig.controller.shutterDown();
      await rig.until(() => !rig.controller.value.halfPressed);
      await rig.controller.touchFocus(const Offset(.5, .5));
      expect(rig.controller.value.message, isNull);
      expect(rig.controller.value.touchPoint, isNull);
      rig.link.commandsFail = false;
      rig.link.outcome = ShotOutcome.refused;
      rig.controller.shutterDown();
      rig.controller.shutterUp();
      await rig.until(() => rig.controller.value.message != null);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(rig.link.log.where((l) => l == 'shoot').length, 1);
    });

    test('bytes that are not a picture never count as a decoded frame', () async {
      await rig.controller.start();
      for (var i = 0; i < 3; i++) {
        rig.link.source.add(LiveFrame(Uint8List.fromList([1, 2, 3, i]), const []));
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      expect(rig.controller.value.phase, ViewfinderPhase.waitingForFrame);
      expect(rig.controller.value.frame, isNull);
      // A real picture afterwards still works.
      rig.link.source.add(await fakeFrame());
      await rig.until(() => rig.controller.value.phase == ViewfinderPhase.streaming);
      // A stream of garbage eventually fails instead of waiting forever.
      final r2 = Rig();
      await r2.controller.start();
      for (var i = 0; i < 5; i++) {
        r2.link.source.add(LiveFrame(Uint8List.fromList([9, i]), const []));
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      expect(r2.controller.value.phase, ViewfinderPhase.failed);
      r2.controller.dispose();
    });

    test('a slow connection that finishes after stop and a new start cannot touch the newer attempt', () async {
      final gate = Completer<void>();
      rig.networkGate = gate;
      final first = rig.controller.start();
      await rig.until(() => rig.networkOpens == 1);
      await rig.controller.stop();
      await rig.controller.start();
      await rig.until(() => rig.links.length == 1 && rig.links.first.opened);
      gate.complete();
      await first;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(rig.links.length, 1, reason: 'the stale attempt opened no link');
      expect(rig.links.first.closed, isFalse);
      expect(rig.controller.value.phase, ViewfinderPhase.waitingForFrame);
      expect(rig.networkCloses, 1, reason: 'the stale attempt released its own network');
    });
  });
}
