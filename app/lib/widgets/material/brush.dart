// The brush stroke of motion (docs/design/ui/motion.md 2; MAT-07): an indicator crossing cells and a knob gliding to a new value
// follow `BrushCurve` (slow start, fast middle, blunt end), and the indicator leaves a dry-brush trail behind it. Dragging is never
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

/// The dry-brush mask of the prototype (`streak`): short broken filaments, 200 x 60 units, from a fixed seed. Lazily built once.
class _Streak {
  static final List<({double x, double y, double w, double h, double a})> rects = _build();

  static List<({double x, double y, double w, double h, double a})> _build() {
    var s = 7;
    double r() {
      s = (s * 1664525 + 1013904223) & 0xFFFFFFFF;
      return s / 4294967296;
    }

    final out = <({double x, double y, double w, double h, double a})>[];
    for (var y = 1.0; y < 60; y += 1.6) {
      var x = -r() * 30;
      while (x < 200) {
        final len = 6 + r() * r() * 70;
        final gap = 2 + r() * r() * 26;
        final yy = y + (r() - 0.5) * 0.6;
        final h = 0.5 + r() * 0.9;
        final a = 0.25 + r() * 0.75;
        out.add((x: x, y: yy, w: len, h: h, a: a));
        x += len + gap;
      }
    }
    return out;
  }
}

/// Paints the dry-brush trail of one move. [t] is the trail's own progress 0..1 (it lasts 1.15 x the indicator's time); [right] is
/// the direction; [span] the number of cells under the trail (distance + 1). Colour = the raised-ceramic gradient, peak opacity 0.55.
class DryBrushTrail extends CustomPainter {
  DryBrushTrail({required this.t, required this.right, required this.span, required this.top, required this.bottom, this.vertical = false});
  final double t;
  final bool right;

  /// The move runs down the track (right = down): the same trail, painted turned a quarter.
  final bool vertical;
  final int span;
  final Color top, bottom;

  // The prototype's keyframes: (progress, lead inset %, tail inset %, opacity), with D = 100 - one cell and one = 100 / span.
  static List<(double, double, double, double)> _keys(double one) {
    final d = 100 - one;
    return [
      (0, d, 0, 0),
      (0.24, d * 0.9, 0, 0.25),
      (0.66, d * 0.16, d * 0.12, MatMotion.trailPeakOpacity),
      (0.9, 0, d * 0.55, 0.3),
      (1, 0, 100 - one * 0.7, 0),
    ];
  }

  /// Opacity at progress [p] (for tests).
  static double opacityAt(double p) => _at(p, 50).$3;

  static (double, double, double) _at(double p, double one) {
    final keys = _keys(one);
    for (var i = 1; i < keys.length; i++) {
      if (p <= keys[i].$1) {
        final a = keys[i - 1], b = keys[i];
        final f = (p - a.$1) / (b.$1 - a.$1);
        double l(double x, double y) => x + (y - x) * f;
        return (l(a.$2, b.$2), l(a.$3, b.$3), l(a.$4, b.$4));
      }
    }
    return (0, 100, 0);
  }

  @override
  void paint(Canvas canvas, Size box) {
    if (t <= 0 || t >= 1) return;
    var size = box;
    if (vertical) {
      size = Size(box.height, box.width);
      canvas.save();
      canvas.translate(box.width, 0);
      canvas.rotate(math.pi / 2);
    }
    final (leadPct, tailPct, op) = _at(t, 100 / span);
    if (op <= 0) return;
    final left = (right ? tailPct : leadPct) / 100 * size.width;
    final rightEdge = size.width - (right ? leadPct : tailPct) / 100 * size.width;
    if (rightEdge <= left) return;
    canvas.save();
    canvas.clipRect(Rect.fromLTRB(left, 0, rightEdge, size.height));
    final sx = size.width / 200, sy = size.height / 60;
    final p = Paint();
    for (final r in _Streak.rects) {
      p.color = Color.lerp(top, bottom, (r.y / 60).clamp(0, 1))!.withValues(alpha: op * r.a);
      canvas.drawRect(Rect.fromLTWH(r.x * sx, r.y * sy, r.w * sx, r.h * sy), p);
    }
    canvas.restore();
    if (vertical) canvas.restore();
  }

  @override
  bool shouldRepaint(DryBrushTrail old) => old.t != t || old.right != right || old.span != span || old.vertical != vertical;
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

class _BrushIndicatorState extends State<BrushIndicator> with TickerProviderStateMixin {
  late final AnimationController _move = AnimationController(vsync: this);
  late final AnimationController _trail = AnimationController(vsync: this);
  double _from = 0, _to = 0;
  bool _right = true;
  int _span = 1;

  @override
  void initState() {
    super.initState();
    _from = _to = widget.index.toDouble();
    _move.value = 1;
  }

  double get _pos => _from + (_to - _from) * MatMotion.brush.transform(_move.value);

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
      _move.value = 1;
      return;
    }
    final dur = MatMotion.indicator(crossed);
    _right = _to > _from;
    _span = crossed + 1;
    _move.duration = dur;
    _move.forward(from: 0);
    _trail.duration = Duration(microseconds: (dur.inMicroseconds * MatMotion.trailFactor).round());
    _trail.forward(from: 0);
  }

  @override
  void dispose() {
    _move.dispose();
    _trail.dispose();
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
        animation: Listenable.merge([_move, _trail]),
        builder: (context, _) {
          final pos = _pos;
          final lo = (_from < _to ? _from : _to), spanCells = _span;
          return Stack(clipBehavior: Clip.none, children: [
            if (_trail.isAnimating && !c.highContrast)
              Positioned(
                left: v ? widget.inset : widget.inset + lo * cell,
                width: v ? cross : spanCells * cell,
                top: v ? widget.inset + lo * cell : widget.inset,
                height: v ? spanCells * cell : cross,
                child: IgnorePointer(
                  child: CustomPaint(
                    painter: DryBrushTrail(t: _trail.value, right: _right, span: spanCells, top: look.colors.first, bottom: look.colors.last, vertical: v),
                  ),
                ),
              ),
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
