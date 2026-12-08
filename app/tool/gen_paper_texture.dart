// Generates the paper texture tiles (docs/design/ui/material.md 1.4) from the recipe of the design repository's `paper.js`:
// a cloud-like base (fractal noise), short random fibres, and a fine grain, as a tileable image. Two tiles, light and dark, drawn at
// 1x (260 px for 260 dp); colour 6 bit and alpha 7 bit so both files stay under 300 KB together.
//
//   dart run tool/gen_paper_texture.dart      (from app/; writes assets/design/paper_light.png and paper_dark.png)
//
// The recipe is reproduced, not copied pixel for pixel: SVG's feTurbulence is replaced by tileable value noise with the same octave
// frequencies, and the fibres are drawn with the same seeded generator and the same parameters, so the look is the same family but
// the pixels differ from the web prototype.
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

const int w = 260; // logical tile size
const int s = 1; // output scale (1 keeps both PNGs under 300 KB together; the tile is drawn at 1 px per dp)
const int px = w * s;

class Opt {
  Opt({required this.seed, required this.count, required this.colors, required this.cloud, required this.grain});
  final int seed, count;
  final List<(List<int>, double)> colors; // (rgb, opacity)
  final List<double> cloud; // r, g, b, alpha gain, alpha offset
  final List<double> grain; // r, g, b, alpha gain
}

final light = Opt(
  seed: 11,
  count: 1100,
  colors: [
    ([255, 255, 255], 0.85),
    ([255, 253, 246], 0.7),
    ([0x9A, 0x8A, 0x6E], 0.10),
    ([0xB8, 0xA8, 0x8A], 0.09),
  ],
  cloud: [1, 1, 0.97, 0.55, 0.12],
  grain: [0.35, 0.31, 0.25, 0.05],
);

final dark = Opt(
  seed: 23,
  count: 1100,
  colors: [
    ([255, 255, 255], 0.055),
    ([0xF3, 0xEA, 0xDA], 0.05),
    ([0, 0, 0], 0.14),
  ],
  cloud: [1, 0.97, 0.9, 0.06, 0.015],
  grain: [1, 1, 1, 0.03],
);

// premultiplied RGBA float canvas
late Float32List canvas;

void over(int x, int y, double r, double g, double b, double a) {
  if (a <= 0) return;
  final i = (y * px + x) * 4;
  final k = 1 - a;
  canvas[i] = r * a + canvas[i] * k;
  canvas[i + 1] = g * a + canvas[i + 1] * k;
  canvas[i + 2] = b * a + canvas[i + 2] * k;
  canvas[i + 3] = a + canvas[i + 3] * k;
}

// ---- tileable value noise
double hash(int x, int y, int seed) {
  var h = (x * 374761393 + y * 668265263 + seed * 2147483647) & 0x7FFFFFFF;
  h = ((h ^ (h >> 13)) * 1274126177) & 0x7FFFFFFF;
  return ((h ^ (h >> 16)) & 0xFFFF) / 65535.0;
}

double smooth(double t) => t * t * (3 - 2 * t);

double valueNoise(double u, double v, int cells, int seed) {
  // u, v in [0, 1): tile coordinates; `cells` lattice cells per tile (wraps)
  final x = u * cells, y = v * cells;
  final x0 = x.floor(), y0 = y.floor();
  final fx = smooth(x - x0), fy = smooth(y - y0);
  double at(int a, int b) => hash(a % cells, b % cells, seed);
  final top = at(x0, y0) * (1 - fx) + at(x0 + 1, y0) * fx;
  final bot = at(x0, y0 + 1) * (1 - fx) + at(x0 + 1, y0 + 1) * fx;
  return top * (1 - fy) + bot * fy;
}

/// fractalNoise with base frequency ~0.018 / px and 3 octaves: 5, 10, 20 cells per 260 px tile.
double cloudNoise(double u, double v) {
  var sum = 0.0, amp = 1.0, norm = 0.0;
  var cells = 5;
  for (var o = 0; o < 3; o++) {
    sum += valueNoise(u, v, cells, 3 + o) * amp;
    norm += amp;
    amp /= 2;
    cells *= 2;
  }
  return sum / norm;
}

// ---- fibres (same seeded generator as paper.js)
void fibres(Opt o) {
  var seed = o.seed;
  double r() {
    seed = (seed * 1664525 + 1013904223) & 0xFFFFFFFF;
    return seed / 4294967296;
  }

  for (var i = 0; i < o.count; i++) {
    final x = r() * w, y = r() * w;
    final len = 3 + r() * r() * 20, a = r() * math.pi;
    final dx = math.cos(a) * len, dy = math.sin(a) * len;
    final bend = (r() - 0.5) * len * 0.5;
    final cx = x + dx / 2 - math.sin(a) * bend, cy = y + dy / 2 + math.cos(a) * bend;
    final c = o.colors[(r() * o.colors.length).floor()];
    final sw = 0.2 + r() * r() * 0.6;
    final op = c.$2 * (0.35 + r() * 0.65);
    for (final ox in [-w, 0, w]) {
      for (final oy in [-w, 0, w]) {
        final X = x + ox, Y = y + oy;
        if (X + 40 < 0 || X - 40 > w || Y + 40 < 0 || Y - 40 > w) continue;
        stroke(X, Y, cx + ox, cy + oy, X + dx, Y + dy, sw, c.$1, op);
      }
    }
  }
}

