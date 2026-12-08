/// Which setting a value belongs to. The eight common settings below exist on
/// every camera and have a fixed place in the dock; a brand adds its own
/// without touching this file: `SettingKey.vendor('brand.filmSimulation')` (the
/// id is namespaced by the brand). Keys compare by identity: the common ones are
/// constants and `vendor` returns the same object for the same id.
final class SettingKey {
  const SettingKey._(this.id, this.rank);

  static const shutter = SettingKey._('shutter', 0);
  static const aperture = SettingKey._('aperture', 1);
  static const iso = SettingKey._('iso', 2);
  static const exposureComp = SettingKey._('exposureComp', 3);
  static const whiteBalance = SettingKey._('whiteBalance', 4);
  static const focusMode = SettingKey._('focusMode', 5);
  static const driveMode = SettingKey._('driveMode', 6);
  static const fileFormat = SettingKey._('fileFormat', 7);

  /// The common settings, in dock order.
  static const common = [shutter, aperture, iso, exposureComp, whiteBalance, focusMode, driveMode, fileFormat];

  static const _firstVendorRank = 100;
  static final _vendor = <String, SettingKey>{};

  /// A brand's own setting (film simulation, picture profile ...). [id] must be
  /// namespaced (`brand.name`) so two brands never collide.
  factory SettingKey.vendor(String id) {
    if (!id.contains('.') || id.startsWith('.') || id.endsWith('.')) {
      throw ArgumentError.value(id, 'id', 'a vendor setting id is namespaced: brand.name');
    }
    return _vendor.putIfAbsent(id, () => SettingKey._(id, _firstVendorRank + _vendor.length));
  }

  final String id;

  /// Order of appearance: common keys 0-7, vendor keys after them in the order they were first named.
  final int rank;
  bool get isCommon => rank < _firstVendorRank;

  /// Common keys shown on the dock's first layer (shutter ... white balance).
  bool get firstLayer => rank <= whiteBalance.rank;

  String get name => id;
  @override
  String toString() => 'SettingKey($id)';
}

/// One value the camera allows for a setting; [raw] is the camera's own
/// number, opaque to everything but its driver.
class SettingOption {
  const SettingOption(this.raw, this.text);
  final int raw;
  final String text;
}

/// One setting as the camera reports it: current value, the values it allows
/// (taken from the camera, never a fixed list) and whether it can be written
/// right now.
class CameraSetting {
  const CameraSetting({
    required this.key,
    required this.label,
    required this.raw,
    required this.value,
    required this.options,
    required this.writable,
    this.reason,
  });

  final SettingKey key;

  /// The word under the value in the dock.
  final String label;

  /// Current raw value; null when the camera does not report it.
  final int? raw;

  /// The value as shown ('1/250', 'F2.8', 'AUTO').
  final String value;
  final List<SettingOption> options;
  final bool writable;

  /// Why it cannot be changed, as one line (null when it can).
  final String? reason;

  int get currentIndex {
    for (var i = 0; i < options.length; i++) {
      if (options[i].raw == raw) return i;
    }
    return -1;
  }
}

/// A snapshot of everything the viewfinder reads from the camera.
class CameraSettings {
  const CameraSettings({
    this.items = const [],
    this.exposureMode,
    this.isMovie = false,
    this.recording = false,
    this.batteryPercent,
    this.shotsRemaining,
  });
  static const empty = CameraSettings();

  final List<CameraSetting> items;

  /// The physical dial (P / A / S / M ...); read-only.
  final String? exposureMode;
  final bool isMovie, recording;
  final int? batteryPercent, shotsRemaining;

  CameraSetting? byKey(SettingKey key) {
    for (final s in items) {
      if (s.key == key) return s;
    }
    return null;
  }

  /// Shutter, aperture, ISO, exposure compensation, white balance.
  List<CameraSetting> get firstLayer => [
    for (final s in items)
      if (s.key.firstLayer) s,
  ];

