import 'dart:typed_data';

import 'package:dapple/camera/vendors/sony/ptp/sony_liveview.dart';
import 'package:dapple/camera/vendors/sony/ptp/sony_properties.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> le(int value, int width) => [
  for (var i = 0; i < width; i++) (value >> (8 * i)) & 255,
];

List<int> text(String value, {bool terminated = true}) => [
  value.codeUnits.length + (terminated ? 1 : 0),
  for (final unit in value.codeUnits) ...le(unit, 2),
  if (terminated) 0,
  if (terminated) 0,
];

List<int> record(
  int code,
  int type,
  List<int> defaultValue,
  List<int> current, {
  int enabled = 1,
  int form = 0,
  List<int> tail = const [],
}) => [
  ...le(code, 2),
  ...le(type, 2),
  0,
  enabled,
  ...defaultValue,
  ...current,
  form,
  ...tail,
];

Uint8List dataset(List<List<int>> records) => Uint8List.fromList([
  ...le(records.length, 8),
  for (final item in records) ...item,
]);

void main() {
  test('empty dataset, unknown names and immutable properties', () {
    final parsed = SonyPropertyDataset.parse(dataset([]));
    expect(parsed.properties, isEmpty);
    expect(parsed.byCode(123), isNull);
    expect(parsed.liveViewUrl, isNull);
    expect(parsed.exposureModeName, isNull);
    expect(SonyDevicePropNames.nameOf(53880), 'LiveViewUrl');
    expect(SonyDevicePropNames.nameOf(53778), 'Saturation');
    expect(SonyDevicePropNames.nameOf(57648), 'MyStyleNumber');
    expect(SonyDevicePropNames.nameOf(0xbeef), isNull);
    expect(() => parsed.properties.clear(), throwsUnsupportedError);
  });

  test('all integer types preserve width and signedness', () {
    for (var type = 1; type <= 10; type++) {
      final width = 1 << ((type - 1) ~/ 2);
      final signed = type.isOdd;
      final raw = List<int>.filled(width, 255);
      final value = SonyPropertyDataset.parse(
        dataset([record(0xbeef, type, List.filled(width, 0), raw)]),
      ).properties.single;
      final expected = signed
          ? BigInt.from(-1)
          : (BigInt.one << (width * 8)) - BigInt.one;
      expect(
        value.current.toString(),
        expected.toString(),
        reason: 'type $type',
      );
      expect(value.defaultValue.toString(), '0');
      expect(value.name, '0xBEEF');
      expect(value.type, type);
      expect(value.enabled, isTrue);
      expect(value.isString, isFalse);
    }
  });

  test('range and both enumeration sets retain typed values', () {
    final parsed = SonyPropertyDataset.parse(
      dataset([
        record(
          20496,
          3,
          le(0, 2),
          le(-2, 2),
          form: 1,
          tail: [...le(-5, 2), ...le(5, 2), ...le(1, 2)],
        ),
        record(
          20485,
          4,
          le(1, 2),
          le(2, 2),
          form: 2,
          tail: [
            ...le(2, 2),
            ...le(1, 2),
            ...le(2, 2),
            ...le(1, 2),
            ...le(7, 2),
          ],
        ),
      ]),
    );
    final range = parsed.byCode(20496)!.ranges.single;
    expect([range.min, range.max, range.step], [-5, 5, 1]);
    expect(parsed.byCode(20485)!.values, [1, 2, 7]);
    expect(() => parsed.properties.last.values.clear(), throwsUnsupportedError);
  });

  test('signed minima and positive 128-bit values are exact', () {
    for (var type = 1; type <= 9; type += 2) {
      final width = 1 << ((type - 1) ~/ 2);
      final minimum = [...List<int>.filled(width - 1, 0), 128];
      final maximum = [...List<int>.filled(width - 1, 255), 127];
      final property = SonyPropertyDataset.parse(
        dataset([record(0xbeef, type, minimum, maximum)]),
      ).properties.single;
      expect(
        property.defaultValue.toString(),
        (-(BigInt.one << (width * 8 - 1))).toString(),
      );
      expect(
        property.current.toString(),
        ((BigInt.one << (width * 8 - 1)) - BigInt.one).toString(),
      );
    }
  });

  test('disabled or nonnumeric common fields return null', () {
    final parsed = SonyPropertyDataset.parse(
      dataset([
        record(20487, 4, le(0, 2), le(280, 2), enabled: 0),
        record(53790, 0xffff, [0], text('auto')),
      ]),
    );
    expect(parsed.aperture, isNull);
    expect(parsed.iso, isNull);
    expect(parsed.properties.first.current, 280);
  });

  test('UTF-16 strings include empty and surrogate pairs in forms 1 and 2', () {
    final parsed = SonyPropertyDataset.parse(
      dataset([
        record(
          0xbeef,
          0xffff,
          [0],
          text('相机😀'),
          form: 2,
          tail: [...le(1, 2), ...text('A'), ...le(0, 2)],
        ),
        record(
          0xbeee,
          0xffff,
          text(''),
          text('b'),
          form: 1,
          tail: [...text('a'), ...text('z'), ...text('c')],
        ),
      ]),
    );
    expect(parsed.properties.first.current, '相机😀');
    expect(parsed.properties.first.defaultValue, '');
    expect(parsed.properties.first.isString, isTrue);
    expect(parsed.properties.first.values, ['A']);
    expect(parsed.properties.last.ranges.single.max, 'z');
  });

  test('built-in and announced controls have no value segments', () {
    final bytes = dataset([
      record(53953, 0, [1, 2, 3, 4], [], form: 2),
      record(0xbeef, 0, [4, 3, 2, 1], [], form: 1),
      record(53880, 0xffff, [0], text('http://camera/live')),
    ]);
    final parsed = SonyPropertyDataset.parse(bytes, controlCodes: {0xbeef});
    expect(parsed.properties.first.current, isNull);
    expect(parsed.properties.first.defaultValue, isNull);
    expect(parsed.properties[1].ranges, isEmpty);
    expect(
      parsed.liveViewUrl,
      SonyPtpDecode.propertyLiveViewUrl(bytes, controlCodes: {0xbeef}),
    );
  });

  test(
    'URL matches baseline for terminated and firmware 4 counted strings',
    () {
      for (final terminated in [false, true]) {
        for (final enabled in [0, 1, 2, 3]) {
          const url = 'http://camera/live?token=%2F';
          final bytes = dataset([
            record(
              53880,
              0xffff,
              text(url, terminated: terminated),
              text(url, terminated: terminated),
              enabled: enabled,
            ),
          ]);
          final parsed = SonyPropertyDataset.parse(bytes);
          if (enabled == 1 || enabled == 2) {
            expect(parsed.liveViewUrl, url);
            expect(
              parsed.liveViewUrl,
              SonyPtpDecode.propertyLiveViewUrl(bytes),
            );
          } else {
            expect(parsed.liveViewUrl, isNull);
            expect(
              () => SonyPtpDecode.propertyLiveViewUrl(bytes),
              throwsUnsupportedError,
            );
          }
        }
      }
    },
  );

  test('raw convenience fields use matching device property names', () {
    const codes = [
      20494,
      20487,
      53773,
      53790,
      20496,
      20485,
      20499,
      53784,
      53833,
      53847,
    ];
    final parsed = SonyPropertyDataset.parse(
      dataset([
        for (var i = 0; i < codes.length; i++)
          record(codes[i], 4, le(0, 2), le(i + 1, 2)),
      ]),
    );
    expect([
      parsed.exposureMode,
      parsed.aperture,
      parsed.shutterSpeed,
      parsed.iso,
      parsed.exposureCompensation,
      parsed.whiteBalance,
      parsed.driveMode,
      parsed.batteryRemaining,
      parsed.remainingShotsSlot1,
      parsed.remainingShotsSlot2,
    ], List.generate(10, (i) => i + 1));
    expect(parsed.remainingShots, isNull);
    expect(SonyPropertyDataset.parse(dataset([])).aperture, isNull);
  });

  test('every truncation and trailing bytes are FormatException', () {
    final bytes = dataset([
      record(
        0xbeef,
        4,
        le(0, 2),
        le(1, 2),
        form: 1,
        tail: [...le(0, 2), ...le(10, 2), ...le(1, 2)],
      ),
      record(53880, 0xffff, [0], text('http://camera/live')),
    ]);
    for (var i = 0; i < bytes.length; i++) {
      expect(
        () => SonyPropertyDataset.parse(Uint8List.sublistView(bytes, 0, i)),
        throwsFormatException,
        reason: 'length $i',
      );
    }
    expect(
      () => SonyPropertyDataset.parse(Uint8List.fromList([...bytes, 0])),
      throwsFormatException,
    );
    final backing = Uint8List.fromList([9, ...bytes, 8]);
    expect(
      SonyPropertyDataset.parse(
        Uint8List.sublistView(backing, 1, backing.length - 1),
      ).liveViewUrl,
      'http://camera/live',
    );
  });

  test('malformed types, forms, counts, strings and URLs are rejected', () {
    final invalid = <Uint8List>[
      Uint8List.fromList(le(4097, 8)),
      Uint8List.fromList(List.filled(8, 255)),
      dataset([record(1, 0x1234, [], [])]),
      dataset([
        record(1, 2, [0], [1], form: 3),
      ]),
      dataset([
        record(1, 2, [0], [1], form: 2, tail: le(4097, 2)),
      ]),
      dataset([
        record(1, 2, [0], [1], form: 2, tail: [...le(0, 2), ...le(4097, 2)]),
      ]),
      dataset([
        record(1, 0xffff, [0], text('bad', terminated: false)),
      ]),
      dataset([
        record(53880, 0xffff, [0], [0]),
      ]),
      dataset([
        record(53880, 0xffff, [0], text('bad\nurl')),
      ]),
      dataset([record(53880, 4, le(0, 2), le(1, 2))]),
      dataset([
        for (var i = 0; i < 2; i++)
          record(53880, 0xffff, [0], text('http://camera/live')),
      ]),
      dataset([
        record(
          53880,
          0xffff,
          [0],
          text('ok'),
          form: 2,
          tail: [...le(1, 2), ...text('bad', terminated: false), ...le(0, 2)],
        ),
      ]),
    ];
    for (var i = 0; i < invalid.length; i++) {
      expect(
        () => SonyPropertyDataset.parse(invalid[i]),
        throwsFormatException,
        reason: 'case $i',
      );
    }
  });
}
