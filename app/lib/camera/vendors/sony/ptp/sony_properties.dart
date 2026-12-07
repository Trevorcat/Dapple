import 'dart:typed_data';
import 'sony_prop_names.dart';
export 'sony_prop_names.dart';

/// One typed form-1 range.
class SonyPropertyRange {
  const SonyPropertyRange(this.min, this.max, this.step);

  final Object min;
  final Object max;
  final Object step;
}

/// A Sony property descriptor. Control descriptors have no values.
///
/// Numeric values are ints when representable as signed 64-bit integers and
/// BigInts otherwise; this preserves uint64 and signed/unsigned 128-bit values.
class SonyProperty {
  SonyProperty({
    required this.code,
    required this.type,
    required this.enabled,
    required this.form,
    required this.current,
    required this.defaultValue,
    List<SonyPropertyRange> ranges = const [],
    List<Object> values = const [],
    List<Object>? setValues,
    List<Object>? getValues,
    this.getSet = 1,
    int? enabledState,
  }) : ranges = List.unmodifiable(ranges),
       values = List.unmodifiable(values),
       setValues = List.unmodifiable(setValues ?? values),
       getValues = List.unmodifiable(getValues ?? const []),
       enabledState = enabledState ?? (enabled ? 1 : 0);

  final int code;
  String get name =>
      SonyDevicePropNames.nameOf(code) ??
      '0x${code.toRadixString(16).toUpperCase().padLeft(4, '0')}';
  final int type;
  final bool enabled;
  final int form;
  final Object? current;
  final Object? defaultValue;
  final List<SonyPropertyRange> ranges;

  /// Both form-2 enumeration sets, in wire order, including duplicates.
  final List<Object> values;

  /// The first enumeration set (values the camera accepts as a write) and the
  /// second (values it can report). Which is which follows the wire order;
  /// not verified on hardware.
  final List<Object> setValues, getValues;

  /// Wire flags: [getSet] 1 = writable, 0 = read-only; [enabledState] 0 =
  /// disabled, 1 = enabled, 2 = display only.
  final int getSet, enabledState;

  /// The camera accepts a write of this property right now.
  bool get writable => getSet == 1 && enabledState == 1;
  bool get isString => type == 0xffff;
}

class SonyPropertyDataset {
  SonyPropertyDataset._(List<SonyProperty> properties, this.liveViewUrl)
    : properties = List.unmodifiable(properties);

  final List<SonyProperty> properties;
  final String? liveViewUrl;

  SonyProperty? byCode(int code) {
    for (final property in properties) {
      if (property.code == code) return property;
    }
    return null;
  }

  int? _currentInt(int code) {
    final property = byCode(code);
    final value = property?.current;
    return property?.enabled == true && value is int ? value : null;
  }

  // Raw values selected by enum name; units and camera availability have not
  // been verified on hardware. Do not interpret these as formatted UI values.
  int? get exposureMode => _currentInt(20494); // ExposureProgramMode
  int? get aperture => _currentInt(20487); // FNumber
  int? get shutterSpeed => _currentInt(53773); // ShutterSpeed
  int? get iso => _currentInt(53790); // ISOSensitivity
  int? get exposureCompensation =>
      _currentInt(20496); // ExposureBiasCompensation
  int? get whiteBalance => _currentInt(20485); // WhiteBalance
  int? get driveMode => _currentInt(20499); // StillCaptureMode
  int? get batteryRemaining => _currentInt(53784); // BatteryRemaining
  int? get remainingShotsSlot1 =>
      _currentInt(53833); // MediaSLOT1RemainingNumberShots
  int? get remainingShotsSlot2 =>
      _currentInt(53847); // MediaSLOT2RemainingNumberShots

  /// The active slot cannot be established from enum names alone.
  /// Not verified on hardware; use the explicit per-slot getters instead.
  int? get remainingShots => null;

  /// ExposureProgramMode value-to-name mapping is not verified on hardware.
  String? get exposureModeName => null;

