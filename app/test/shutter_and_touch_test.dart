import 'dart:ui';

import 'package:dapple/camera/vendors/sony/ptp/sony_control.dart';
import 'package:dapple/camera/core/camera_link.dart';
import 'package:dapple/camera/vendors/sony/sony_link.dart';
import 'package:dapple/camera/vendors/sony/sony_shutter.dart';
import 'package:dapple/camera/viewfinder/touch_map.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ShutterSequence with a fake transport', () {
    late List<String> sent;
    late List<Duration> at;
    late Stopwatch clock;
    ShutterSequence make({bool locked = true, Set<int> fail = const {}, bool refuse = false}) {
      sent = [];
      at = [];
      clock = Stopwatch()..start();
      var i = 0;
      return ShutterSequence(
        send: (c) async {
          sent.add('${c.code}:${c.data.first}');
          at.add(clock.elapsed);
          return !fail.contains(i++);
        },
        rejected: () => refuse,
        focusLocked: () => locked,
        timings: const ShutterTimings(
          s2Hold: Duration(milliseconds: 30),
          focusWait: Duration(milliseconds: 20),
          focusPoll: Duration(milliseconds: 5),
        ),
      );
    }

    test('half press is S1 down', () async {
      final s = make();
      expect(await s.halfPress(), isTrue);
      expect(sent, ['53953:2']);
    });

    test('shot: S2 down, hold, S2 up, S1 up', () async {
      final s = make();
      expect(await s.shoot(), ShotOutcome.fired);
      expect(sent, ['53954:2', '53954:1', '53953:1']);
      // S2 is held for the configured time before it is released.
      expect(at[1] - at[0], greaterThanOrEqualTo(const Duration(milliseconds: 25)));
    });

    test('an unlocked tap waits at most focusWait, then shoots anyway', () async {
      final s = make(locked: false);
      expect(await s.shoot(), ShotOutcome.fired);
      expect(at.first, greaterThanOrEqualTo(const Duration(milliseconds: 15)));
      expect(sent.first, '53954:2');
    });

    test('manual focus does not wait', () async {
      final s = make(locked: false);
      await s.shoot(waitForFocus: false);
      expect(at.first, lessThan(const Duration(milliseconds: 15)));
    });

    test('a failed S2 press still releases S2 and S1, and is not a shot', () async {
      final s = make(fail: {0}, refuse: true);
      expect(await s.shoot(), ShotOutcome.refused);
      expect(sent, ['53954:2', '53954:1', '53953:1']);
      final u = make(fail: {0});
      expect(await u.shoot(), ShotOutcome.unknown);
    });

    test('cancel releases S1 only', () async {
      final s = make();
      await s.cancel();
      expect(sent, ['53953:1']);
    });
  });

  group('touch mapping', () {
    const box = Size(400, 300);
    test('letterbox: a 3:2 picture in a 4:3 box leaves bars at top and bottom', () {
      final r = containRect(box, const Size(1200, 800));
      expect(r.left, 0);
      expect(r.width, closeTo(400, 1e-9));
      expect(r.top, closeTo(16.6667, 1e-3));
      expect(r.height, closeTo(266.6667, 1e-3));
      expect(imagePointOf(const Offset(200, 5), box, const Size(1200, 800)), isNull);
      final p = imagePointOf(const Offset(200, 150), box, const Size(1200, 800))!;
      expect(p.dx, closeTo(0.5, 1e-9));
      expect(p.dy, closeTo(0.5, 1e-9));
      final corner = imagePointOf(const Offset(0, 17), box, const Size(1200, 800))!;
      expect(corner.dx, closeTo(0, 1e-9));
      expect(corner.dy, closeTo(0, 0.01));
    });

    test('pillarbox: a tall picture leaves bars at the sides', () {
      final r = containRect(box, const Size(300, 600));
      expect(r.width, closeTo(150, 1e-9));
      expect(r.left, closeTo(125, 1e-9));
      expect(imagePointOf(const Offset(100, 150), box, const Size(300, 600)), isNull);
    });

    test('rotation: the point lands on the same pixel of the unturned image', () {
      const image = Size(300, 200);
      // Turned a quarter clockwise the picture is 200 x 300 in a 200 x 300 box.
      const rotBox = Size(200, 300);
      // The image's top-left pixel (0,0) is drawn at the turned picture's top-right.
      final p = imagePointOf(const Offset(199, 1), rotBox, image, quarterTurns: 1)!;
      expect(p.dx, closeTo(0, 0.01));
      expect(p.dy, closeTo(0, 0.01));
      // And back again.
      for (final q in [0, 1, 2, 3]) {
        final shown = q.isOdd ? const Size(200, 300) : const Size(300, 200);
        final at = boxPointOf(const Offset(0.25, 0.75), shown, image, quarterTurns: q);
        final back = imagePointOf(at, shown, image, quarterTurns: q)!;
        expect(back.dx, closeTo(0.25, 1e-9), reason: 'turns $q');
        expect(back.dy, closeTo(0.75, 1e-9), reason: 'turns $q');
      }
    });

    test('camera touch space is 640 x 480 and clamped', () {
      expect(sonyTouchOf(const Offset(0, 0)), (0, 0));
      expect(sonyTouchOf(const Offset(1, 1)), (639, 479));
      expect(sonyTouchOf(const Offset(0.5, 0.5)), (320, 240));
      expect(sonyTouchOf(const Offset(-1, 2)), (0, 479));
      // The command accepts exactly that range.
      expect(SonyControlCommand.remoteTouch(639, 479).data.length, 4);
    });
  });

  test('reconnect policy is bounded', () {
    const policy = ReconnectPolicy();
    expect(policy.delayFor(0), const Duration(seconds: 1));
    expect(policy.delayFor(2), const Duration(seconds: 4));
    expect(policy.delayFor(3), isNull);
    expect(policy.delayFor(-1), isNull);
  });
}
