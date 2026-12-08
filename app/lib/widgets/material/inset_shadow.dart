// Inner shadows (CSS `inset`): Flutter's BoxShadow has none, so the groove of a well, the pressed state and the glaze's inner edges
// are drawn here (docs/design/ui/material.md "实现说明（Flutter）"). Method: clip to the shape, then fill "a big rectangle minus the
// shape moved by (dx, dy)" with a blur, so only the part that falls inside the shape shows.
import 'dart:math' as math;

import 'package:flutter/material.dart';

/// One inner shadow. [dx], [dy] move the light edge, [blur] is the CSS blur radius (sigma = blur / 2). [ring] > 0 makes it a
/// uniform inner ring of that width (CSS `inset 0 0 0 Npx`), ignoring the other fields.
class InsetShadow {
  const InsetShadow(this.color, {this.dx = 0, this.dy = 0, this.blur = 0}) : ring = 0;
  const InsetShadow.ring(this.color, {double width = 1})
      : ring = width,
        dx = 0,
        dy = 0,
        blur = 0;
  final Color color;
  final double dx, dy, blur, ring;

  InsetShadow scaled(double a) => a == 1 ? this : _with(color.withValues(alpha: color.a * a));
  InsetShadow _with(Color c) => ring > 0 ? InsetShadow.ring(c, width: ring) : InsetShadow(c, dx: dx, dy: dy, blur: blur);
}

/// Paints [shadows] inside [path] (the shape's outline), in order.
void paintInsetShadows(Canvas canvas, Path path, Rect bounds, List<InsetShadow> shadows) {
  if (shadows.isEmpty) return;
  canvas.save();
  canvas.clipPath(path);
  for (final s in shadows) {
    if (s.color.a == 0) continue;
    final paint = Paint()..color = s.color;
    if (s.ring > 0) {
      paint
        ..style = PaintingStyle.stroke
        ..strokeWidth = s.ring * 2;
      canvas.drawPath(path, paint);
      continue;
    }
    final reach = s.blur * 3 + s.dx.abs() + s.dy.abs() + 8;
    final outer = Path()..addRect(bounds.inflate(reach));
    final hole = path.shift(Offset(s.dx, s.dy));
    if (s.blur > 0) paint.maskFilter = MaskFilter.blur(BlurStyle.normal, s.blur / 2);
    canvas.drawPath(Path.combine(PathOperation.difference, outer, hole), paint);
  }
  canvas.restore();
}

/// Paints inner shadows (and an optional soft top glint) over its child; sits as a `foregroundPainter`.
class InsetShadowPainter extends CustomPainter {
  InsetShadowPainter({required this.shape, required this.shadows, this.glint = 0, this.glintRadius = 0, this.dim = 0, this.outline, super.repaint});
  final ShapeBorder shape;
  final List<InsetShadow> shadows;

  /// Peak alpha of the soft light on the top edge (ceramic only, light theme): left 12 %, right 30 %, 2 dp from the top, 36 % high.
  final double glint;
  final double glintRadius;

  /// Pressed brightness: black at this alpha over the whole shape (ceramic 97 %, glaze 94 %).
  final double dim;

  /// High-contrast outline (1 dp, opaque), or null.
  final Color? outline;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final path = shape.getOuterPath(rect);
    if (glint > 0) {
      // 36 % of the height, but never a big blob on a panel: at most 24 dp (a button is below that, so it is unchanged)
      final g = Rect.fromLTRB(size.width * 0.12, 2, size.width * 0.70, 2 + math.min(size.height * 0.36, 24.0));
      final p = Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.white.withValues(alpha: glint), Colors.white.withValues(alpha: 0)],
        ).createShader(g);
      canvas.save();
      canvas.clipPath(path);
      canvas.drawRRect(RRect.fromRectAndRadius(g, Radius.circular(glintRadius)), p);
      canvas.restore();
    }
    paintInsetShadows(canvas, path, rect, shadows);
    if (dim > 0) canvas.drawPath(path, Paint()..color = Color.fromRGBO(0, 0, 0, dim));
    if (outline != null) {
      canvas.save();
      canvas.clipPath(path);
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = outline!,
      );
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(InsetShadowPainter old) =>
      old.shape != shape || old.glint != glint || old.dim != dim || old.outline != outline || !_same(old.shadows, shadows);

  static bool _same(List<InsetShadow> a, List<InsetShadow> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i], y = b[i];
      if (x.color != y.color || x.dx != y.dx || x.dy != y.dy || x.blur != y.blur || x.ring != y.ring) return false;
    }
    return true;
  }
}
