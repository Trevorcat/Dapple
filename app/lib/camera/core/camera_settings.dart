import '../sony/ptp/sony_properties.dart';

/// The settings the viewfinder shows, in the order of the two layers.
enum SettingId {
  shutter,
  aperture,
  iso,
  exposureComp,
  whiteBalance,
  focusMode,
  driveMode,
  fileFormat,
}

/// One value the camera allows for a setting.
class SettingOption {
  const SettingOption(this.raw, this.text);
  final int raw;
  final String text;
}

/// One setting as the camera reports it: current value, the values it allows
/// (taken from the camera's own enumeration or range, never a fixed list) and
/// whether it can be written right now.
class CameraSetting {
  const CameraSetting({
    required this.id,
    required this.label,
    required this.code,
    required this.type,
    required this.raw,
    required this.value,
    required this.options,
    required this.writable,
    this.reason,
  });

  final SettingId id;

  /// The word under the value in the dock.
  final String label;

  /// Property code and wire type (for the write).
  final int code, type;

  /// Current raw value; null when the camera does not report it.
  final int? raw;

  /// The value as shown ('1/250', 'F2.8', 'ISO AUTO').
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

/// A snapshot of everything the viewfinder reads from the camera's property
/// dataset. Immutable; a new one is built for every refresh.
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

