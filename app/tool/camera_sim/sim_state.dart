import 'dart:convert';
import 'dart:typed_data';

import 'package:dapple/camera/vendors/sony/ptp/sony_control.dart';

/// PTP data types as the Sony property dataset uses them.
abstract final class PtpType {
  static const int8 = 1, uint8 = 2, int16 = 3, uint16 = 4, int32 = 5, uint32 = 6, string = 0xffff;
  static int width(int type) => switch (type) {
    1 || 2 => 1,
    3 || 4 => 2,
    5 || 6 => 4,
    _ => throw ArgumentError('type $type'),
  };
}

/// One simulated device property.
class SimProp {
  SimProp(
    this.code,
    this.type,
    this.value, {
    this.values = const [],
    this.range,
    this.writable = true,
    this.enabled = 1,
    this.text,
  });
  final int code, type;
  int value;

  /// The camera's enumeration (form 2); empty with [range] set = form 1; else form 0.
  final List<int> values;
  final (int, int, int)? range;
  bool writable;

  /// Wire "enabled" byte: 0 disabled, 1 enabled, 2 display only.
  int enabled;
  String? text; // string properties (type 0xffff)

  bool get settable => writable && enabled == 1;
  bool accepts(int v) =>
      values.isNotEmpty ? values.contains(v) : (range != null ? v >= range!.$1 && v <= range!.$2 && (v - range!.$1) % range!.$3 == 0 : true);
}

/// Property codes the simulator knows (Sony SDIO numbering; the same codes
/// AlphaWire lists, see NOTICE).
abstract final class SimCode {
  static const aperture = 0x5007, whiteBalance = 0x5005, focusMode = 0x500a, exposureMode = 0x500e;
  static const exposureComp = 0x5010, driveMode = 0x5013, shutter = 0xd20d, kelvin = 0xd20f;
  static const iso = 0xd21e, recording = 0xd21d, battery = 0xd218, slot1 = 0xd249, slot2 = 0xd257;
  static const fileFormat = 0xd253, liveViewUrl = 0xd278;
}

/// How a camera body encodes its enumerations: newer bodies send ExposureProgramMode
/// and CaptureMode as uint32 (0x00020003 = A), older ones as uint16 (3 = A).
enum SimEnumStyle { wide, narrow }

/// The simulated body: properties, controls, AF state, shutter counter.
class SimCameraState {
  SimCameraState({
    this.enumStyle = SimEnumStyle.wide,
    this.vendorVersion = 310,
    this.model = 'ILCE-7RM5',
    this.udn = 'uuid:00000000-0000-1000-8000-00dabb1e0001',
    String exposureMode = 'A',
  }) {
    final wide = enumStyle == SimEnumStyle.wide;
    int mode(int low, int high) => wide ? (high << 16) | low : low;
    props = [
      SimProp(SimCode.exposureMode, wide ? PtpType.uint32 : PtpType.uint16,
          {'M': mode(1, 0), 'P': mode(2, 1), 'A': mode(3, 2), 'S': mode(4, 3)}[exposureMode]!,
          values: [mode(1, 0), mode(2, 1), mode(3, 2), mode(4, 3)], writable: false),
      SimProp(SimCode.shutter, PtpType.uint32, (1 << 16) | 125,
          values: [for (final d in [30, 60, 125, 250, 500, 1000]) (1 << 16) | d, (10 << 16) | 10]),
      SimProp(SimCode.aperture, PtpType.uint16, 560, values: [280, 400, 560, 800, 1100, 1600]),
      SimProp(SimCode.iso, PtpType.uint32, 400, values: [100, 200, 400, 800, 1600, 3200, 6400, 0xffffff]),
      SimProp(SimCode.exposureComp, PtpType.int16, 0, range: (-3000, 3000, 300)),
      SimProp(SimCode.whiteBalance, PtpType.uint16, 0x0002, values: [0x0002, 0x0004, 0x0006, 0x8010, 0x8011, 0x8012]),
      SimProp(SimCode.kelvin, PtpType.uint16, 5500, writable: false),
      SimProp(SimCode.focusMode, PtpType.uint16, 0x0002, values: [0x0001, 0x0002, 0x8004]),
      SimProp(SimCode.driveMode, wide ? PtpType.uint32 : PtpType.uint16, 1, values: [1, wide ? 0x00010002 : 0x0002]),
      // AlphaWire: 1 RAW, 2 RAW + JPEG, 3 JPEG.
      SimProp(SimCode.fileFormat, PtpType.uint8, 2, values: [1, 2, 3]),
      SimProp(SimCode.recording, PtpType.uint8, 0, writable: false),
      SimProp(SimCode.battery, PtpType.int8, 87, writable: false),
      SimProp(SimCode.slot1, PtpType.uint32, 1234, writable: false),
      SimProp(SimCode.slot2, PtpType.uint32, 0xffffffff, writable: false, enabled: 0),
      SimProp(SimCode.liveViewUrl, PtpType.string, 0, writable: false),
    ];
    applyModeDependencies();
  }

  final SimEnumStyle enumStyle;
  final int vendorVersion;
  final String model, udn;
  late final List<SimProp> props;
  int shots = 0;
  bool s1 = false, s2 = false, recording = false;