  /// Focus mode, drive mode, file format, then the brand's own settings.
  List<CameraSetting> get secondLayer => [
    for (final s in items)
      if (!s.key.firstLayer) s,
  ];
}

/// The words every driver uses for the same thing, so a value reads the same
/// whatever the brand.
abstract final class SettingLabels {
  static const titles = <SettingKey, String>{
    SettingKey.shutter: '快门',
    SettingKey.aperture: '光圈',
    SettingKey.iso: 'ISO',
    SettingKey.exposureComp: '曝光',
    SettingKey.whiteBalance: '白平衡',
    SettingKey.focusMode: '对焦',
    SettingKey.driveMode: '驱动',
    SettingKey.fileFormat: '格式',
  };

  /// [seconds] as numerator / denominator: 1/250, 0.5", 2".
  static String shutter(int n, int d) {
    if (n <= 0 || d <= 0) return '';
    if (d == 1) return '$n"';
    if (n == 1) return '1/$d';
    final seconds = n / d;
    final text = seconds.toStringAsFixed(1);
    return '${text.endsWith('.0') && seconds >= 1 ? text.substring(0, text.length - 2) : text}"';
  }

  static const bulb = 'B';

  /// F-number as a real value: F2.8, F11.
  static String aperture(double f) {
    if (f <= 0) return '';
    final whole = (f - f.roundToDouble()).abs() < 0.05;
    return 'F${whole ? f.toStringAsFixed(0) : f.toStringAsFixed(1)}';
  }

  /// ISO number; [auto] shows AUTO; [noiseReduction] marks multi-frame NR.
  static String iso(int value, {bool auto = false, bool noiseReduction = false}) {
    if (auto) return 'AUTO';
    if (value <= 0) return '';
    return noiseReduction ? '$value NR' : '$value';
  }

  /// Exposure compensation in thousandths of an EV: +0.7, 0.0, −0.3.
  static String ev(int thousandths) {
    if (thousandths.abs() > 10000) return '';
    if (thousandths == 0) return '0.0';
    final text = (thousandths.abs() / 1000).toStringAsFixed(1);
    return '${thousandths > 0 ? '+' : '−'}$text';
  }

  static String whiteBalance(WhiteBalanceKind kind, {int? kelvin}) =>
      switch (kind) {
        WhiteBalanceKind.auto => '自动',
        WhiteBalanceKind.daylight => '日光',
        WhiteBalanceKind.cloudy => '阴天',
        WhiteBalanceKind.shade => '阴影',
        WhiteBalanceKind.tungsten => '白炽灯',
        WhiteBalanceKind.fluorescent => '荧光灯',
        WhiteBalanceKind.flash => '闪光灯',
        WhiteBalanceKind.custom => '自定义',
        WhiteBalanceKind.temperature =>
          kelvin != null && kelvin > 0 ? '${kelvin}K' : '色温',
      };

  static String focus(FocusKind kind) => switch (kind) {
    FocusKind.manual => 'MF',
    FocusKind.single => 'AF-S',
    FocusKind.continuous => 'AF-C',
    FocusKind.auto => 'AF-A',
    FocusKind.directManual => 'DMF',
  };

  static String drive(DriveKind kind) => switch (kind) {
    DriveKind.single => '单拍',
    DriveKind.continuous => '连拍',
    DriveKind.timer => '延时',
  };

  static String fileFormat(FileKind kind) => switch (kind) {
    FileKind.jpeg => 'JPEG',
    FileKind.raw => 'RAW',
    FileKind.rawJpeg => 'RAW + JPEG',
  };
}

enum WhiteBalanceKind {
  auto,
  daylight,
  cloudy,
  shade,
  tungsten,
  fluorescent,
  flash,
  custom,
  temperature,
}

enum FocusKind { manual, single, continuous, auto, directManual }

enum DriveKind { single, continuous, timer }

enum FileKind { jpeg, raw, rawJpeg }