  CameraSetting? byId(SettingId id) {
    for (final s in items) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// Shutter, aperture, ISO, exposure compensation, white balance.
  List<CameraSetting> get firstLayer => [
    for (final s in items)
      if (s.id.index <= SettingId.whiteBalance.index) s,
  ];

  /// Focus mode, drive mode, file format.
  List<CameraSetting> get secondLayer => [
    for (final s in items)
      if (s.id.index > SettingId.whiteBalance.index) s,
  ];

  // ------------------------------------------------------------ parsing
  static const _specs = <(SettingId, int, String, String?)>[
    (SettingId.shutter, 53773, '快门', null),
    (SettingId.aperture, 20487, '光圈', null),
    (SettingId.iso, 53790, 'ISO', null),
    (SettingId.exposureComp, 20496, '曝光', '由机身拨盘控制'),
    (SettingId.whiteBalance, 20485, '白平衡', null),
    (SettingId.focusMode, 20490, '对焦', null),
    (SettingId.driveMode, 20499, '驱动', null),
    (SettingId.fileFormat, 53843, '格式', null),
  ];

  static CameraSettings fromDataset(SonyPropertyDataset ds) {
    final kelvin = _int(ds.byCode(53775)?.current);
    final items = <CameraSetting>[];
    for (final (id, code, label, dialReason) in _specs) {
      final p = ds.byCode(code);
      if (p == null) {
        items.add(CameraSetting(
          id: id, label: label, code: code, type: 4, raw: null, value: '—',
          options: const [], writable: false, reason: '相机没有提供这一项',
        ));
        continue;
      }
      String fmt(int raw) => format(id, raw, kelvin: kelvin);
      final raw = _int(p.current);
      final options = <SettingOption>[
        for (final v in _optionValues(p))
          if (fmt(v).isNotEmpty) SettingOption(v, fmt(v)),
      ];
      final writable = p.writable && options.isNotEmpty;
      items.add(CameraSetting(
        id: id,
        label: label,
        code: code,
        type: p.type,
        raw: raw,
        value: raw == null || fmt(raw).isEmpty ? '—' : fmt(raw),
        options: options,
        writable: writable,
        reason: writable
            ? null
            : (dialReason ?? '当前拍摄模式下由相机控制'),
      ));
    }
    final mode = _int(ds.byCode(20494)?.current);
    final recording = _int(ds.byCode(53789)?.current);
    final battery = _int(ds.byCode(53784)?.current);
    final slot1 = _count(ds.byCode(53833)), slot2 = _count(ds.byCode(53847));
    return CameraSettings(
      items: List.unmodifiable(items),
      exposureMode: _exposureMode(mode),
      isMovie: mode == 31 || mode == 32,
      recording: recording != null && recording != 0,
      batteryPercent: battery != null && battery >= 0 && battery <= 100 ? battery : null,
      shotsRemaining: slot1 == null ? slot2 : (slot2 == null ? slot1 : null),
    );
  }

  static int? _int(Object? v) => v is int ? v : null;
  static int? _count(SonyProperty? p) {
    final v = p != null && p.enabled ? _int(p.current) : null;
    return v != null && v >= 0 && v < 0xffffffff ? v : null;
  }

  /// The camera's allowed values: the enumeration it sent, else the range
  /// (min..max by step). Duplicates removed, order kept.
  static List<int> _optionValues(SonyProperty p) {
    final out = <int>[];
    if (p.form == 2) {
      final source = p.setValues.isNotEmpty ? p.setValues : p.getValues;
      for (final v in source) {
        if (v is int && !out.contains(v)) out.add(v);
      }
    } else if (p.form == 1 && p.ranges.isNotEmpty) {
      final r = p.ranges.first;
      final min = _int(r.min), max = _int(r.max), step = _int(r.step);
      if (min != null && max != null && step != null && step > 0) {
        for (var v = min; v <= max && out.length < 512; v += step) {
          out.add(v);
        }
      }
    }
    return out;
  }

  // --------------------------------------------------------- formatting
  /// Human text of one raw value; empty when it has no meaning to show.
  static String format(SettingId id, int raw, {int? kelvin}) => switch (id) {
    SettingId.shutter => formatShutter(raw),
    SettingId.aperture => formatAperture(raw),
    SettingId.iso => formatIso(raw),
    SettingId.exposureComp => formatEv(raw),
    SettingId.whiteBalance => formatWhiteBalance(raw, kelvin: kelvin),
    SettingId.focusMode => _focus[raw] ?? '其他',
    SettingId.driveMode => _drive[raw] ?? '其他',
    SettingId.fileFormat => _fileFormat[raw] ?? '其他',
  };

  /// Sony packs numerator and denominator into two uint16s; 0 is bulb.
  static String formatShutter(int raw) {
    if (raw == 0) return 'B';
    if (raw < 0 || raw >= 0xffffffff) return '';
    final n = (raw >> 16) & 0xffff, d = raw & 0xffff;
    if (n == 0 || d == 0) return '';
    if (d == 1) return '$n"';
    if (n == 1) return '1/$d';
    final seconds = n / d;
    final text = seconds.toStringAsFixed(1);
    return '${text.endsWith('.0') && seconds >= 1 ? text.substring(0, text.length - 2) : text}"';
  }

  /// FNumber is hundredths of an f-stop.
  static String formatAperture(int raw) {
    if (raw <= 0 || raw >= 0xffff) return '';
    final f = raw / 100;
    return 'F${raw % 100 == 0 ? f.toStringAsFixed(0) : f.toStringAsFixed(1)}';
  }

  /// 0xFFFFFF is the auto sentinel; a non-zero high byte marks multi-frame NR.
  static String formatIso(int raw) {
    if (raw <= 0) return '';
    final value = raw & 0xffffff;
    final nr = raw >> 24 != 0;
    if (value == 0xffffff) return 'AUTO';
    return nr ? '$value NR' : '$value';
  }

  /// Exposure bias is thousandths of an EV.
  static String formatEv(int raw) {
    if (raw.abs() > 10000) return '';
    final text = (raw.abs() / 1000).toStringAsFixed(1);
    if (raw == 0) return '0.0';
    return '${raw > 0 ? '+' : '−'}$text';
  }

  static String formatWhiteBalance(int raw, {int? kelvin}) {
    if (raw == 0x8012) {
      return kelvin != null && kelvin > 0 ? '${kelvin}K' : '色温';
    }
    return _wb[raw] ?? '其他';
  }

  static const _wb = <int, String>{
    0x0002: '自动',
    0x0004: '日光',
    0x0006: '白炽灯',
    0x0007: '闪光灯',
    0x8001: '荧光灯 暖白',
    0x8002: '荧光灯 冷白',
    0x8003: '荧光灯 日白',
    0x8004: '荧光灯 日光',
    0x8010: '阴天',
    0x8011: '阴影',
    0x8020: '自定义',
    0x8021: '自定义',
    0x8022: '自定义',
  };
  static const _focus = <int, String>{
    0x0001: 'MF',
    0x0002: 'AF-S',
    0x8004: 'AF-C',
    0x8005: 'AF-A',
    0x8006: 'DMF',
  };
  static const _drive = <int, String>{0x0001: '单拍', 0x0002: '连拍'};
  static const _fileFormat = <int, String>{
    1: 'JPEG',
    2: 'RAW',
    3: 'RAW + JPEG',
  };

  /// EnumExposureProgramMode wire values (1-based); unverified on hardware.
  static String? _exposureMode(int? code) => switch (code) {
    1 => 'M',
    2 => 'P',
    3 => 'A',
    4 => 'S',
    5 || 6 => 'P*',
    8 => 'AUTO',
    9 => 'AUTO+',
    31 => '视频 P',
    32 => '视频 A',
    _ => null,
  };
}
