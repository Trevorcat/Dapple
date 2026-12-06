import 'dart:typed_data';

/// Raw center coordinates and extents, not JPEG pixels or top-left coordinates.
/// Each section has independent denominators; keep them with each rectangle.
class SonyFrameRect {
  const SonyFrameRect({
    required this.x,
    required this.y,
    required this.w,
    required this.h,
    required this.xDenominator,
    required this.yDenominator,
  });

  final int x, y, w, h;
  final int xDenominator, yDenominator;
}

/// Type/status are unsigned wire values, not JADX's unboxed enum ordinals.
class SonyAfFrame {
  const SonyAfFrame({
    required this.type,
    required this.status,
    required this.priority,
    required this.rect,
  });

  final int type, status, priority;
  final SonyFrameRect rect;
}

class SonyFaceFrame {
  const SonyFaceFrame({
    required this.rect,
    required this.priority,
    required this.type,
    required this.status,
    required this.selectionStatus,
  });

  final SonyFrameRect rect;
  final int priority, type, status, selectionStatus;
}

class SonyTrackingFrame {
  const SonyTrackingFrame({
    required this.rect,
    required this.type,
    required this.status,
    required this.priority,
  });

  final SonyFrameRect rect;
  final int type, status, priority;
}

/// Raw signed axes, named after Level.java's fields. Units, sign conventions,
/// and their mapping to pitch/roll are NOT confirmed on hardware. No conversion
/// or invented pitch/roll aliases are applied. Status retains the wire value
/// (2 = On), not JADX's one-based unboxed enum value (3 = On).
class SonyLevel {
  const SonyLevel({
    required this.status,
    required this.errorInformation,
    required this.xAxisDegree,
    required this.yAxisDegree,
    required this.zAxisDegree,
  });

  final int status, errorInformation;
  final int xAxisDegree, yAxisDegree, zAxisDegree;
}

class SonyEFramingFrame {
  const SonyEFramingFrame({
    required this.rect,
    required this.type,
    required this.priority,
  });

  final SonyFrameRect rect;
  final int type, priority;
}

class SonyFrameHeader {
  const SonyFrameHeader({required this.coordinateType, required this.version});

  /// Raw EnumCoordinateType value: 0 undefined, 1 Type1, 2 Type2.
  /// The physical interpretation of these types is not confirmed on hardware.
  final int coordinateType;
  final int version;
}

class SonyFrameMetadata {
  SonyFrameMetadata({
    required this.header,
    required this.afLockStatus,
    required List<SonyAfFrame> afFrames,
    required List<SonyFaceFrame> faceFrames,
    required List<SonyTrackingFrame> trackingFrames,
    required this.level,
    required List<SonyEFramingFrame> eFramingFrames,
  }) : afFrames = List.unmodifiable(afFrames),
       faceFrames = List.unmodifiable(faceFrames),
       trackingFrames = List.unmodifiable(trackingFrames),
       eFramingFrames = List.unmodifiable(eFramingFrames);

  final SonyFrameHeader header;
  final int afLockStatus;
  final List<SonyAfFrame> afFrames;
  final List<SonyFaceFrame> faceFrames;
  final List<SonyTrackingFrame> trackingFrames;
  final SonyLevel? level;

  /// Reverse wire order, as in LiveViewDataset; priorities are not sorted.
  /// The wire carries a list, so retain it rather than discard extra entries.
  final List<SonyEFramingFrame> eFramingFrames;

  /// First entry in the reversed wire list, or null when absent.
  SonyEFramingFrame? get eFraming =>
      eFramingFrames.isEmpty ? null : eFramingFrames.first;
}

class SonyLiveViewFrame {
  const SonyLiveViewFrame({required this.jpeg, required this.metadata});

  /// Owned image bytes. JPEG decoding/validation is intentionally left to UI.
  final Uint8List jpeg;
  final SonyFrameMetadata metadata;
}

class SonyFrameMetadataParser {
  SonyFrameMetadataParser._();

  static const _maxFrameSize = 8 * 1024 * 1024;
  static const _maxMetadataSize = 1024 * 1024;

