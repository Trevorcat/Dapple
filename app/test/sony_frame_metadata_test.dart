import 'dart:typed_data';

import 'package:dapple/camera/vendors/sony/ptp/sony_frame_metadata.dart';
import 'package:flutter_test/flutter_test.dart';

// Synthetic wire data only. Integers in rect records are x, y, height, width.
class _Bytes {
  final values = <int>[];
  void u8(int n) => values.add(n);
  void zeros(int n) => values.addAll(List.filled(n, 0));
  void u16(int n) => values.addAll([n & 255, (n >> 8) & 255]);
  void i32(int n) => values.addAll([
    n & 255,
    (n >> 8) & 255,
    (n >> 16) & 255,
    (n >> 24) & 255,
  ]);
}

List<int> _record({
  int type = 3,
  int status = 2,
  int priority = 7,
  bool face = false,
  int x = 400,
  int y = 300,
  int h = 60,
  int w = 100,
}) {
  final b = _Bytes()
    ..u16(type)
    ..u16(status);
  if (face) b.u8(2); // Selection precedes priority in face records.
  b
    ..u8(priority)
    ..zeros(face ? 2 : 3)
    ..i32(x)
    ..i32(y)
    ..i32(h)
    ..i32(w);
  return b.values;
}

List<int> _section(List<List<int>> records, {int dx = 1000}) {
  final b = _Bytes()
    ..i32(dx)
    ..i32(800)
    ..u16(records.length)
    ..zeros(6);
  for (final record in records) {
    b.values.addAll(record);
  }
  return b.values;
}

Uint8List _metadata({
  int version = 103,
  int coordinateType = 2,
  int levelStatus = 0,
  List<List<int>> af = const [],
  List<List<int>> faces = const [],
  List<List<int>> tracking = const [],
  List<List<int>> ranges = const [],
  List<List<int>> arrows = const [],
  List<List<int>> eframing = const [],
  int afDx = 1000,
  int faceDx = 1000,
}) {
  final b = _Bytes()
    ..u16(version)
    ..u8(coordinateType)
    ..zeros(5)
    ..i32(6)
    ..zeros(4) // AF lock is separate from per-frame status.
    ..i32(levelStatus)
    ..i32(0)
    ..i32(-12)
    ..i32(34)
    ..i32(-56)
    ..zeros(4);
  b.values.addAll(_section(ranges));
  b.values.addAll(_section(af, dx: afDx));
  b.values.addAll(_section(faces, dx: faceDx));
  b.values.addAll(_section(tracking));
  b.values.addAll(_section(arrows));
  if (version >= 103) b.values.addAll(_section(eframing));
  return Uint8List.fromList(b.values);
}

Uint8List _frame(Uint8List metadata, {bool metadataFirst = false}) {
  const image = [0x12, 0x34, 0x56]; // Deliberately not a real JPEG.
  final imageOffset = metadataFirst ? 20 + metadata.length : 20;
  final metadataOffset = metadataFirst ? 18 : imageOffset + image.length + 2;
  final length = metadataFirst
      ? imageOffset + image.length
      : metadataOffset + metadata.length;
  final bytes = Uint8List(length);
  final d = ByteData.sublistView(bytes);
  d.setUint32(0, imageOffset, Endian.little);
  d.setUint32(4, image.length, Endian.little);
  d.setUint32(8, metadataOffset, Endian.little);
  d.setUint32(12, metadata.length, Endian.little);
  bytes.setRange(imageOffset, imageOffset + image.length, image);
  bytes.setRange(metadataOffset, metadataOffset + metadata.length, metadata);
  return bytes;
}

Uint8List _set32(Uint8List bytes, int offset, int value) {
  final copy = Uint8List.fromList(bytes);
  ByteData.sublistView(copy).setUint32(offset, value, Endian.little);
  return copy;
}

