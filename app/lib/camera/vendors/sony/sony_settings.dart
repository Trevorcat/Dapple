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
      isMovie: _isMovie(mode),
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
    SettingKey.driveMode => _driveKind(raw) == null ? '其他' : SettingLabels.drive(_driveKind(raw)!),
    SettingKey.fileFormat => _file[raw] == null ? '其他' : SettingLabels.fileFormat(_file[raw]!),
    _ => '', // not a Sony setting
  };

  /// Sony packs numerator and denominator into two uint16s; 0 is bulb.
  static String shutter(int raw) {
    if (raw == 0) return SettingLabels.bulb;
    if (raw < 0 || raw >= 0xffffffff) return '';
    return SettingLabels.shutter((raw >> 16) & 0xffff, raw & 0xffff);
  }

  /// 0xFFFFFF is the auto sentinel. The high byte is the ISO mode: 0 and 0x10 are plain
  /// sensitivities, 1 and 2 multi-frame noise reduction (AlphaWire, docs/camera/simulator.md).
  static String iso(int raw) {
    if (raw <= 0) return '';
    final value = raw & 0xffffff;
    return SettingLabels.iso(value, auto: value == 0xffffff, noiseReduction: raw >> 24 == 1 || raw >> 24 == 2);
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
    0x0005: WhiteBalanceKind.fluorescent,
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
    0x8023: WhiteBalanceKind.custom,
  };
  static const _focus = <int, FocusKind>{
    0x0001: FocusKind.manual,
    0x0002: FocusKind.single,
    0x8004: FocusKind.continuous,
    0x8005: FocusKind.auto,
    0x8006: FocusKind.directManual,
  };

  /// StillCaptureMode. Newer bodies send a uint32 whose low 16 bits are the old uint16
  /// value (0x00010002 = continuous Hi, 0x00018012 = Lo): only the low half says which.
  static DriveKind? _driveKind(int raw) {
    final low = raw & 0xffff;
    if (low == 0x0001) return DriveKind.single;
    if (low == 0x0002 || (low >= 0x8010 && low <= 0x8017)) return DriveKind.continuous;
    if (low >= 0x8003 && low <= 0x8005) return DriveKind.timer;
    return null;
  }

  /// Image file format (D253, uint8) as AlphaWire lists it: 1 RAW, 2 RAW + JPEG, 3 JPEG.
  /// 4 (RAW + HEIF) and 5 (HEIF) have no label here and read as "other".
  static const _file = <int, FileKind>{1: FileKind.raw, 2: FileKind.rawJpeg, 3: FileKind.jpeg};

  /// ExposureProgramMode. Newer bodies send a uint32 (0x00020003 = A), older ones a uint16
  /// (3 = A): the low 16 bits name the mode in both (AlphaWire tables). 8, 9, 31 and 32 are
  /// this app's earlier guesses and stay readable.
  /// The camera's exposure-mode name for a raw value (null when unknown).
  static String? exposureModeText(int? code) => _exposureMode(code);

  static bool isMovieMode(int? code) => _isMovie(code);

  static String? _exposureMode(int? code) {
    if (code == null) return null;
    return switch (code & 0xffff) {
      1 => 'M',
      2 => 'P',
      3 => 'A',
      4 => 'S',
      5 || 6 => 'P*',
      0x8000 || 8 => 'AUTO',
      0x8001 || 9 => 'AUTO+',
      31 || 0x8050 || 0x8059 => '视频 P',
      32 || 0x8051 || 0x805a => '视频 A',
      0x8052 || 0x805b => '视频 S',
      0x8053 || 0x805c => '视频 M',
      0x8054 || 0x805d => '视频 AUTO',
      _ => null,
    };
  }

  static bool _isMovie(int? code) {
    if (code == null) return false;
    final low = code & 0xffff;
    return low == 31 || low == 32 || (low >= 0x8050 && low <= 0x8054) || (low >= 0x8059 && low <= 0x805d);
  }
}
