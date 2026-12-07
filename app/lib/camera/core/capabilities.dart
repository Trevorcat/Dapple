import 'camera_settings.dart';


/// How the camera and the phone can share a network.
enum WifiMode {
  /// The camera joins a hotspot the phone makes (or any shared Wi-Fi).
  cameraJoinsPhone,

  /// The phone joins the camera's own access point.
  phoneJoinsCamera,
}

/// What a camera can do; the UI shows controls from this, never from a brand.
class CameraCapabilities {
  const CameraCapabilities({
    this.settable = const {},
    this.readable = const {},
    this.halfPress = false,
    this.touchFocus = false,
    this.movie = false,
    this.liveView = false,
    this.autoTransfer = false,
    this.wifiModes = const {},
  });

  /// Settings the app may write / may at least display.
  final Set<SettingKey> settable, readable;

  /// A shutter with a half-press stage (autofocus on touch down).
  final bool halfPress;
  final bool touchFocus, movie, liveView;

  /// The camera pushes new shots to the phone (FTP).
  final bool autoTransfer;
  final Set<WifiMode> wifiModes;
}
