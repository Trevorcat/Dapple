// Ceramic (docs/design/ui/material.md 1.1, 1.2; MAT-06): the material of what is held and operated. Three looks share one surface:
// the glazed ceramic itself, the well (groove) an unselected item sits in, and the raised block of the current item.
import 'package:flutter/material.dart';

import '../../theme/tokens.dart';
import 'inset_shadow.dart';
import 'smooth_shape.dart';

/// The values of one look in one theme (fill, outer shadows, inner shadows, the pressed inner shadows, the glint).
class CeramicLook {
  const CeramicLook({required this.colors, this.stops, required this.outer, required this.inner, this.down = const [], this.glint = 0});
  final List<Color> colors;
  final List<double>? stops;
  final List<BoxShadow> outer;
  final List<InsetShadow> inner;

  /// Inner shadows of the pressed state (replace [inner] as the press goes 0 -> 1).
  final List<InsetShadow> down;
  final double glint;

  static const _lo = Color(0xFF282319); // rgba(40,35,25)
  static const _wo = Color(0xFF5A503C); // rgba(90,80,60)

  /// The glazed ceramic: panels, docks, top-bar buttons, secondary buttons, menus, sheets.
  static CeramicLook surface(DC c) {
    final g = c.ceramic.glaze;
    if (c.dark) {
      return CeramicLook(
        colors: g,
        stops: const [0, 0.45, 1],
        outer: const [
          BoxShadow(color: Color(0x99000000), blurRadius: 2, offset: Offset(0, 1)),
          BoxShadow(color: Color(0x73000000), blurRadius: 24, offset: Offset(0, 10)),
        ],
        inner: const [
          InsetShadow(Color(0x47FFFFFF), dy: 1), // 28 % white on the top edge
          InsetShadow.ring(Color(0x17FFFFFF)), // 9 % white all round
          InsetShadow(Color(0x40000000), dy: -2, blur: 3),
        ],
        down: const [
          InsetShadow(Color(0x14FFFFFF), dy: 1),
          InsetShadow.ring(Color(0x0DFFFFFF)),
          InsetShadow(Color(0xA6000000), dy: 3, blur: 8),
        ],
      );
    }
    return CeramicLook(
      colors: g,
      stops: const [0, 0.45, 1],
      outer: [
        BoxShadow(color: _lo.withValues(alpha: 0.14), blurRadius: 2, offset: const Offset(0, 1)),
        BoxShadow(color: _lo.withValues(alpha: 0.10), blurRadius: 20, offset: const Offset(0, 8)),
      ],
      inner: [
        const InsetShadow(Color(0xFFFFFFFF), dy: 1.5),
        InsetShadow(_wo.withValues(alpha: 0.10), dy: -2, blur: 3),
      ],
      down: [
        const InsetShadow(Color(0x73FFFFFF), dy: 1),
        InsetShadow(_wo.withValues(alpha: 0.28), dy: 3, blur: 7),
        InsetShadow.ring(_lo.withValues(alpha: 0.28), width: 0.5),
      ],
      glint: 0.75,
    );
  }

  /// The groove: unselected chips and segments, switch tracks, slider and progress tracks.
  static CeramicLook well(DC c) => CeramicLook(
        colors: [c.ceramic.wellTop, c.ceramic.wellBottom],
        outer: const [],
        inner: c.dark
            ? const [InsetShadow(Color(0x99000000), dy: 2, blur: 4), InsetShadow(Color(0x17FFFFFF), dy: -1)]
            : [InsetShadow(_wo.withValues(alpha: 0.16), dy: 2, blur: 4), const InsetShadow(Color(0xE6FFFFFF), dy: -1)],
      );

  /// A thin groove (progress track, slider track: 4-8 dp high): a hairline of inner shade only.
  static CeramicLook wellThin(DC c) => CeramicLook(
        colors: [c.ceramic.wellTop, c.ceramic.wellBottom],
        outer: const [],
        inner: c.dark ? const [InsetShadow(Color(0x99000000), dy: 1, blur: 2)] : [InsetShadow(_wo.withValues(alpha: 0.22), dy: 1, blur: 2)],
      );

  /// The raised current item (and the sliding indicator).
  static CeramicLook raised(DC c) => CeramicLook(
        colors: [c.ceramic.raisedTop, c.ceramic.raisedBottom],
        outer: c.dark
            ? const [
                BoxShadow(color: Color(0x8C000000), blurRadius: 2, offset: Offset(0, 1)),
                BoxShadow(color: Color(0x4D000000), blurRadius: 6, offset: Offset(0, 2)),
              ]
            : [
                // the prototype's own values (0 1 2 .18, 0 2 6 .08) leave the white block 1.26:1 against the groove; a hairline of shade
                // hugging the edge (the knob's trick, softer) makes the shape read without touching the colours (step C)
                BoxShadow(color: _lo.withValues(alpha: 0.30), blurRadius: 1, spreadRadius: 0.5),
                BoxShadow(color: _lo.withValues(alpha: 0.18), blurRadius: 2, offset: const Offset(0, 1)),
                BoxShadow(color: _lo.withValues(alpha: 0.08), blurRadius: 6, offset: const Offset(0, 2)),
              ],
        inner: [InsetShadow(c.dark ? const Color(0x66FFFFFF) : const Color(0xFFFFFFFF), dy: 1)],
      );
}

