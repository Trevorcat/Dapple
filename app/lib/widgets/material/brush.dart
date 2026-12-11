// The brush stroke of motion (docs/design/ui/motion.md 2; MAT-07): an indicator crossing cells and a knob gliding to a new value
// follow `BrushCurve` (slow start, fast middle, blunt end), and the indicator leaves a short, soft dry-brush trail attached to its trailing edge. Dragging is never
// animated: it follows the finger 1:1. Reduce motion: the state switches at once.
import 'dart:math' as math;
import 'package:flutter/material.dart';

import '../../theme/tokens.dart';
import 'ceramic.dart';

/// A value that jumps (while dragging) or glides along the brush curve (on a reset or a category change, 0.46 s).
class BrushGlide extends ChangeNotifier {
  BrushGlide(TickerProvider vsync, {double value = 0, this.duration = MatMotion.knob}) : _value = value, _from = value, _to = value {
    _c = AnimationController(vsync: vsync, duration: duration)..addListener(_tick);
  }
  late final AnimationController _c;
  final Duration duration;
  double _value, _from, _to;

  double get value => _value;
  bool get isGliding => _c.isAnimating;

  void _tick() {
    _value = _from + (_to - _from) * MatMotion.brush.transform(_c.value);
    notifyListeners();
  }

  /// Sets the value now (finger on the control).
  void jump(double v) {
    _c.stop();
    _from = _to = _value = v;
    notifyListeners();
  }

  /// Glides from where it is to [v]; with [reduceMotion] it jumps.
  void glideTo(double v, {bool reduceMotion = false}) {
    if (v == _to && !_c.isAnimating) return;
    if (reduceMotion) return jump(v);
    _from = _value;
    _to = v;
    _c.forward(from: 0);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }
}

/// The dry hairs of the trail, from a fixed seed (7), built once. Coordinates: u along the trail (0 tail .. 1 head), y across
/// (0..60, only the central band), dry = the hair's dryness threshold, slope = a tiny tilt over its length.
class _Hairs {
  static final List<({double u0, double u1, double y, double h, double a, double dry, double slope})> list = _build();

  static List<({double u0, double u1, double y, double h, double a, double dry, double slope})> _build() {
    var s = 7;
    double r() {
      s = (s * 1664525 + 1013904223) & 0xFFFFFFFF;
      return s / 4294967296;
    }

    final out = <({double u0, double u1, double y, double h, double a, double dry, double slope})>[];
    for (var y = 12.0; y <= 48; y += 1.5) {
      final g = math.exp(-0.5 * math.pow((y - 30) / (0.22 * 60), 2));
      var x = -r() * 40;
      while (x < 200) {
        final len = 25 + math.sqrt(r()) * 95; // long, broken hairs
        final gap = 3 + r() * r() * 40;
        if (r() < g * 0.8) {
          out.add((
            u0: math.max(0.0, x) / 200,
            u1: math.min(200.0, x + len) / 200,
            y: y + (r() - 0.5) * 0.8,
            h: 0.4 + r() * 0.5,
            a: (0.35 + r() * 0.65) * g,
            dry: r(),
            slope: (r() - 0.5) * 0.3,
          ));
        }
        x += len + gap;
      }
    }
    return out.where((h) => h.u1 > h.u0).toList(growable: false);
  }
}

/// Where the trail of one move is at a given time, in cell units along the track (docs/design/ui/motion.md, 飞白).
/// The head is the block's trailing edge now; the tail is where that edge was [MatMotion.trailLagMs] earlier, so the trail is long
/// while the block is fast and shrinks to nothing as it settles; after the move the tail catches up over [MatMotion.trailDryMs].
class TrailFrame {
  const TrailFrame(this.head, this.tail, this.opacity, this.dry);

  /// Block position (in cells) of the trailing edge now / lagged; [opacity] 0..trailPeakOpacity; [dry] 0..1 after the move ended.
  final double head, tail, opacity, dry;
  double get length => (head - tail).abs();

  static final double _peakSlope = () {
    var m = 0.0;
    for (var i = 0; i <= 400; i++) {
      m = math.max(m, _slope(i / 400));
    }
    return m;
  }();

  static double _slope(double p) {
    const h = 0.005;
    final a = math.max(0.0, p - h), b = math.min(1.0, p + h);
    return ((MatMotion.brush.transform(b) - MatMotion.brush.transform(a)) / (b - a)).abs();
  }