void main() {
  test('extracts image by absolute offsets in either segment order', () {
    for (final first in [false, true]) {
      final parsed = SonyFrameMetadataParser.parse(
        _frame(_metadata(), metadataFirst: first),
      );
      expect(parsed.jpeg, [0x12, 0x34, 0x56]);
      expect(parsed.metadata.header.version, 103);
      expect(parsed.metadata.header.coordinateType, 2);
      expect(parsed.metadata.afLockStatus, 6);
      expect(parsed.metadata.faceFrames, isEmpty);
      expect(parsed.metadata.trackingFrames, isEmpty);
      expect(parsed.metadata.level, isNull);
      expect(parsed.metadata.eFraming, isNull);
    }
  });

  test('zero metadata size yields empty metadata', () {
    final bytes = Uint8List(19);
    final d = ByteData.sublistView(bytes);
    d.setUint32(0, 16, Endian.little);
    d.setUint32(4, 3, Endian.little);
    final parsed = SonyFrameMetadataParser.parse(bytes);
    expect(parsed.jpeg.length, 3);
    expect(parsed.metadata.header.coordinateType, 0);
    expect(parsed.metadata.afFrames, isEmpty);
  });

  test(
    'single AF retains raw wire type status priority and center coordinates',
    () {
      final m = SonyFrameMetadataParser.parse(
        _frame(_metadata(af: [_record()])),
      ).metadata;
      final af = m.afFrames.single;
      expect([af.type, af.status, af.priority], [3, 2, 7]);
      expect([af.rect.x, af.rect.y, af.rect.w, af.rect.h], [400, 300, 100, 60]);
      expect([af.rect.xDenominator, af.rect.yDenominator], [1000, 800]);
      expect(() => m.afFrames.clear(), throwsUnsupportedError);
    },
  );

  test('multiple AF reverse wire order without sorting priorities', () {
    final m = SonyFrameMetadataParser.parse(
      _frame(
        _metadata(
          af: [
            _record(type: 1, status: 0, priority: 255),
            _record(type: 16, status: 7, priority: 1),
            _record(type: 65535, status: 65535, priority: 8),
          ],
        ),
      ),
    ).metadata;
    expect(m.afFrames.map((a) => a.type), [65535, 16, 1]);
    expect(m.afFrames.map((a) => a.status), [65535, 7, 0]);
    expect(m.afFrames.map((a) => a.priority), [8, 1, 255]);
  });

  test('face and tracking retain their distinct layouts and denominators', () {
    final m = SonyFrameMetadataParser.parse(
      _frame(
        _metadata(
          af: [_record()],
          afDx: 1500,
          faces: [
            _record(face: true, priority: 9),
            _record(face: true, priority: 4),
          ],
          tracking: [_record(type: 5, status: 3, priority: 11)],
          faceDx: 2000,
        ),
      ),
    ).metadata;
    expect(m.faceFrames.map((f) => f.priority), [4, 9]);
    expect(m.faceFrames.first.selectionStatus, 2);
    expect(m.faceFrames.first.rect.xDenominator, 2000);
    expect(m.afFrames.single.rect.xDenominator, 1500);
    expect(m.trackingFrames.single.type, 5);
    expect(m.trackingFrames.single.status, 3);
    expect(m.trackingFrames.single.priority, 11);
    expect(m.trackingFrames.single.rect.w, 100);
  });

  test('level exposes signed raw axes only when wire status is on', () {
    for (final status in [0, 1, 2]) {
      final m = SonyFrameMetadataParser.parse(
        _frame(_metadata(levelStatus: status)),
      ).metadata;
      if (status != 2) {
        expect(m.level, isNull);
      } else {
        final l = m.level!;
        expect(
          [
            l.status,
            l.errorInformation,
            l.xAxisDegree,
            l.yAxisDegree,
            l.zAxisDegree,
          ],
          [2, 0, -12, 34, -56],
        );
      }
    }
  });

  test(
    'version 102 omits e-framing; version 103 preserves all e-framing entries',
    () {
      expect(
        SonyFrameMetadataParser.parse(_frame(_metadata(version: 102)))
            .metadata
            .eFraming,
        isNull,
      );
      final m = SonyFrameMetadataParser.parse(
        _frame(
          _metadata(
            eframing: [
              _record(type: 1, status: 0, priority: 3),
              _record(type: 0, status: 0, priority: 8),
            ],
          ),
        ),
      ).metadata;
      expect(m.eFramingFrames.map((f) => f.type), [0, 1]);
      expect(m.eFraming!.priority, 8);
      expect(m.eFraming!.rect.h, 60);
    },
  );

  test('range and arrow sections are consumed and validated', () {
    final range = _Bytes()
      ..u16(1)
      ..zeros(6)
      ..i32(100)
      ..i32(200)
      ..i32(30)
      ..i32(40);
    final arrow = _Bytes()
      ..u16(1)
      ..u16(3)
      ..zeros(4)
      ..i32(500)
      ..i32(400);
    final m = SonyFrameMetadataParser.parse(
      _frame(
        _metadata(
          ranges: [range.values],
          arrows: [arrow.values],
          af: [_record()],
        ),
      ),
    ).metadata;
    expect(m.afFrames.single.rect.x, 400);
    final badArrow = _set32(Uint8List.fromList(arrow.values), 8, 1001);
    expect(
      () =>
          SonyFrameMetadataParser.parse(_frame(_metadata(arrows: [badArrow]))),
      throwsFormatException,
    );
  });

  test('every truncated prefix is rejected with FormatException', () {
    final bytes = _frame(
      _metadata(
        af: [_record()],
        faces: [_record(face: true)],
        tracking: [_record()],
        eframing: [_record()],
      ),
    );
    for (var n = 0; n < bytes.length; n++) {
      expect(
        () => SonyFrameMetadataParser.parse(Uint8List.sublistView(bytes, 0, n)),
        throwsFormatException,
        reason: 'prefix $n',
      );
    }
  });

  test('rejects invalid outer offsets lengths overlap missing image and trailing bytes', () {
    final bytes = _frame(_metadata());
    for (final pair in [
      [0, 15],
      [0, 0xffffffff],
      [4, 0],
      [4, 8 * 1024 * 1024 + 1],
      [8, 0],
      [8, 20],
      [8, 0xffffffff],
      [12, 1024 * 1024 + 1],
      [12, 0xffffffff],
      [12, 1],
    ]) {
      expect(
        () => SonyFrameMetadataParser.parse(_set32(bytes, pair[0], pair[1])),
        throwsFormatException,
        reason: '$pair',
      );
    }
    expect(
      () => SonyFrameMetadataParser.parse(Uint8List.fromList([...bytes, 0])),
      throwsFormatException,
    );
  });

  test(
    'declared metadata boundary prevents reading padding or image as metadata',
    () {
      final bytes = _frame(_metadata(), metadataFirst: true);
      expect(
        () => SonyFrameMetadataParser.parse(
          _set32(bytes, 12, _metadata().length - 1),
        ),
        throwsFormatException,
      );
    },
  );

  test('rejects negative denominators, counted sections without space and trailing metadata', () {
    final valid = _metadata(af: [_record()]);
    // Section headers: 40 range (empty), 56 AF (16-byte header + one 24-byte
    // record), 96 face, 112 tracking, 128 arrows, 144 e-framing.
    for (final offset in [40, 56, 96, 112, 128, 144]) {
      for (final field in [offset, offset + 4]) {
        // 0xffffffff reads as the signed denominator -1.
        expect(
          () => SonyFrameMetadataParser.parse(
            _frame(_set32(valid, field, 0xffffffff)),
          ),
          throwsFormatException,
        );
      }
    }
    // A zeroed coordinate space is only legal when the section has no records.
    final afSpace = Uint8List.fromList(valid);
    ByteData.sublistView(afSpace).setUint32(56, 0, Endian.little);
    expect(
      () => SonyFrameMetadataParser.parse(_frame(afSpace)),
      throwsFormatException,
    );
    expect(
      () => SonyFrameMetadataParser.parse(
        _frame(Uint8List.fromList([...valid, 0])),
      ),
      throwsFormatException,
    );
  });

  test('every truncated metadata prefix fails instead of over-reading', () {
    final metadata = _metadata(
      af: [_record()],
      faces: [_record(face: true)],
      tracking: [_record()],
      eframing: [_record()],
    );
    // Complete section boundaries: after the five base sections (192) and
    // after e-framing (232). Every other prefix is truncated mid-section.
    const completable = {192, 232};
    for (var n = 1; n < metadata.length; n++) {
      final bytes = _frame(Uint8List.sublistView(metadata, 0, n));
      if (completable.contains(n)) {
        expect(
          SonyFrameMetadataParser.parse(bytes).jpeg,
          isNotEmpty,
          reason: 'complete prefix $n',
        );
        continue;
      }
      expect(
        () => SonyFrameMetadataParser.parse(bytes),
        throwsFormatException,
        reason: 'metadata prefix $n',
      );
    }
  });

  test('reserved bytes are not interpreted as fields', () {
    final metadata = _metadata(af: [_record()]);
    metadata.fillRange(3, 8, 255);
    metadata.fillRange(12, 16, 255);
    metadata.fillRange(36, 40, 255);
    // AF starts at 56: section reserved[6], then record reserved[3].
    metadata.fillRange(66, 72, 255);
    metadata.fillRange(77, 80, 255);
    final m = SonyFrameMetadataParser.parse(_frame(metadata)).metadata;
    expect(m.afFrames.single.priority, 7);
    expect(m.afFrames.single.rect.w, 100);
  });

  test('rejects negative out-of-space centers and invalid rectangle extents in every section', () {
    for (final record in [
      _record(x: -1),
      _record(y: -1),
      _record(x: 1001),
      _record(y: 801),
      _record(w: 0),
      _record(h: 0),
      _record(w: -1),
      _record(h: -1),
      _record(w: 1001),
      _record(h: 801),
    ]) {
      for (final metadata in [
        _metadata(af: [record]),
        _metadata(faces: [record]),
        _metadata(tracking: [record]),
        _metadata(eframing: [record]),
        _metadata(ranges: [record]),
      ]) {
        expect(
          () => SonyFrameMetadataParser.parse(_frame(metadata)),
          throwsFormatException,
        );
      }
    }
  });

  test(
    'coordinate type must be known and populated frames need a defined space',
    () {
      for (final type in [3, 255]) {
        expect(
          () => SonyFrameMetadataParser.parse(
            _frame(_metadata(coordinateType: type)),
          ),
          throwsFormatException,
        );
      }
      expect(
        () => SonyFrameMetadataParser.parse(
          _frame(_metadata(coordinateType: 0, af: [_record()])),
        ),
        throwsFormatException,
      );
      for (final type in [1, 2]) {
        // Coordinates are centers: a border center is legal, not a top-left corner.
        final m = SonyFrameMetadataParser.parse(
          _frame(
            _metadata(coordinateType: type, af: [_record(x: 1000, y: 800)]),
          ),
        ).metadata;
        expect(m.afFrames.single.rect.x, 1000);
      }    },
  );

  test('negative AF lock or level status and error are malformed', () {
    for (final offset in [8, 16, 20]) {
      expect(
        () => SonyFrameMetadataParser.parse(
          _frame(_set32(_metadata(), offset, 0xffffffff)),
        ),
        throwsFormatException,
      );
    }
  });

  test(
    'parsing a subview respects its byte offset and owns returned image',
    () {
      final bytes = _frame(_metadata(af: [_record()]));
      final wrapped = Uint8List.fromList([9, 9, ...bytes, 9]);
      final parsed = SonyFrameMetadataParser.parse(
        Uint8List.sublistView(wrapped, 2, 2 + bytes.length),
      );
      wrapped.fillRange(0, wrapped.length, 0);
      expect(parsed.jpeg, [0x12, 0x34, 0x56]);
      expect(parsed.metadata.afFrames.single.rect.w, 100);
    },
  );

  // α7R V firmware 4.00 sends empty sections with an all-zero coordinate space
  // and scales denominators by 1024 (a 640x480 space arrives as 655360x491520).
  test('parses hardware layout with zeroed empty sections and scaled spaces', () {
    const scale = 1024;
    final b = _Bytes()
      ..u16(104) // version
      ..u8(2) // coordinate type
      ..zeros(5)
      ..i32(1) // AF lock
      ..zeros(4)
      ..i32(2) // level status on
      ..i32(0) // level error
      ..i32(0)
      ..i32(0)
      ..i32(0x7fff) // raw axes sentinel
      ..zeros(4)
      // AF range: unused, zeroed space.
      ..i32(0)
      ..i32(0)
      ..u16(0)
      ..zeros(6)
      // AF: one frame in a 640x480 space scaled by 1024.
      ..i32(640 * scale)
      ..i32(480 * scale)
      ..u16(1)
      ..zeros(6)
      ..u16(1) // type
      ..u16(0) // status
      ..u8(0) // priority
      ..zeros(3)
      ..i32(315 * scale)
      ..i32(270 * scale)
      ..i32(60 * scale)
      ..i32(68 * scale);
    // Face, tracking, arrow and e-framing: empty zeroed sections.
    for (var i = 0; i < 4; i++) {
      b
        ..i32(0)
        ..i32(0)
        ..u16(0)
        ..zeros(6);
    }
    final parsed = SonyFrameMetadataParser.parse(
      _frame(Uint8List.fromList(b.values)),
    ).metadata;
    expect(parsed.header.version, 104);
    expect(parsed.afLockStatus, 1);
    expect(parsed.level, isNotNull);
    final af = parsed.afFrames.single;
    expect([af.type, af.status], [1, 0]);
    expect([af.rect.x, af.rect.y, af.rect.w, af.rect.h], [
      315 * scale,
      270 * scale,
      68 * scale,
      60 * scale,
    ]);
    expect([af.rect.xDenominator, af.rect.yDenominator], [
      640 * scale,
      480 * scale,
    ]);
    expect(parsed.faceFrames, isEmpty);
    expect(parsed.trackingFrames, isEmpty);
    expect(parsed.eFramingFrames, isEmpty);
  });
}