  /// Parses SDIO_GetAllExtDevicePropInfo, including reserved control records.
  /// Throws FormatException for malformed, truncated or trailing data.
  static SonyPropertyDataset parse(
    Uint8List bytes, {
    Set<int> controlCodes = const {},
  }) {
    final reader = _PropertyReader(bytes);
    final count = reader.unsigned(8);
    if (count > BigInt.from(4096)) reader.invalid('property_count_limit');
    final properties = <SonyProperty>[];
    String? url;
    for (var i = 0; i < count.toInt(); i++) {
      final code = reader.u16();
      final type = reader.u16();
      final getSet = reader.u8(); // Get/set flag or control type.
      final enabledByte = reader.u8();
      final enabled = enabledByte == 1 || enabledByte == 2;
      Object? defaultValue;
      Object? current;
      final ranges = <SonyPropertyRange>[];
      final values = <Object>[], setValues = <Object>[], getValues = <Object>[];
      final int form;
      if (_knownControlCodes.contains(code) || controlCodes.contains(code)) {
        reader.skip(4); // Reserved payload, not typed default/current values.
        form = reader.u8();
      } else {
        // Firmware 4.00 D278 counts code units without a required final NUL.
        defaultValue = reader.value(type, countedUrl: code == 0xd278);
        current = reader.value(type, countedUrl: code == 0xd278);
        form = reader.u8();
        if (form == 1) {
          ranges.add(
            SonyPropertyRange(
              reader.value(type),
              reader.value(type),
              reader.value(type),
            ),
          );
        } else if (form == 2) {
          for (var set = 0; set < 2; set++) {
            final length = reader.u16();
            if (length > 4096) reader.invalid('enumeration_limit');
            for (var j = 0; j < length; j++) {
              final v = reader.value(type);
              values.add(v);
              (set == 0 ? setValues : getValues).add(v);
            }
          }
        } else if (form != 0) {
          reader.invalid('unknown_form');
        }
        if (code == 0xd278 && enabled) {
          if (url != null ||
              current is! String ||
              current.isEmpty ||
              RegExp(r'[\x00-\x1f\x7f]').hasMatch(current)) {
            reader.invalid('invalid_liveview_url');
          }
          url = current;
        }
      }
      properties.add(
        SonyProperty(
          code: code,
          type: type,
          enabled: enabled,
          form: form,
          current: current,
          defaultValue: defaultValue,
          ranges: ranges,
          values: values,
          setValues: setValues,
          getValues: getValues,
          getSet: getSet,
          enabledState: enabledByte,
        ),
      );
    }
    if (reader.offset != bytes.length) reader.invalid('trailing_data');
    return SonyPropertyDataset._(properties, url);
  }

  // Same built-in control set as SonyPtpSession.propertyLiveViewUrl.
  static const _knownControlCodes = <int>{
    53953,
    53954,
    53955,
    53956,
    53959,
    53960,
    53961,
    53965,
    53966,
    53967,
    53968,
    53969,
    53970,
    53971,
    53972,
    53973,
    53974,
    53975,
    53976,
    53977,
    53978,
    53979,
    53980,
    53981,
    53987,
    53988,
    53989,
    53992,
    54000,
    54001,
    54006,
    54024,
    54031,
    54032,
    54033,
    54034,
    54035,
  };
}

class _PropertyReader {
  _PropertyReader(Uint8List bytes) : data = ByteData.sublistView(bytes);

  final ByteData data;
  int offset = 0;

  Never invalid(String reason) => throw FormatException(
    'Invalid Sony property dataset: $reason',
    null,
    offset,
  );

  void require(int length) {
    if (length < 0 || length > data.lengthInBytes - offset) {
      invalid('truncated_dataset');
    }
  }

  void skip(int length) {
    require(length);
    offset += length;
  }

  int u8() {
    require(1);
    return data.getUint8(offset++);
  }

  int u16() {
    require(2);
    final value = data.getUint16(offset, Endian.little);
    offset += 2;
    return value;
  }

  BigInt unsigned(int width) {
    require(width);
    var result = BigInt.zero;
    for (var i = 0; i < width; i++) {
      result |= BigInt.from(data.getUint8(offset + i)) << (i * 8);
    }
    offset += width;
    return result;
  }

  Object value(int type, {bool countedUrl = false}) {
    if (type == 0xffff) {
      final count = u8();
      if (count == 0) return '';
      require(count * 2);
      final units = [for (var i = 0; i < count; i++) u16()];
      if (units.last != 0 && !countedUrl) invalid('unterminated_string');
      if (units.last == 0) units.removeLast();
      return String.fromCharCodes(units);
    }
    final width = switch (type) {
      1 || 2 => 1,
      3 || 4 => 2,
      5 || 6 => 4,
      7 || 8 => 8,
      9 || 10 => 16,
      _ => invalid('unsupported_type'),
    };
    var result = unsigned(width);
    if (type.isOdd &&
        (result & (BigInt.one << (width * 8 - 1))) != BigInt.zero) {
      result -= BigInt.one << (width * 8);
    }
    if (result >= -(BigInt.one << 63) && result < (BigInt.one << 63)) {
      return result.toInt();
    }
    return result;
  }
}
