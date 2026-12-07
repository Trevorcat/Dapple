import 'dart:ui';

import 'camera_settings.dart';

enum ViewfinderPhase {
  idle,
  connecting,
  waitingForFrame,
  streaming,

  /// A dropped stream is being re-established; the last frame stays.
  reconnecting,
  failed,
}

/// One autofocus frame, normalised to the image (0..1, top-left origin).
class FocusFrame {
  const FocusFrame(this.rect, {required this.locked});
  final Rect rect;

  /// The camera reports this frame in focus (drawn green).
  final bool locked;
}

/// What the viewfinder shows right now. Immutable; replaced on every change.
class ViewfinderState {
  const ViewfinderState({
    this.phase = ViewfinderPhase.idle,
    this.frame,
    this.frameSize = Size.zero,
    this.focusFrames = const [],
    this.settings = CameraSettings.empty,
    this.message,
    this.halfPressed = false,
    this.shooting = false,
    this.touchPoint,
    this.recordElapsed,
    this.reconnectAttempt = 0,
    this.shots = 0,
    this.settingsPending = const {},
  });

  final ViewfinderPhase phase;

  /// The latest decoded live image (owned by the controller; do not dispose).
  final Image? frame;
  final Size frameSize;

  /// AF frames of the same frame as [frame].
  final List<FocusFrame> focusFrames;
  final CameraSettings settings;

  /// One plain line for a failure or a refused command; null when fine.
  final String? message;

  /// S1 is held (shutter button touched, camera focusing).
  final bool halfPressed;

  /// A shot (S2 sequence) is in flight.
  final bool shooting;

  /// The touch-focus point the user set, normalised to the image.
  final Offset? touchPoint;

  /// Elapsed time of a running movie recording.
  final Duration? recordElapsed;
  final int reconnectAttempt;

  /// Number of shots taken in this session (the screen watches it to expect
  /// the photo to arrive).
  final int shots;

  /// Settings with a write in flight: id -> the value asked for.
  final Map<SettingId, int> settingsPending;

  bool get live => frame != null;
  bool get hasFocusLock => focusFrames.any((f) => f.locked);

  ViewfinderState copyWith({
    ViewfinderPhase? phase,
    Image? frame,
    bool clearFrame = false,
    Size? frameSize,
    List<FocusFrame>? focusFrames,
    CameraSettings? settings,
    String? message,
    bool clearMessage = false,
    bool? halfPressed,
    bool? shooting,
    Offset? touchPoint,
    bool clearTouch = false,
    Duration? recordElapsed,
    bool clearRecord = false,
    int? reconnectAttempt,
    int? shots,
    Map<SettingId, int>? settingsPending,
  }) => ViewfinderState(
    phase: phase ?? this.phase,
    frame: clearFrame ? null : frame ?? this.frame,
    frameSize: frameSize ?? this.frameSize,
    focusFrames: focusFrames ?? this.focusFrames,
    settings: settings ?? this.settings,
    message: clearMessage ? null : message ?? this.message,
    halfPressed: halfPressed ?? this.halfPressed,
    shooting: shooting ?? this.shooting,
    touchPoint: clearTouch ? null : touchPoint ?? this.touchPoint,
    recordElapsed: clearRecord ? null : recordElapsed ?? this.recordElapsed,
    reconnectAttempt: reconnectAttempt ?? this.reconnectAttempt,
    shots: shots ?? this.shots,
    settingsPending: settingsPending ?? this.settingsPending,
  );
}