  static TrailFrame at(double elapsedMs, double durMs, double from, double to) {
    double pos(double p) => from + (to - from) * MatMotion.brush.transform(p.clamp(0.0, 1.0));
    final p = (elapsedMs / durMs).clamp(0.0, 1.0);
    const lag = MatMotion.trailLagMs, dry = MatMotion.trailDryMs;
    final head = pos(p);
    double tailP, dryT = 0;
    if (elapsedMs <= durMs) {
      tailP = math.max(0.0, elapsedMs - lag) / durMs;
    } else {
      dryT = ((elapsedMs - durMs) / dry).clamp(0.0, 1.0);
      final lagged = (durMs - lag) / durMs;
      tailP = lagged + (1 - lagged) * Curves.easeOut.transform(dryT);
    }
    final speed = (_slope(p) / _peakSlope).clamp(0.0, 1.0);
    final op = MatMotion.trailPeakOpacity * math.sqrt(speed) * (1 - dryT);
    return TrailFrame(head, pos(tailP), op, dryT);
  }
}

/// Paints the dry-brush trail of one move, in the track's own coordinates: [head] / [tail] are positions along the track (px) of
/// the block's trailing edge now and a moment ago; the hairs live in the central band across [crossStart] .. + [crossSize] only
/// and fade in smoothly from the tail to the head (which runs [overlap] under the block). Colour = the raised-ceramic gradient.
class DryBrushTrail extends CustomPainter {
  DryBrushTrail({
    required this.head,
    required this.tail,
    required this.opacity,
    required this.dry,
    required this.crossStart,
    required this.crossSize,
    required this.top,
    required this.bottom,
    this.vertical = false,
  });
  final double head, tail, opacity, dry, crossStart, crossSize;
  final bool vertical;
  final Color top, bottom;
  static const overlap = 4.0;
  final Paint _p = Paint()..strokeCap = StrokeCap.round;

  /// The drawn length of the trail in px (0 at the start and at rest).
  double get length => (head - tail).abs();

  @override
  void paint(Canvas canvas, Size box) {
    if (opacity <= 0.002 || length < 0.5) return;
    if (vertical) {
      canvas.save();
      canvas.translate(box.width, 0);
      canvas.rotate(math.pi / 2);
    }
    final dir = head >= tail ? 1.0 : -1.0;
    final end = head + dir * overlap;
    final cut = 0.5 + 0.5 * dry;
    final sy = crossSize * 0.8 / 36; // the band of 36 units (12..48) spans 80 % of the cross size
    final y0 = crossStart + crossSize * 0.1 - 12 * sy;
    for (final h in _Hairs.list) {
      final u0 = math.max(h.u0, h.dry * cut * 0.8);
      if (u0 >= h.u1) continue;
      final mid = (u0 + h.u1) / 2;
      final k = mid * mid * (3 - 2 * mid); // smoothstep: faint at the tail, full under the block
      final alpha = opacity * h.a * k;
      if (alpha < 0.004) continue;
      _p
        ..strokeWidth = math.max(0.5, h.h * sy)
        ..color = Color.lerp(top, bottom, (h.y / 60).clamp(0, 1))!.withValues(alpha: alpha);
      final y = y0 + h.y * sy;
      final dy = h.slope * sy;
      canvas.drawLine(Offset(tail + (end - tail) * u0, y - dy), Offset(tail + (end - tail) * h.u1, y + dy), _p);
    }
    if (vertical) canvas.restore();
  }

  @override
  bool shouldRepaint(DryBrushTrail old) =>
      old.head != head || old.tail != tail || old.opacity != opacity || old.dry != dry || old.vertical != vertical || old.crossStart != crossStart;
}

/// The sliding raised block under a row of [count] equal cells, with its dry-brush trail. Fill the track with it (a
/// `Positioned.fill` in a Stack under the labels). It moves 370 ms + 60 ms per cell crossed along the brush curve.
class BrushIndicator extends StatefulWidget {
  const BrushIndicator({super.key, required this.count, required this.index, required this.radius, this.inset = 3, this.gap = 0, this.vertical = false});
  final int count, index;

  /// The cells are stacked top to bottom (a vertical dock): the block slides down/up instead of left/right.
  final bool vertical;

  /// Corner radius of the raised block (the inner radius, concentric with the track).
  final double radius;