void stroke(double x0, double y0, double cx, double cy, double x1, double y1, double sw, List<int> rgb, double op) {
  final n = (math.max((x1 - x0).abs(), (y1 - y0).abs()) * s * 3).ceil() + 2;
  final rad = math.max(sw * s / 2, 0.45);
  // a stroke thinner than a pixel is drawn as a one-pixel line with proportionally lower opacity
  final cover = math.min(1.0, sw * s);
  for (var k = 0; k <= n; k++) {
    final t = k / n, u = 1 - t;
    final X = (u * u * x0 + 2 * u * t * cx + t * t * x1) * s;
    final Y = (u * u * y0 + 2 * u * t * cy + t * t * y1) * s;
    final ix0 = (X - rad - 1).floor(), ix1 = (X + rad + 1).ceil();
    final iy0 = (Y - rad - 1).floor(), iy1 = (Y + rad + 1).ceil();
    for (var yy = iy0; yy <= iy1; yy++) {
      for (var xx = ix0; xx <= ix1; xx++) {
        if (xx < 0 || yy < 0 || xx >= px || yy >= px) continue;
        final d = math.sqrt(math.pow(xx + 0.5 - X, 2) + math.pow(yy + 0.5 - Y, 2));
        final f = (rad + 0.5 - d).clamp(0.0, 1.0);
        if (f <= 0) continue;
        // many samples overlap along the curve, so each adds only a share of the opacity
        over(xx, yy, rgb[0] / 255, rgb[1] / 255, rgb[2] / 255, op * cover * f / (rad * 2 + 1) * 1.6);
      }
    }
  }
}

Uint8List encode(Float32List c) {
  final raw = BytesBuilder();
  for (var y = 0; y < px; y++) {
    raw.addByte(0);
    for (var x = 0; x < px; x++) {
      final i = (y * px + x) * 4;
      final a = c[i + 3];
      for (var k = 0; k < 3; k++) {
        raw.addByte(a <= 0 ? 0 : (((c[i + k] / a).clamp(0.0, 1.0) * 63).round() * 255 ~/ 63)); // 6-bit colour: invisible under this alpha, halves the PNG
      }
      raw.addByte(((a.clamp(0.0, 1.0) * 127).round() * 255 ~/ 127)); // 7-bit alpha
    }
  }
  final out = BytesBuilder();
  out.add([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  void chunk(String type, List<int> data) {
    final len = ByteData(4)..setUint32(0, data.length);
    out.add(len.buffer.asUint8List());
    final body = [...type.codeUnits, ...data];
    out.add(body);
    final crc = ByteData(4)..setUint32(0, crc32(body));
    out.add(crc.buffer.asUint8List());
  }

  final ihdr = ByteData(13)
    ..setUint32(0, px)
    ..setUint32(4, px)
    ..setUint8(8, 8)
    ..setUint8(9, 6);
  chunk('IHDR', ihdr.buffer.asUint8List());
  chunk('IDAT', ZLibEncoder(level: 9).convert(raw.toBytes()));
  chunk('IEND', const []);
  return out.toBytes();
}

final List<int> _table = List.generate(256, (n) {
  var c = n;
  for (var k = 0; k < 8; k++) {
    c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
  }
  return c;
});

int crc32(List<int> bytes) {
  var c = 0xFFFFFFFF;
  for (final b in bytes) {
    c = _table[(c ^ b) & 0xFF] ^ (c >> 8);
  }
  return c ^ 0xFFFFFFFF;
}

void render(Opt o, String path) {
  canvas = Float32List(px * px * 4);
  for (var y = 0; y < px; y++) {
    for (var x = 0; x < px; x++) {
      final n = cloudNoise(x / px, y / px);
      final a = (o.cloud[3] * n - o.cloud[4]).clamp(0.0, 1.0);
      over(x, y, o.cloud[0], o.cloud[1], o.cloud[2], a);
    }
  }
  fibres(o);
  var seed = 7;
  for (var y = 0; y < px; y++) {
    for (var x = 0; x < px; x++) {
      seed = (seed * 1664525 + 1013904223) & 0xFFFFFFFF;
      final n = seed / 4294967296;
      over(x, y, o.grain[0], o.grain[1], o.grain[2], o.grain[3] * n);
    }
  }
  File(path)
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(encode(canvas));
  stdout.writeln('wrote $path');
}

void main() {
  render(light, 'assets/design/paper_light.png');
  render(dark, 'assets/design/paper_dark.png');
}
