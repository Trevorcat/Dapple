import 'dart:math' as math;
import 'dart:typed_data';

/// A tiny baseline JPEG encoder (YCbCr 4:4:4, flat quantiser, 8-bit "complete"
/// Huffman tables) and a moving test pattern with a frame counter drawn in.
/// Pure Dart so the simulator needs no image package. The Huffman tables are our
/// own (every AC symbol gets an 8-bit code), which every decoder accepts; the
/// files are larger than a camera's, which does not matter for a test picture.
class SimJpeg {
  SimJpeg._();

  static const _zigzag = <int>[
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, //
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
  ];
  static const _quant = 10;

  static final _cos = () {
    final t = List<double>.filled(64, 0);
    for (var u = 0; u < 8; u++) {
      for (var x = 0; x < 8; x++) {
        final c = u == 0 ? math.sqrt(1 / 8) : math.sqrt(2 / 8);
        t[u * 8 + x] = c * math.cos((2 * x + 1) * u * math.pi / 16);
      }
    }
    return t;
  }();

  /// [width] and [height] must be multiples of 8. [pixel] returns 0xRRGGBB.
  static Uint8List encode(int width, int height, int Function(int x, int y) pixel) {
    assert(width % 8 == 0 && height % 8 == 0);
    final planes = List.generate(3, (_) => Float64List(width * height));
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final p = pixel(x, y);
        final r = (p >> 16) & 255, g = (p >> 8) & 255, b = p & 255;
        final i = y * width + x;
        planes[0][i] = 0.299 * r + 0.587 * g + 0.114 * b - 128;
        planes[1][i] = -0.168736 * r - 0.331264 * g + 0.5 * b;
        planes[2][i] = 0.5 * r - 0.418688 * g - 0.081312 * b;
      }
    }
    final out = BytesBuilder(copy: false);
    void marker(int m, [List<int> payload = const []]) {
      out.add([0xff, m]);
      if (m != 0xd8 && m != 0xd9) {
        final n = payload.length + 2;
        out.add([n >> 8, n & 255, ...payload]);
      }
    }

    marker(0xd8);
    marker(0xdb, [0, for (var i = 0; i < 64; i++) _quant]);
    marker(0xc0, [8, height >> 8, height & 255, width >> 8, width & 255, 3, 1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0]);
    // DC: 12 symbols of 4 bits. AC: 255 symbols of 8 bits (all but 0xff).
    marker(0xc4, [0x00, 0, 0, 0, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, for (var i = 0; i < 12; i++) i]);
    marker(0xc4, [0x10, 0, 0, 0, 0, 0, 0, 0, 255, 0, 0, 0, 0, 0, 0, 0, 0, for (var i = 0; i < 255; i++) i]);
    marker(0xda, [3, 1, 0x00, 2, 0x00, 3, 0x00, 0, 63, 0]);

    var bits = 0, nbits = 0;
    void put(int value, int length) {
      bits = (bits << length) | (value & ((1 << length) - 1));
      nbits += length;
      while (nbits >= 8) {
        final byte = (bits >> (nbits - 8)) & 255;
        out.addByte(byte);
        if (byte == 0xff) out.addByte(0);
        nbits -= 8;
      }
      bits &= (1 << nbits) - 1;
    }

    int category(int v) {
      var a = v.abs(), c = 0;
      while (a != 0) {
        c++;
        a >>= 1;
      }
      return c;
    }

    void putValue(int v, int c) => put(v < 0 ? v + (1 << c) - 1 : v, c);

    final prevDc = [0, 0, 0];
    final block = Float64List(64), tmp = Float64List(64);
    final q = List<int>.filled(64, 0);
    for (var by = 0; by < height; by += 8) {
      for (var bx = 0; bx < width; bx += 8) {
        for (var c = 0; c < 3; c++) {
          final plane = planes[c];
          for (var y = 0; y < 8; y++) {
            for (var x = 0; x < 8; x++) {
              block[y * 8 + x] = plane[(by + y) * width + bx + x];
            }
          }
          for (var y = 0; y < 8; y++) {
            for (var u = 0; u < 8; u++) {
              var s = 0.0;
              for (var x = 0; x < 8; x++) {
                s += block[y * 8 + x] * _cos[u * 8 + x];
              }
              tmp[y * 8 + u] = s;
            }
          }
          for (var u = 0; u < 8; u++) {
            for (var v = 0; v < 8; v++) {
              var s = 0.0;
              for (var y = 0; y < 8; y++) {
                s += tmp[y * 8 + u] * _cos[v * 8 + y];
              }
              q[v * 8 + u] = (s / _quant).round();
            }
          }
          final diff = q[0] - prevDc[c];
          prevDc[c] = q[0];
          final dc = category(diff);
          put(dc, 4);
          if (dc > 0) putValue(diff, dc);
          var run = 0;
          for (var k = 1; k < 64; k++) {
            final v = q[_zigzag[k]];
            if (v == 0) {
              run++;
              continue;
            }
            while (run > 15) {
              put(0xf0, 8);
              run -= 16;
            }
            final s = category(v);
            put((run << 4) | s, 8);
            putValue(v, s);
            run = 0;
          }
          if (run > 0) put(0x00, 8);
        }
      }
    }
    if (nbits > 0) put(0x7f, 8 - nbits);
    marker(0xd9);
    return out.takeBytes();
  }

  // 3x5 digit font, one row per int (3 bits).
  static const _font = <List<int>>[
    [7, 5, 5, 5, 7], [2, 6, 2, 2, 7], [7, 1, 7, 4, 7], [7, 1, 7, 1, 7], [5, 5, 7, 1, 1],
    [7, 4, 7, 1, 7], [7, 4, 7, 5, 7], [7, 1, 1, 1, 1], [7, 5, 7, 5, 7], [7, 5, 7, 1, 7],
  ];

  /// The test picture: gradient background that scrolls, colour bars, a square
  /// moving along the bottom and [frame] printed large in the top-left corner.
  static Uint8List testFrame(int frame, {int width = 320, int height = 240}) {
    final digits = frame.toString().padLeft(6, '0');
    const scale = 4, gx = 8, gy = 8;
    final squareX = (frame * 6) % (width - 24);
    return encode(width, height, (x, y) {
      final dy = y - gy, dx = x - gx;
      if (dy >= 0 && dy < 5 * scale && dx >= 0 && dx < digits.length * 4 * scale) {
        final ch = dx ~/ (4 * scale), col = (dx % (4 * scale)) ~/ scale;
        if (col < 3 && (_font[digits.codeUnitAt(ch) - 48][dy ~/ scale] >> (2 - col)) & 1 == 1) {
          return 0xffffff;
        }
        return 0x101010;
      }
      if (y >= height - 40 && y < height - 16 && x >= squareX && x < squareX + 24) return 0xffd000;
      if (y >= 40 && y < 72) {
        const bars = [0xffffff, 0xffff00, 0x00ffff, 0x00ff00, 0xff00ff, 0xff0000, 0x0000ff, 0x000000];
        return bars[(x * 8) ~/ width];
      }
      final g = ((x + frame * 3) * 255 ~/ width) & 255;
      return (g << 16) | ((255 - g) << 8) | (y * 255 ~/ height);
    });
  }
}