  /// AF: the frame the camera shows, in 640x480 camera space, and whether it is locked.
  int afX = 320, afY = 240;
  bool afLocked = false;
  bool afActive = false;

  /// Controls the body lists in GetExtDeviceInfo, with the type they carry.
  static const controls = <int>[
    SonyControlCode.s1Button,
    SonyControlCode.s2Button,
    SonyControlCode.aelButton,
    SonyControlCode.aflButton,
    SonyControlCode.requestOneShooting,
    SonyControlCode.movieRecButton,
    SonyControlCode.remoteTouchOperation,
    SonyControlCode.cancelRemoteTouchOperation,
  ];

  SimProp? prop(int code) {
    for (final p in props) {
      if (p.code == code) return p;
    }
    return null;
  }

  /// In A the shutter speed belongs to the camera, in S the aperture, in P both.
  void applyModeDependencies() {
    final mode = prop(SimCode.exposureMode)!.value & 0xffff;
    prop(SimCode.shutter)!.enabled = (mode == 1 || mode == 4) ? 1 : 2;
    prop(SimCode.aperture)!.enabled = (mode == 1 || mode == 3) ? 1 : 2;
  }

  int get exposureModeLow => prop(SimCode.exposureMode)!.value & 0xffff;

  // ---------------------------------------------------------------- encoding
  /// SDIO_GetExtDeviceInfo: u16 version, u32 n + n x u16 properties, u32 m + m x u16 controls.
  Uint8List extDeviceInfo({int version = 300}) {
    final b = BytesBuilder();
    void u16(int v) => b.add([v & 255, v >> 8]);
    void u32(int v) => b.add([v & 255, (v >> 8) & 255, (v >> 16) & 255, v >> 24]);
    u16(version);
    u32(props.length);
    for (final p in props) {
      u16(p.code);
    }
    u32(controls.length);
    for (final c in controls) {
      u16(c);
    }
    return b.takeBytes();
  }

  /// SDIO_GetAllExtDevicePropInfo: u64 count then descriptors, controls first.
  /// [liveViewUrl] is written into D278 as a counted UTF-16 string without NUL
  /// (the firmware 4.00 form the driver's tests describe).
  Uint8List allProperties(String liveViewUrl) {
    final b = BytesBuilder();
    void u8(int v) => b.addByte(v);
    void u16(int v) => b.add([v & 255, (v >> 8) & 255]);
    void value(int type, int v, {String? text}) {
      if (type == PtpType.string) {
        final s = text ?? '';
        u8(s.length);
        for (final c in s.codeUnits) {
          u16(c);
        }
        return;
      }
      for (var i = 0; i < PtpType.width(type); i++) {
        u8((v >> (8 * i)) & 255);
      }
    }

    b.add(Uint8List(8)..buffer.asByteData().setUint64(0, controls.length + props.length, Endian.little));
    for (final c in controls) {
      u16(c);
      u16(PtpType.uint16);
      u8(1); // control type
      u8(1); // enabled
      b.add([0, 0, 0, 0]); // reserved, as the driver expects for controls
      u8(0); // form
    }
    for (final p in props) {
      u16(p.code);
      u16(p.type);
      u8(p.writable ? 1 : 0);
      u8(p.enabled);
      final text = p.code == SimCode.liveViewUrl ? liveViewUrl : null;
      value(p.type, p.value, text: text);
      value(p.type, p.value, text: text);
      if (p.values.isNotEmpty) {
        u8(2);
        for (var set = 0; set < 2; set++) {
          u16(p.values.length);
          for (final v in p.values) {
            value(p.type, v);
          }
        }
      } else if (p.range != null) {
        u8(1);
        value(p.type, p.range!.$1);
        value(p.type, p.range!.$2);
        value(p.type, p.range!.$3);
      } else {
        u8(0);
      }
    }
    return b.takeBytes();
  }

  /// PTP GetDeviceInfo with the operations the Sony driver looks for.
  Uint8List deviceInfo() {
    final b = BytesBuilder();
    void u16(int v) => b.add([v & 255, v >> 8]);
    void u32(int v) => b.add([v & 255, (v >> 8) & 255, (v >> 16) & 255, v >> 24]);
    void str(String s) {
      if (s.isEmpty) {
        b.addByte(0);
        return;
      }
      b.addByte(s.length + 1);
      for (final c in s.codeUnits) {
        u16(c);
      }
      u16(0);
    }

    void array(List<int> v) {
      u32(v.length);
      v.forEach(u16);
    }

    u16(100);
    u32(0x11);
    u16(100);
    str('sony.net/SDIO');
    u16(0);
    array([0x1001, 0x1002, 0x1003, 0x1008, 0x1009, 0x9201, 0x9202, 0x9205, 0x9207, 0x9209, 0x9210, 0x9216]);
    array([0xc203, 0xc222]);
    array([for (final p in props) p.code]);
    array([]);
    array([0x3801]);
    str('Sony Corporation');
    str(model);
    str('2.00');
    str('00000000');
    return b.takeBytes();
  }

  /// The camera's text of a name for a shot, as it names files: DSC00001.
  String shotName(int n) => 'DSC${n.toString().padLeft(5, '0')}';

  static List<int> utf16(String s) => [for (final c in s.codeUnits) ...[c & 255, c >> 8]];
  static String dump(List<int> bytes) => base64Encode(bytes);
}
