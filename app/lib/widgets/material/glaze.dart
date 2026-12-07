// Glaze (docs/design/ui/material.md 1.3; MAT-04): coloured, translucent-looking enamel, the only place emphasis colour lives.
// A three-tone gradient at 160 degrees with inner highlights; turning on fades it in over 250 ms and one -18 degree sheen passes
// through it in 770 ms (no outer halo, MAT-07). Reduce motion: instant, no sheen.
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../theme/tokens.dart';
import 'ceramic.dart';
import 'inset_shadow.dart';
import 'smooth_shape.dart';

/// The glaze values: [stops] come from [GlazeTones] (buildGlaze); [button] adds the main button's outer shadow.
CeramicLook glazeLook(GlazeTones tones, {bool button = false, bool thin = false}) => CeramicLook(
      colors: tones.stops,
      stops: const [0, 0.575, 1],
      outer: button ? const [BoxShadow(color: Color(0x38000000), blurRadius: 6, offset: Offset(0, 2))] : const [],
      // a thin glaze (a switch track, a progress fill, a slider segment) is too small for the 6 / 5 dp inner shades: top edge only
      inner: thin
          ? const [InsetShadow(Color(0x59FFFFFF), dy: 1), InsetShadow(Color(0x26000000), dy: -1, blur: 2)]
          : const [
              InsetShadow(Color(0x6EFFFFFF), dy: 1), // 43 % white on the top edge
              InsetShadow(Color(0x26FFFFFF), dy: 6, blur: 10),
              InsetShadow(Color(0x33000000), dy: -5, blur: 10),
            ],
      down: const [InsetShadow(Color(0x40000000), dy: 3, blur: 8)],
    );

/// A glaze-coloured shape. With [on] false it shows nothing (the layer under it, usually a well, is seen); turning [on] fades it in
/// and runs the sheen once. A glaze that is on at first build (a primary button) just appears.
class GlazeFill extends StatefulWidget {
  const GlazeFill({
    super.key,
    required this.tones,
    required this.radius,
    this.on = true,
    this.button = false,
    this.thin = false,
    this.press = 0,
    this.smooth = true,
    this.moves = true,
    this.padding,
    this.child,
  });
  final GlazeTones tones;
  final double radius;
  final bool on;

  /// The main button: adds the outer shadow `0 2 6 rgba(0,0,0,.22)`.
  final bool button;

  /// Small shapes (a switch track, a progress fill): only the top-edge highlight.
  final bool thin;

  /// Pressed amount 0..1: down 2 dp, 98.5 %, brightness 94 %, inner press shadow.
  final double press;
  final bool smooth;

  /// False when the parent applies the press movement to a whole control (a chip made of a well and a glaze).
  final bool moves;
  final EdgeInsetsGeometry? padding;
  final Widget? child;

  @override
  State<GlazeFill> createState() => _GlazeFillState();
}

class _GlazeFillState extends State<GlazeFill> with TickerProviderStateMixin {
  late final AnimationController _fade = AnimationController(vsync: this, duration: MatMotion.glazeFade, value: widget.on ? 1 : 0);
  late final AnimationController _sheen = AnimationController(vsync: this, duration: MatMotion.sheen);

  @override
  void didUpdateWidget(GlazeFill old) {
    super.didUpdateWidget(old);
    if (old.on == widget.on) return;
    final reduce = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (widget.on) {
      if (reduce) {
        _fade.value = 1;
      } else {
        _fade.forward();
        _sheen.forward(from: 0);
      }
    } else {
      reduce ? _fade.value = 0 : _fade.reverse();
    }
  }

  @override
  void dispose() {
    _fade.dispose();
    _sheen.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final fill = MatSurface(
      radius: widget.radius,
      look: glazeLook(widget.tones, button: widget.button, thin: widget.thin),
      smooth: widget.smooth,
      press: widget.press,
      pressScale: 0.985,
      dim: 0.06,
      moves: false,
      begin: const Alignment(-0.342, -0.94), // CSS 160 degrees
      end: const Alignment(0.342, 0.94),
      outline: c.highContrast ? c.text : null,
    );
    final stack = Stack(
      fit: StackFit.passthrough,
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: AnimatedBuilder(
              animation: _fade,
              builder: (context, _) => _fade.value == 0
                  ? const SizedBox.shrink()
                  : Opacity(
                      opacity: _fade.value,
                      child: Stack(fit: StackFit.expand, children: [
                        fill,
                        if (!c.highContrast)
                          AnimatedBuilder(
                            animation: _sheen,
                            builder: (context, _) => _sheen.isAnimating
                                ? CustomPaint(painter: _SheenPainter(_sheen.value, smoothShape(widget.radius, smooth: widget.smooth)))
                                : const SizedBox.shrink(),
                          ),
                      ]),
                    ),
            ),
          ),
        ),
        if (widget.padding != null || widget.child != null)
          Padding(padding: widget.padding ?? EdgeInsets.zero, child: widget.child),
      ],
    );
    return widget.moves ? pressTransform(widget.press.clamp(0.0, 1.0), 2, 0.985, stack) : stack;
  }
}

/// The sheen: a band skewed -18 degrees sweeping from -60 % to 120 % of the width, white 34 % at its core; its opacity envelope
/// rises to 1 at 12 %, 0.8 at 75 %, 0 at the end (the prototype's `shineFade`).
class _SheenPainter extends CustomPainter {
  _SheenPainter(this.t, this.shape);
  final double t;
  final ShapeBorder shape;

  @override
  void paint(Canvas canvas, Size size) {
    final env = t < 0.12 ? t / 0.12 : (t < 0.75 ? 1 - 0.2 * (t - 0.12) / 0.63 : 0.8 * (1 - (t - 0.75) / 0.25));
    final x = size.width * (-0.6 + 1.8 * Curves.easeOutCubic.transform(t));
    final bw = size.width * 0.5;
    canvas.save();
    canvas.clipPath(shape.getOuterPath(Offset.zero & size));
    canvas.translate(x, 0);
    canvas.transform(Matrix4.skewX(-18 * math.pi / 180).storage);
    final rect = Rect.fromLTWH(0, -size.height * 0.3, bw, size.height * 1.6);
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(colors: [
          const Color(0x00FFFFFF),
          Color.fromRGBO(255, 255, 255, 0.34 * env),
          Color.fromRGBO(255, 255, 255, 0.10 * env),
          const Color(0x00FFFFFF),
        ], stops: const [0, 0.45, 0.65, 1]).createShader(rect)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 0.75),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_SheenPainter old) => old.t != t;
}
