import 'dart:typed_data';

/// The live-view frame as the camera streams it: a 16-byte header (image
/// offset, image size, focus-metadata offset, focus-metadata size, all
/// uint32 little-endian), the JPEG, then the metadata block.
class SimFrames {
  SimFrames._();

  /// One AF frame: centre and extent in the camera's 640x480 space.
  static Uint8List frame(
    Uint8List jpeg, {
    int? afX,
    int? afY,
    int afW = 64,
    int afH = 48,
    bool locked = false,
    int version = 104,
  }) {
    final meta = metadata(afX: afX, afY: afY, afW: afW, afH: afH, locked: locked, version: version);
    final out = ByteData(16 + jpeg.length + meta.length);
    out
      ..setUint32(0, 16, Endian.little)
      ..setUint32(4, jpeg.length, Endian.little)
      ..setUint32(8, 16 + jpeg.length, Endian.little)
      ..setUint32(12, meta.length, Endian.little);
    final bytes = out.buffer.asUint8List()
      ..setRange(16, 16 + jpeg.length, jpeg)
      ..setRange(16 + jpeg.length, 16 + jpeg.length + meta.length, meta);
    return bytes;
  }

  /// The camera reports the coordinate space scaled by 1024 (640x480 ->
  /// 655360 x 491520), as the driver's parser documents for the alpha7R V.
  static const dx = 655360, dy = 491520;

  static Uint8List metadata({
    int? afX,
    int? afY,
    int afW = 64,
    int afH = 48,
    bool locked = false,
    int version = 104,
  }) {
    final b = BytesBuilder();
    void u8(int v) => b.addByte(v);
    void u16(int v) => b.add([v & 255, (v >> 8) & 255]);
    void i32(int v) => b.add([v & 255, (v >> 8) & 255, (v >> 16) & 255, (v >> 24) & 255]);
    void zeros(int n) => b.add(Uint8List(n));
    void section(int count, {bool empty = false}) {
      i32(empty ? 0 : dx);
      i32(empty ? 0 : dy);
      u16(count);
      zeros(6);
    }

    u16(version);
    u8(2); // coordinate type
    zeros(5);
    i32(locked ? 2 : 0); // AF lock status
    zeros(4);
    i32(0); // level status: off
    i32(0);
    i32(0);
    i32(0);
    i32(0);
    zeros(4);
    section(0, empty: true); // ranges
    final has = afX != null && afY != null;
    section(has ? 1 : 0, empty: !has);
    if (has) {
      u16(1); // frame type
      u16(locked ? 2 : 1); // status: 2 = in focus
      u8(1);
      zeros(3);
      i32(afX * 1024);
      i32(afY * 1024);
      i32(afH * 1024);
      i32(afW * 1024);
    }
    section(0, empty: true); // faces
    section(0, empty: true); // tracking
    section(0, empty: true); // arrows
    if (version >= 103) section(0, empty: true); // e-framing
    return b.takeBytes();
  }
}
