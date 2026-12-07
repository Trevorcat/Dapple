// Smooth (superellipse) corners, concentric radii (docs/design/ui/geometry.md 1, 2; MAT-01).
import 'dart:math' as math;

import 'package:flutter/material.dart';

/// A rounded-rectangle border of radius [r]. Smooth = Flutter's `RoundedSuperellipseBorder` (curvature-continuous; whether it is the
/// same curve as the prototype's CSS `superellipse(1.6)` is not checked, geometry.md 1: it counts as MAT-01-conformant). With
/// [smooth] false it is a plain rounded rectangle: the fallback for grid thumbnails and large clipped areas.
ShapeBorder smoothShape(double r, {bool smooth = true, BorderSide side = BorderSide.none}) => smooth
    ? RoundedSuperellipseBorder(side: side, borderRadius: BorderRadius.all(Radius.circular(r)))
    : RoundedRectangleBorder(side: side, borderRadius: BorderRadius.all(Radius.circular(r)));

/// Concentric inner radius: outer radius minus the gap between the two shapes (MAT-01). Never negative.
double concentricRadius(double outer, double gap) => math.max(0, outer - gap);

/// The outline path of [shape] in [rect] (what the inner-shadow painter clips to).
Path shapePath(ShapeBorder shape, Rect rect) => shape.getOuterPath(rect);

/// Clips its child to a smooth (or plain) rounded rectangle.
class SmoothClip extends StatelessWidget {
  const SmoothClip({super.key, required this.radius, this.smooth = true, required this.child});
  final double radius;
  final bool smooth;
  final Widget child;

  @override
  Widget build(BuildContext context) => ClipPath(
        clipper: ShapeBorderClipper(shape: smoothShape(radius, smooth: smooth)),
        child: child,
      );
}