  /// Gap between the block and the track edge (the concentric gap, 3 for a segment, 5 for the dock) and between neighbours.
  final double inset, gap;

  @override
  State<BrushIndicator> createState() => _BrushIndicatorState();
}

class _BrushIndicatorState extends State<BrushIndicator> with SingleTickerProviderStateMixin {
  // One controller runs the move and then the short dry-out of the trail: its value 0..1 spans dur + trailDryMs.
  late final AnimationController _c = AnimationController(vsync: this);
  double _from = 0, _to = 0, _durMs = 1;

  @override
  void initState() {
    super.initState();
    _from = _to = widget.index.toDouble();
    _c.value = 1;
  }

  double get _elapsedMs => _c.value * (_durMs + MatMotion.trailDryMs);
  double get _pos => _from + (_to - _from) * MatMotion.brush.transform((_elapsedMs / _durMs).clamp(0.0, 1.0));

  @override
  void didUpdateWidget(BrushIndicator old) {
    super.didUpdateWidget(old);
    if (old.index == widget.index) return;
    final reduce = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final now = _pos;
    final crossed = (widget.index - old.index).abs();
    _from = now;
    _to = widget.index.toDouble();
    if (reduce) {
      _from = _to;
      _c.value = 1;
      return;
    }
    final dur = MatMotion.indicator(crossed);
    _durMs = dur.inMicroseconds / 1000;
    _c.duration = Duration(microseconds: dur.inMicroseconds + (MatMotion.trailDryMs * 1000).round());
    _c.forward(from: 0);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final look = CeramicLook.raised(c);
    return LayoutBuilder(builder: (context, cons) {
      final v = widget.vertical;
      final cell = ((v ? cons.maxHeight : cons.maxWidth) - 2 * widget.inset) / widget.count;
      final cross = (v ? cons.maxWidth : cons.maxHeight) - 2 * widget.inset;
      return AnimatedBuilder(
        animation: _c,
        builder: (context, _) {
          final pos = _pos;
          Widget? trail;
          if (_c.isAnimating && !c.highContrast) {
            final f = TrailFrame.at(_elapsedMs, _durMs, _from, _to);
            final right = _to >= _from;
            // the trailing edge of the block: its left (top) edge when moving right (down), else its right (bottom) edge
            double edge(double cells) => widget.inset + cells * cell + widget.gap / 2 + (right ? 0 : cell - widget.gap);
            trail = Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(
                  painter: DryBrushTrail(
                    head: edge(f.head),
                    tail: edge(f.tail),
                    opacity: f.opacity,
                    dry: f.dry,
                    crossStart: widget.inset,
                    crossSize: cross,
                    top: look.colors.first,
                    bottom: look.colors.last,
                    vertical: v,
                  ),
                ),
              ),
            );
          }
          return Stack(clipBehavior: Clip.none, children: [
            ?trail,
            Positioned(
              left: v ? widget.inset : widget.inset + pos * cell + widget.gap / 2,
              width: v ? cross : cell - widget.gap,
              top: v ? widget.inset + pos * cell + widget.gap / 2 : widget.inset,
              height: v ? cell - widget.gap : cross,
              child: IgnorePointer(child: CeramicRaised(radius: widget.radius)),
            ),
          ]);
        },
      );
    });
  }
}

/// Carries a control's shown value to the copy that replaces it. The editor builds a new pad and strength bar when the category
/// changes; the prototype keeps one pad whose handle glides to the new category's value (0.46 s, brush curve). The new copy opens a
/// slot, starts where the old one stood and glides to its own value; if the old one turns out to be still on screen (a second pad,
/// not a replacement) it jumps to its own value after the frame instead.
class GlideSlot {
  GlideSlot._(this.values, this.prior, this.start);
  final List<double> Function() values;
  final GlideSlot? prior;

  /// Where the control that this one replaces was standing when it was built (null: nothing to carry).
  final List<double>? start;
  bool _gone = false;

  static final Map<String, GlideSlot> _open = {};

  static GlideSlot open(String name, List<double> Function() values) {
    final prior = _open[name];
    final s = GlideSlot._(values, prior, prior == null || prior._gone ? null : prior.values());
    _open[name] = s;
    return s;
  }

  /// True when the control this one replaced is gone after the first frame (a replacement, so the glide stands).
  bool get replaced => prior != null && prior!._gone;

  void close(String name) {
    _gone = true;
    if (identical(_open[name], this)) _open.remove(name);
  }
}