  /// Parses one complete frame, including the 16-byte little-endian header.
  /// Bad lengths, counts, coordinates and trailing data throw FormatException.
  /// A zero metadata size is legal, matching SonyFrameStream.frameLength().
  static SonyLiveViewFrame parse(Uint8List frame) {
    if (frame.length < 16 || frame.length > _maxFrameSize) {
      throw const FormatException('Invalid live-view frame length');
    }
    final d = ByteData.sublistView(frame);
    final imageOffset = d.getUint32(0, Endian.little);
    final imageSize = d.getUint32(4, Endian.little);
    final metadataOffset = d.getUint32(8, Endian.little);
    final metadataSize = d.getUint32(12, Endian.little);
    final imageEnd = imageOffset + imageSize;
    final metadataEnd = metadataOffset + metadataSize;
    // Same limits and absolute offset semantics as frameLength(), plus exact
    // input length validation. Check before slicing; never leak RangeError.
    if (imageOffset < 16 ||
        imageSize == 0 ||
        imageEnd > _maxFrameSize ||
        metadataSize > _maxMetadataSize ||
        (metadataSize > 0 &&
            (metadataOffset < 16 ||
                metadataEnd > _maxFrameSize ||
                (metadataOffset < imageEnd && imageOffset < metadataEnd)))) {
      throw const FormatException('Invalid live-view segment offsets');
    }
    final end = metadataSize == 0 || imageEnd > metadataEnd
        ? imageEnd
        : metadataEnd;
    if (end != frame.length) {
      throw const FormatException('Truncated or trailing live-view data');
    }
    final metadata = metadataSize == 0
        ? SonyFrameMetadata(
            header: const SonyFrameHeader(coordinateType: 0, version: 0),
            afLockStatus: 0,
            afFrames: const [],
            faceFrames: const [],
            trackingFrames: const [],
            level: null,
            eFramingFrames: const [],
          )
        : _parseMetadata(
            Uint8List.sublistView(frame, metadataOffset, metadataEnd),
          );
    return SonyLiveViewFrame(
      jpeg: Uint8List.fromList(frame.sublist(imageOffset, imageEnd)),
      metadata: metadata,
    );
  }

  static SonyFrameMetadata _parseMetadata(Uint8List bytes) {
    // Layout evidence: LiveViewDataset.valueOf's sequential ByteBuffer reads,
    // cross-checked against Coordinate/Header/Level and frame information
    // constructors. Reserved fields are skipped, not assumed to be zero.
    // JADX fake enum fields and synthetic enum ordinals are not wire layouts.
    final r = _Reader(bytes);
    final version = r.u16();
    final coordinateType = r.u8();
    if (coordinateType > 2) {
      throw const FormatException('Unknown live-view coordinate type');
    }
    r.skip(5);
    final afLockStatus = r.nonnegative32();
    r.skip(4);
    final levelStatus = r.nonnegative32();
    final errorInformation = r.nonnegative32();
    final xAxis = r.i32(), yAxis = r.i32(), zAxis = r.i32();
    r.skip(4);
    final level = levelStatus == 2
        ? SonyLevel(
            status: levelStatus,
            errorInformation: errorInformation,
            xAxisDegree: xAxis,
            yAxisDegree: yAxis,
            zAxisDegree: zAxis,
          )
        : null;

    // Section header: int32 x/y denominators, uint16 count, reserved[6].
    // Range records (24 bytes) precede AF, even though this API omits ranges.
    var section = r.section(coordinateType, 24);
    for (var i = 0; i < section.count; i++) {
      r.skip(8); // uint16 range type + reserved[6].
      r.rect(section);
    }

    final af = <SonyAfFrame>[];
    section = r.section(coordinateType, 24);
    for (var i = 0; i < section.count; i++) {
      final type = r.u16(), status = r.u16(), priority = r.u8();
      r.skip(3);
      af.add(
        SonyAfFrame(
          type: type,
          status: status,
          priority: priority,
          rect: r.rect(section),
        ),
      );
    }

    final faces = <SonyFaceFrame>[];
    section = r.section(coordinateType, 24);
    for (var i = 0; i < section.count; i++) {
      final type = r.u16(), status = r.u16();
      final selection = r.u8(), priority = r.u8();
      r.skip(2);
      faces.add(
        SonyFaceFrame(
          type: type,
          status: status,
          selectionStatus: selection,
          priority: priority,
          rect: r.rect(section),
        ),
      );
    }

    final tracking = <SonyTrackingFrame>[];
    section = r.section(coordinateType, 24);
    for (var i = 0; i < section.count; i++) {
      final type = r.u16(), status = r.u16(), priority = r.u8();
      r.skip(3);
      tracking.add(
        SonyTrackingFrame(
          type: type,
          status: status,
          priority: priority,
          rect: r.rect(section),
        ),
      );
    }

    // Arrow records have a point only (16 bytes), not a full rectangle.
    section = r.section(coordinateType, 16);
    for (var i = 0; i < section.count; i++) {
      r.skip(8); // uint16 type/status + reserved[4].
      r.point(section);
    }

    final eFraming = <SonyEFramingFrame>[];
    // This version gate is explicit in LiveViewDataset.valueOf. Firmware 4.00
    // reports version 104 but still ends after the arrow section, so a missing
    // trailing section is legal when no bytes remain.
    if (version >= 103 && r.remaining >= 16) {
      section = r.section(coordinateType, 24);
      for (var i = 0; i < section.count; i++) {
        final type = r.u16();
        r.skip(2);
        final priority = r.u8();
        r.skip(3);
        eFraming.add(
          SonyEFramingFrame(
            type: type,
            priority: priority,
            rect: r.rect(section),
          ),
        );
      }
    }
    if (r.remaining != 0) {
      throw const FormatException('Trailing live-view metadata');
    }
    return SonyFrameMetadata(
      header: SonyFrameHeader(coordinateType: coordinateType, version: version),
      afLockStatus: afLockStatus,
      afFrames: af.reversed.toList(),
      faceFrames: faces.reversed.toList(),
      trackingFrames: tracking.reversed.toList(),
      level: level,
      eFramingFrames: eFraming.reversed.toList(),
    );
  }
}

