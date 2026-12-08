import '../../core/camera_settings.dart';
import 'ptp/sony_properties.dart';

/// Sony's property codes and wire values, mapped onto the generic settings.
class SonySettings {
  const SonySettings._();

  /// (key, SDIO property code). Everything the UI knows about a property is
  /// the key; the code never leaves this folder.
  static const codes = <SettingKey, int>{
    SettingKey.shutter: 53773,
    SettingKey.aperture: 20487,
    SettingKey.iso: 53790,
    SettingKey.exposureComp: 20496,
    SettingKey.whiteBalance: 20485,
    SettingKey.focusMode: 20490,
    SettingKey.driveMode: 20499,
    SettingKey.fileFormat: 53843,
  };
  static const _kelvin = 53775, _mode = 20494, _recording = 53789;
  static const _battery = 53784, _slot1 = 53833, _slot2 = 53847;

  static CameraSettings parse(SonyPropertyDataset ds) {
    final kelvin = _int(ds.byCode(_kelvin)?.current);
    final items = <CameraSetting>[];
    for (final entry in codes.entries) {
      final key = entry.key;
      final label = SettingLabels.titles[key]!;
      final p = ds.byCode(entry.value);
      if (p == null) {
        items.add(CameraSetting(
          key: key, label: label, raw: null, value: '—',
          options: const [], writable: false, reason: '相机没有提供这一项',
        ));
        continue;
      }
      String fmt(int raw) => format(key, raw, kelvin: kelvin);
      final raw = _int(p.current);
      final options = <SettingOption>[
        for (final v in _optionValues(p))
          if (fmt(v).isNotEmpty) SettingOption(v, fmt(v)),
      ];
      final writable = p.writable && options.isNotEmpty;
      items.add(CameraSetting(
        key: key,
        label: label,
        raw: raw,
        value: raw == null || fmt(raw).isEmpty ? '—' : fmt(raw),
        options: options,
        writable: writable,
        reason: writable
            ? null
            : (key == SettingKey.exposureComp ? '由机身拨盘控制' : '当前拍摄模式下由相机控制'),
      ));
    }
    final mode = _int(ds.byCode(_mode)?.current);
    final recording = _int(ds.byCode(_recording)?.current);
    final battery = _int(ds.byCode(_battery)?.current);
    final slot1 = _count(ds.byCode(_slot1)), slot2 = _count(ds.byCode(_slot2));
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

  /// The camera's allowed values: the enumeration it sent, else the range.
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

  /// Human text of one raw Sony value; empty when it has no meaning to show.
  static String format(SettingKey key, int raw, {int? kelvin}) => switch (key) {
    SettingKey.shutter => shutter(raw),
    SettingKey.aperture =>
      raw <= 0 || raw >= 0xffff ? '' : SettingLabels.aperture(raw / 100),
    SettingKey.iso => iso(raw),
    SettingKey.exposureComp => SettingLabels.ev(raw),
    SettingKey.whiteBalance => whiteBalance(raw, kelvin: kelvin),
    SettingKey.focusMode => _focus[raw] == null ? '其他' : SettingLabels.focus(_focus[raw]!),
    SettingKey.driveMode => _drive[raw] == null ? '其他' : SettingLabels.drive(_drive[raw]!),
    SettingKey.fileFormat => _file[raw] == null ? '其他' : SettingLabels.fileFormat(_file[raw]!),
    _ => '', // not a Sony setting
  };

  /// Sony packs numerator and denominator into two uint16s; 0 is bulb.
  static String shutter(int raw) {
    if (raw == 0) return SettingLabels.bulb;
    if (raw < 0 || raw >= 0xffffffff) return '';
    return SettingLabels.shutter((raw >> 16) & 0xffff, raw & 0xffff);
  }

  /// 0xFFFFFF is the auto sentinel; a non-zero high byte marks multi-frame NR.
  static String iso(int raw) {
    if (raw <= 0) return '';
    final value = raw & 0xffffff;
    return SettingLabels.iso(value, auto: value == 0xffffff, noiseReduction: raw >> 24 != 0);
  }

  static String whiteBalance(int raw, {int? kelvin}) {
    final kind = _wb[raw];
    if (kind == null) return '其他';
    final base = SettingLabels.whiteBalance(kind, kelvin: kelvin);
    return switch (raw) {
      0x8001 => '$base 暖白',
      0x8002 => '$base 冷白',
      0x8003 => '$base 日白',
      0x8004 => '$base 日光',
      _ => base,
    };
  }

  static const _wb = <int, WhiteBalanceKind>{
    0x0002: WhiteBalanceKind.auto,
    0x0004: WhiteBalanceKind.daylight,
    0x0006: WhiteBalanceKind.tungsten,
    0x0007: WhiteBalanceKind.flash,
    0x8001: WhiteBalanceKind.fluorescent,
    0x8002: WhiteBalanceKind.fluorescent,
    0x8003: WhiteBalanceKind.fluorescent,
    0x8004: WhiteBalanceKind.fluorescent,
    0x8010: WhiteBalanceKind.cloudy,
    0x8011: WhiteBalanceKind.shade,
    0x8012: WhiteBalanceKind.temperature,
    0x8020: WhiteBalanceKind.custom,
    0x8021: WhiteBalanceKind.custom,
    0x8022: WhiteBalanceKind.custom,
  };
  static const _focus = <int, FocusKind>{
    0x0001: FocusKind.manual,
    0x0002: FocusKind.single,
    0x8004: FocusKind.continuous,
    0x8005: FocusKind.auto,
    0x8006: FocusKind.directManual,
  };
  static const _drive = <int, DriveKind>{0x0001: DriveKind.single, 0x0002: DriveKind.continuous};
  // Sony's file-format values are not verified on hardware.
  static const _file = <int, FileKind>{1: FileKind.jpeg, 2: FileKind.raw, 3: FileKind.rawJpeg};

  /// ExposureProgramMode wire values (1-based); unverified on hardware.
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
