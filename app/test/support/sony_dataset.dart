import 'dart:typed_data';

import 'package:dapple/camera/vendors/sony/ptp/sony_properties.dart';

List<int> le(int value, int width) => [
  for (var i = 0; i < width; i++) (value >> (8 * i)) & 255,
];

/// One SDIO_GetAllExtDevicePropInfo record as the camera writes it.
List<int> prop(
  int code,
  int type, {
  required int current,
  int? defaultValue,
  int getSet = 1,
  int enabled = 1,
  List<int> enumSet = const [],
  List<int> enumGet = const [],
  List<int>? range,
}) {
  final width = switch (type) {
    1 || 2 => 1,
    3 || 4 => 2,
    5 || 6 => 4,
    _ => 8,
  };
  return [
    ...le(code, 2),
    ...le(type, 2),
    getSet,
    enabled,
    ...le(defaultValue ?? current, width),
    ...le(current, width),
    if (range != null) ...[1, for (final v in range) ...le(v, width)]
    else if (enumSet.isNotEmpty || enumGet.isNotEmpty) ...[
      2,
      ...le(enumSet.length, 2),
      for (final v in enumSet) ...le(v, width),
      ...le(enumGet.length, 2),
      for (final v in enumGet) ...le(v, width),
    ]
    else
      0,
  ];
}

/// The counted, unterminated URL record of alpha7R V firmware 4.00 (D278).
List<int> liveViewUrlRecord([String url = 'http://192.168.122.1:60152/liveview.JPG']) => [
  0x78, 0xd2, 0xff, 0xff, 0, 1, 0,
  url.length,
  for (final u in url.codeUnits) ...le(u, 2),
  0,
];

/// A button the camera lists as a control: reserved payload, no values.
const controlRecord = [0xc1, 0xd2, 2, 0, 0, 1, 0, 0, 0, 0, 0];

int shutterRaw(int n, int d) => (n << 16) | d;

/// A dataset in the shape firmware 4.00 sends: URL, control records, then the
/// exposure properties with their own enumerations and ranges.
Uint8List cameraDataset({
  int shutter = 0x000100fa, // 1/250
  int aperture = 280,
  int iso = 400,
  int ev = 0,
  int wb = 0x0002,
  int focus = 0x0002,
  int drive = 0x0001,
  int format = 2,
  int mode = 3, // A
  int battery = 76,
  int shots = 1234,
  int recording = 0,
  bool shutterWritable = true,
}) {
  final records = <List<int>>[
    liveViewUrlRecord(),
    controlRecord,
    prop(53773, 6,
        current: shutter,
        getSet: shutterWritable ? 1 : 0,
        enumSet: [
          shutterRaw(1, 125),
          shutterRaw(1, 160),
          shutterRaw(1, 200),
          shutterRaw(1, 250),
          shutterRaw(1, 320),
          shutterRaw(5, 10),
        ],
        enumGet: [shutterRaw(1, 250)]),
    prop(20487, 4, current: aperture, enumSet: [280, 400, 560, 800, 1100]),
    prop(53790, 6,
        current: iso,
        enumSet: [0xffffff, 100, 200, 400, 800, 1600],
        enumGet: [0xffffff, 50, 100, 200, 400, 800, 1600, 3200]),
    prop(20496, 3, current: ev & 0xffff, range: [(-3000) & 0xffff, 3000, 300]),
    prop(20485, 4, current: wb, enumSet: [2, 4, 0x8010, 6, 0x8012]),
    prop(53775, 4, current: 5500),
    prop(20490, 4, current: focus, enumSet: [1, 2, 0x8004]),
    prop(20499, 4, current: drive, enabled: 2, getSet: 0, enumSet: [1, 2]),
    prop(53843, 4, current: format, enumSet: [1, 2, 3]),
    prop(20494, 6, current: mode, getSet: 0, enabled: 2),
    prop(53784, 2, current: battery),
    prop(53833, 6, current: shots),
    prop(53789, 2, current: recording),
  ];
  return Uint8List.fromList([
    ...le(records.length, 8),
    for (final r in records) ...r,
  ]);
}

SonyPropertyDataset cameraProperties({
  int shutter = 0x000100fa,
  int iso = 400,
  int mode = 3,
  int recording = 0,
  int focus = 0x0002,
  bool shutterWritable = true,
}) => SonyPropertyDataset.parse(
  cameraDataset(
    shutter: shutter,
    iso: iso,
    mode: mode,
    recording: recording,
    focus: focus,
    shutterWritable: shutterWritable,
  ),
  controlCodes: const {},
);