class _Section {
  const _Section(this.dx, this.dy, this.count);
  final int dx, dy, count;
}

class _Reader {
  _Reader(Uint8List bytes) : data = ByteData.sublistView(bytes);
  final ByteData data;
  int offset = 0;
  int get remaining => data.lengthInBytes - offset;

  void require(int count) {
    if (count < 0 || count > remaining) {
      throw FormatException('Truncated live-view metadata at $offset');
    }
  }

  void skip(int count) {
    require(count);
    offset += count;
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

  int i32() {
    require(4);
    final value = data.getInt32(offset, Endian.little);
    offset += 4;
    return value;
  }

  int nonnegative32() {
    final value = i32();
    if (value < 0) {
      throw const FormatException('Negative live-view metadata field');
    }
    return value;
  }

  _Section section(int coordinateType, int recordSize) {
    final dx = i32(), dy = i32(), count = u16();
    skip(6);
    // Hardware sends empty sections with a zeroed coordinate space (α7R V
    // firmware 4.00: AF range/face/tracking/arrow/e-framing all zero when
    // unused). Denominators are only meaningful when records follow, and the
    // camera reports them scaled by 1024 (640x480 space -> 655360 x 491520).
    if (dx < 0 || dy < 0) {
      throw const FormatException('Invalid live-view coordinate space');
    }
    if (count > 0) {
      if (dx <= 0 || dy <= 0) {
        throw const FormatException('Empty live-view coordinate space');
      }
      if (coordinateType == 0) {
        throw const FormatException('Missing live-view coordinate type');
      }
    }
    // Bound the loop before allocating any records; count is uint16 on wire.
    require(count * recordSize);
    return _Section(dx, dy, count);
  }

  (int, int) point(_Section section) {
    final x = i32(), y = i32();
    if (x < 0 || y < 0 || x > section.dx || y > section.dy) {
      throw const FormatException('Live-view point outside coordinate space');
    }
    return (x, y);
  }

  SonyFrameRect rect(_Section section) {
    final (x, y) = point(section);
    // Coordinate's constructor stores the third integer as height, fourth as
    // width. AfFrameDrawer.getFrameRect confirms x/y denote the CENTER. Do not
    // validate x + w as if x were a top-left corner; border centers are legal.
    final h = i32(), w = i32();
    if (w <= 0 || h <= 0 || w > section.dx || h > section.dy) {
      throw const FormatException('Invalid live-view rectangle extent');
    }
    return SonyFrameRect(
      x: x,
      y: y,
      w: w,
      h: h,
      xDenominator: section.dx,
      yDenominator: section.dy,
    );
  }
}
