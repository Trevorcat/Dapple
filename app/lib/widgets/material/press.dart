// Press (docs/design/ui/motion.md 1; MAT-07): ceramic is pressed on pointer-DOWN, not on the tap that follows. 70 ms in
// (cubic-bezier .5,0,1,1), 180 ms back (cubic-bezier .2,.9,.3,1), no bounce; a quick tap still shows the pressed state for at least
// 80 ms. A tappable row inside a scrollable starts pressing 50 ms after the pointer lands, so a scroll does not flash it (F10).
// Haptics are not touched here.
import 'dart:async';

import 'package:flutter/material.dart';

import '../../theme/tokens.dart';
import 'smooth_shape.dart';

typedef PressBuilder = Widget Function(BuildContext context, double press);

/// How long a pointer must stay down before a row in a scrollable shows the pressed state.
const Duration kScrollPressDelay = Duration(milliseconds: 50);

class Pressable extends StatefulWidget {
  const Pressable({
    super.key,
    required this.builder,
    this.onTap,
    this.onLongPress,
    this.enabled = true,
    this.delayInScrollable,
    this.focusRadius = 14,
    this.focusInset = EdgeInsets.zero,
    this.showFocusRing,
    this.focusNode,
    this.autofocus = false,
    this.behavior = HitTestBehavior.opaque,
  });

  /// Draws the pressed look from `press` (0 = rest, 1 = down all the way).
  final PressBuilder builder;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final bool enabled;

  /// Wait [kScrollPressDelay] before pressing. Null = decide by whether a [Scrollable] is above (the usual list row).
  final bool? delayInScrollable;

  /// Corner radius of the keyboard-focus ring (2 dp primary ring, 3 dp off the shape).
  final double focusRadius;

  /// The ring hugs the visual, not the (larger) touch target: how far the visual is inside this widget's bounds.
  final EdgeInsets focusInset;

  /// Forces the focus ring on / off (the gallery shows it); null = follow keyboard focus.
  final bool? showFocusRing;
  final FocusNode? focusNode;
  final bool autofocus;
  final HitTestBehavior behavior;

  @override
  State<Pressable> createState() => _PressableState();
}

class _PressableState extends State<Pressable> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: MatMotion.pressDown, reverseDuration: MatMotion.pressUp);
  late final Animation<double> _t = CurvedAnimation(
    parent: _c,
    curve: const Cubic(0.5, 0, 1, 1),
    // the return is "ease out" in time; the controller runs 1 -> 0, so the curve is flipped
    reverseCurve: const Cubic(0.2, 0.9, 0.3, 1).flipped,
  );
  Timer? _delay, _min;
  bool _pressed = false, _releasePending = false, _focused = false;

  bool get _delays => widget.delayInScrollable ?? (Scrollable.maybeOf(context) != null);

  void _down() {
    if (!widget.enabled || (widget.onTap == null && widget.onLongPress == null)) return;
    if (_delays) {
      _delay?.cancel();
      _delay = Timer(kScrollPressDelay, _begin);
    } else {
      _begin();
    }
  }

  void _begin() {
    _delay = null;
    if (_pressed || !mounted) return;
    _pressed = true;
    _releasePending = false;
    _c.forward();
    _min?.cancel();
    _min = Timer(MatMotion.minPressVisible, () {
      _min = null;
      if (_releasePending) _end();
    });
  }

  void _release() {
    _delay?.cancel();
    _delay = null;
    if (!_pressed) return;
    if (_min != null) {
      _releasePending = true;
    } else {
      _end();
    }
  }

  void _end() {
    _pressed = false;
    _releasePending = false;
    if (mounted) _c.reverse();
  }

  void _tap() {
    // a tap that finished before the delayed press began still shows the press for the minimum time
    if (!_pressed) _begin();
    _release();
    widget.onTap?.call();
  }

  @override
  void dispose() {
    _delay?.cancel();
    _min?.cancel();
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.enabled && (widget.onTap != null || widget.onLongPress != null);
    Widget w = AnimatedBuilder(animation: _t, builder: (context, _) => widget.builder(context, _t.value));
    final showRing = widget.showFocusRing ?? (ForceFocusRing.of(context) || _focused);
    if (showRing) w = FocusRing(radius: widget.focusRadius, inset: widget.focusInset, child: w);
    w = Listener(
      behavior: widget.behavior,
      onPointerDown: (_) => _down(),
      onPointerUp: (_) => _release(),
      onPointerCancel: (_) => _release(),
      child: GestureDetector(
        behavior: widget.behavior,
        onTap: active && widget.onTap != null ? _tap : null,
        onLongPress: active ? widget.onLongPress : null,
        onTapCancel: _release,
        child: w,
      ),
    );
    if (!active) return w;
    return FocusableActionDetector(
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      mouseCursor: SystemMouseCursors.click,
      onShowFocusHighlight: (v) {
        if (_focused != v) setState(() => _focused = v);
      },
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) {
          _tap();
          return null;
        }),
      },
      child: w,
    );
  }
}

/// The keyboard-focus ring: 2 dp in the primary glaze's text colour, 3 dp outside the shape (color.md 3). Outermost of the
/// selected / focused / busy states (VIS-03).
class FocusRing extends StatelessWidget {
  const FocusRing({super.key, required this.radius, this.inset = EdgeInsets.zero, required this.child});
  final double radius;
  final EdgeInsets inset;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final color = context.c.accent;
    return Stack(clipBehavior: Clip.none, children: [
      child,
      Positioned.fill(
        child: IgnorePointer(
          child: CustomPaint(painter: _RingPainter(color, radius + 4, inset)),
        ),
      ),
    ]);
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.color, this.radius, this.inset);
  final Color color;
  final double radius;
  final EdgeInsets inset;

  @override
  void paint(Canvas canvas, Size size) {
    // ring centre line is 3 dp + 1 dp (half the stroke) outside the shape
    final rect = inset.deflateRect(Offset.zero & size).inflate(4);
    canvas.drawPath(
      smoothShape(radius).getOuterPath(rect),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.color != color || old.radius != radius || old.inset != inset;
}

/// Shows the focus ring on every [Pressable] / slider below it, as if each had keyboard focus (the component gallery uses it to
/// draw the focus state; real focus is tested with the Tab key).
class ForceFocusRing extends InheritedWidget {
  const ForceFocusRing({super.key, required super.child});

  static bool of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<ForceFocusRing>() != null;

  @override
  bool updateShouldNotify(ForceFocusRing old) => false;
}