/// The press movement of a control: [t] 0..1, sinks [dropDp] and shrinks to [scale], about its centre. Only translation and uniform
/// scale: ceramic never deforms (motion.md 1).
Widget pressTransform(double t, double dropDp, double scale, Widget child) {
  if (t <= 0) return child;
  final s = 1 - (1 - scale) * t;
  return Transform(
    alignment: Alignment.center,
    transform: Matrix4.identity()
      ..translateByDouble(0, dropDp * t, 0, 1)
      ..scaleByDouble(s, s, 1, 1),
    child: child,
  );
}

/// A filled shape with outer shadows, inner shadows, a glint and the press transform (down [dropDp], scale, dimmer). The one
/// drawing routine under ceramic, well, raised and glaze.
class MatSurface extends StatelessWidget {
  const MatSurface({
    super.key,
    required this.radius,
    required this.look,
    this.smooth = true,
    this.press = 0,
    this.dropDp = 2,
    this.pressScale = 0.975,
    this.dim = 0.03,
    this.begin = Alignment.topCenter,
    this.end = Alignment.bottomCenter,
    this.outline,
    this.moves = true,
    this.overChild = true,
    this.padding,
    this.child,
  });
  final double radius;
  final CeramicLook look;

  /// Whether the inner shadows and the glint are painted over the child (default: the glaze's edge light lies over what stands on it) or
  /// under it. Under is for a surface whose child carries marks that must keep their own colour (the dock's red changed dot was
  /// washed pink by the capsule's white glint).
  final bool overChild;

  /// Whether the surface itself moves (down, smaller) when pressed; false when a parent applies [pressTransform] to the whole control.
  final bool moves;
  final bool smooth;

  /// 0 = at rest, 1 = pressed all the way (animated by [Pressable]).
  final double press;
  final double dropDp, pressScale, dim;
  final Alignment begin, end;

  /// High-contrast outline colour (the theme's text colour), or null.
  final Color? outline;
  final EdgeInsetsGeometry? padding;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final shape = smoothShape(radius, smooth: smooth);
    final t = press.clamp(0.0, 1.0);
    final flat = outline != null; // high contrast: no gradient, no glint
    final colors = flat ? [look.colors[look.colors.length ~/ 2]] : look.colors;
    final insets = InsetShadowPainter(
      shape: shape,
      shadows: [
        for (final s in look.inner) s.scaled(1 - t),
        if (t > 0) for (final s in look.down) s.scaled(t),
      ],
      glint: flat ? 0 : look.glint * (1 - t),
      glintRadius: radius,
      dim: dim * t,
      outline: outline,
    );
    Widget body = DecoratedBox(
      position: DecorationPosition.background,
      decoration: ShapeDecoration(
        shape: shape,
        gradient: colors.length < 2 ? null : LinearGradient(begin: begin, end: end, colors: colors, stops: look.stops),
        color: colors.length < 2 ? colors.first : null,
        shadows: t == 0 ? look.outer : [for (final s in look.outer) BoxShadow(color: s.color.withValues(alpha: s.color.a * (1 - t)), blurRadius: s.blurRadius, offset: s.offset)],
      ),
      child: CustomPaint(
        painter: overChild ? null : insets,
        foregroundPainter: overChild ? insets : null,
        child: padding == null ? child : Padding(padding: padding!, child: child),
      ),
    );
    return moves ? pressTransform(t, dropDp, pressScale, body) : body;
  }
}

/// Glazed ceramic (see [CeramicLook.surface]).
class CeramicSurface extends StatelessWidget {
  const CeramicSurface({super.key, required this.radius, this.smooth = true, this.press = 0, this.overChild = true, this.padding, this.child});
  final double radius;
  final bool smooth;
  final bool overChild;
  final double press;
  final EdgeInsetsGeometry? padding;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return MatSurface(
        radius: radius,
        look: CeramicLook.surface(c),
        smooth: smooth,
        press: press,
        overChild: overChild,
        outline: c.highContrast ? c.text : null,
        padding: padding,
        child: child);
  }
}

/// The groove (well). [press] sinks a cell inside it: 1 dp down, scale 97 % (motion.md 1).
class CeramicWell extends StatelessWidget {
  const CeramicWell({super.key, required this.radius, this.smooth = true, this.press = 0, this.moves = true, this.overChild = true, this.padding, this.child});
  final double radius;
  final bool overChild;
  final bool smooth;
  final double press;
  final bool moves;
  final EdgeInsetsGeometry? padding;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return MatSurface(
        radius: radius,
        look: CeramicLook.well(c),
        smooth: smooth,
        press: press,
        dropDp: 1,
        pressScale: 0.97,
        moves: moves,
        overChild: overChild,
        outline: c.highContrast ? c.text : null,
        padding: padding,
        child: child);
  }
}

/// The raised block of the current item.
class CeramicRaised extends StatelessWidget {
  const CeramicRaised({super.key, required this.radius, this.smooth = true, this.press = 0, this.padding, this.child});
  final double radius;
  final bool smooth;
  final double press;
  final EdgeInsetsGeometry? padding;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return MatSurface(
        radius: radius,
        look: CeramicLook.raised(c),
        smooth: smooth,
        press: press,
        outline: c.highContrast ? c.text : null,
        padding: padding,
        child: child);
  }
}
