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
    this.vendorSettings = const [],
  });

  /// Settings the app may write / may at least display.
  final Set<SettingKey> settable, readable;

  /// A shutter with a half-press stage (autofocus on touch down).
  final bool halfPress;
  final bool touchFocus, movie, liveView;

  /// The camera pushes new shots to the phone (FTP).
  final bool autoTransfer;
  final Set<WifiMode> wifiModes;

  /// The brand's own settings (beyond the common eight): what to call them and
  /// which values they take. Screens render them like any other setting; no
  /// widget knows the brand.
  final List<VendorSetting> vendorSettings;

  /// The setting may be shown: listed as readable, or declared a vendor setting.
  bool reads(SettingKey key) => readable.contains(key) || vendorSettings.any((v) => v.key == key);

  /// The setting may be written (and the camera allows it right now is separate).
  bool writes(SettingKey key) =>
      settable.contains(key) || vendorSettings.any((v) => v.key == key && v.writable);

  /// What to call [key] when the camera has not reported it yet.
  String labelOf(SettingKey key) {
    for (final v in vendorSettings) {
      if (v.key == key) return v.label;
    }
    return SettingLabels.titles[key] ?? key.id;
  }
}

/// One brand-specific setting a driver declares.
class VendorSetting {
  const VendorSetting(this.key, this.label, {this.options = const [], this.writable = true});

  /// A `SettingKey.vendor(...)` key.
  final SettingKey key;

  /// The word under the value in the dock.
  final String label;

  /// Values to offer when the camera does not list them itself (normally empty:
  /// the camera's own list wins).
  final List<SettingOption> options;
  final bool writable;
}
