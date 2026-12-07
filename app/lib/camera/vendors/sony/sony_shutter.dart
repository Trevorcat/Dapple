import 'dart:async';

import '../../core/camera_link.dart' show ShotOutcome;
import 'ptp/sony_control.dart';

/// Waits used by the shutter; tests shorten them.
class ShutterTimings {
  const ShutterTimings({
    this.s2Hold = const Duration(milliseconds: 120),
    this.focusWait = const Duration(milliseconds: 900),
    this.focusPoll = const Duration(milliseconds: 40),
  });

  /// S2 stays down this long (the camera needs a real press).
  final Duration s2Hold;

  /// How long a quick tap waits for the focus lock before it shoots anyway.
  final Duration focusWait;
  final Duration focusPoll;
}

/// The shutter button as the camera's own: touch down = S1 (half press, AF);
/// lift on the button = S2 down, hold, S2 up, then S1 up; lift anywhere else =
/// S1 up with no shot. Commands go through [send] strictly in this order.
class ShutterSequence {
  ShutterSequence({
    required this.send,
    required this.rejected,
    required this.focusLocked,
    this.timings = const ShutterTimings(),
  });

  final Future<bool> Function(SonyControlCommand command) send;

  /// True when the last [send] failed because the camera refused it.
  final bool Function() rejected;
  final bool Function() focusLocked;
  final ShutterTimings timings;

  Future<bool> halfPress() => send(SonyControlCommand.pressS1());

  /// Lift on the button. [waitForFocus] is false in manual focus.
  Future<ShotOutcome> shoot({bool waitForFocus = true}) async {
    if (waitForFocus && !focusLocked()) {
      final end = DateTime.now().add(timings.focusWait);
      while (!focusLocked() && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(timings.focusPoll);
      }
    }
    final down = await send(SonyControlCommand.pressS2());
    final refused = !down && rejected();
    await Future<void>.delayed(timings.s2Hold);
    // The release is cleanup: always sent, even after a failed press.
    final up = await send(SonyControlCommand.releaseS2());
    await send(SonyControlCommand.releaseS1());
    if (down && up) return ShotOutcome.fired;
    return refused ? ShotOutcome.refused : ShotOutcome.unknown;
  }

  /// Lift away from the button: back to idle without a shot.
  Future<void> cancel() async {
    await send(SonyControlCommand.releaseS1());
  }
}
