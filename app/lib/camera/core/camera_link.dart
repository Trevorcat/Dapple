import 'dart:typed_data';
import 'dart:ui';

import 'camera_settings.dart';

/// One autofocus frame, normalised to the image (0..1, top-left origin).
class FocusFrame {
  const FocusFrame(this.rect, {required this.locked});
  final Rect rect;

  /// The camera reports this frame in focus (drawn green).
  final bool locked;
}

/// One live-view picture (encoded) with the AF frames that arrived with it.
class LiveFrame {
  const LiveFrame(this.jpeg, [this.focus = const []]);
  final Uint8List jpeg;
  final List<FocusFrame> focus;
}

enum ShotOutcome { fired, refused, unknown }

/// The camera refused to change a setting; the session stays usable.
class SettingRefused implements Exception {
  const SettingRefused();
  @override
  String toString() => 'SettingRefused';
}

/// A connected camera, as the viewfinder uses it. Commands are called one at
/// a time (the viewfinder queues them); a dropped link surfaces as an error on
/// [frames].
abstract class CameraLink {
  /// The live picture. An error here means the link dropped.
  Stream<LiveFrame> get frames;

  /// Opens the live view; [settings] is valid once this returns.
  Future<void> open();
  CameraSettings get settings;

  /// Reads every setting from the camera again (its confirmed values).
  Future<CameraSettings> refreshSettings();

  /// Throws [SettingRefused] when the camera declines.
  Future<void> setSetting(SettingKey key, int raw);

  /// Touch down on the shutter: half press (autofocus). False = no response.
  Future<bool> halfPress();

  /// Finger up: shoot ([fire]) or release without a shot.
  Future<ShotOutcome> release({required bool fire, bool waitForFocus = true});

  /// [point] is normalised to the live image.
  Future<bool> touchFocus(Offset point);
  Future<void> cancelTouch();
  Future<bool> toggleRecord();
  Future<void> close();
}
