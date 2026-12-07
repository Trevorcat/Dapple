// The slider row (docs/design/ui/components/continuous.md): a well track, the in-effect segment in tertiary glaze, a white-ceramic
// knob. While the finger is on it the knob follows 1:1; a value that changes any other way (reset, a category switch, the screen
// reader) glides there along the brush curve in 0.46 s.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/edit_interaction.dart';
import '../theme/tokens.dart';
import 'controls.dart';
import 'icons.dart';
import 'material/brush.dart';
import 'material/ceramic.dart';
import 'material/glaze.dart';
import 'material/knob.dart';
import 'material/press.dart';

/// Lightroom-style slider row. Bipolar sliders fill from the zero tick; sliders whose default is not the minimum fill from the
/// default position; gradient tracks show no fill.
class DSlider extends StatefulWidget {
  const DSlider({
    super.key,
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.def,
    required this.display,
    required this.onChanged,
    this.onChangeEnd,
    this.gradient,
    this.step = 1,
    this.keyPrefix,
    this.showFocusRing,
  });

  final String label;
  final double value, min, max, def;
  final String display;
  final ValueChanged<double> onChanged;
  final ValueChanged<double>? onChangeEnd;
  final List<Color>? gradient;
  final double step;

  /// Used for widget keys in tests: `${keyPrefix}-slider`, `${keyPrefix}-reset`.
  final String? keyPrefix;

  /// Forces the keyboard-focus ring on the knob (the gallery); null = follow focus.
  final bool? showFocusRing;

  @override
  State<DSlider> createState() => _DSliderState();
}

class _DSliderState extends State<DSlider> with SingleTickerProviderStateMixin {
  double? _lastHaptic;
  bool _dragging = false, _down = false, _focused = false;
  late final BrushGlide _glide = BrushGlide(this, value: widget.value);

  // Tells the editor engine a drag is in progress (interactive-quality frames, see EditInteraction).
  void _dragBegin() {
    _down = true;
    if (_dragging) return;
    _dragging = true;
    EditInteraction.begin();
    setState(() {});
  }

  void _dragEnd({bool notify = true}) {
    _down = false;
    if (!_dragging) return;
    _dragging = false;
    EditInteraction.end();
    if (notify && mounted) setState(() {});
  }

  @override
  void didUpdateWidget(DSlider old) {
    super.didUpdateWidget(old);
    if (old.value == widget.value) return;
    if (_down) {
      _glide.jump(widget.value);
    } else {
      _glide.glideTo(widget.value, reduceMotion: MediaQuery.maybeDisableAnimationsOf(context) ?? false);
    }
  }

  @override
  void dispose() {
    _dragEnd(notify: false);
    _glide.dispose();
    super.dispose();
  }

  bool get _changed => (widget.value - widget.def).abs() > 1e-9;

  double _snap(double v) {
    final s = widget.step;
    final r = (v / s).round() * s;
    return r.clamp(widget.min, widget.max).toDouble();
  }

  void _setFromDx(double dx, double width) {
    final f = (dx / width).clamp(0.0, 1.0);
    final v = _snap(widget.min + f * (widget.max - widget.min));
    // selection haptic at the neutral point and both ends only
    if ((v == widget.def || v == widget.min || v == widget.max) && _lastHaptic != v) {
      HapticFeedback.selectionClick();
    }
    _lastHaptic = v;
    if (v != widget.value) widget.onChanged(v);
  }

  KeyEventResult _key(FocusNode node, KeyEvent e) {
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) return KeyEventResult.ignored;
    final k = e.logicalKey;
    double? v;
    if (k == LogicalKeyboardKey.arrowRight || k == LogicalKeyboardKey.arrowUp) v = _snap(widget.value + widget.step);
    if (k == LogicalKeyboardKey.arrowLeft || k == LogicalKeyboardKey.arrowDown) v = _snap(widget.value - widget.step);
    if (k == LogicalKeyboardKey.home) v = widget.min;
    if (k == LogicalKeyboardKey.end) v = widget.max;
    if (v == null) return KeyEventResult.ignored;
    if (v != widget.value) {
      widget.onChanged(v);
      widget.onChangeEnd?.call(v);
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final range = widget.max - widget.min;
    double pos(double v) => ((v - widget.min) / range).clamp(0.0, 1.0);
    final bipolar = widget.min < 0 && widget.def == 0;
    const thumb = 22.0, trackH = 8.0;
    final ring = widget.showFocusRing ?? (ForceFocusRing.of(context) || _focused && FocusManager.instance.highlightMode == FocusHighlightMode.traditional);
    return Semantics(
      container: true,
      slider: true,
      label: widget.label,
      value: widget.display,
      increasedValue: widget.display,
      decreasedValue: widget.display,
      onIncrease: () => widget.onChanged(_snap(widget.value + widget.step)),
      onDecrease: () => widget.onChanged(_snap(widget.value - widget.step)),
      child: Focus(
        onFocusChange: (v) => setState(() => _focused = v),
        onKeyEvent: _key,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(
            height: 28,
            child: Row(children: [
              Expanded(
                child: Text(widget.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: T.body(_changed ? c.accent : c.text, w: _changed ? FontWeight.w500 : FontWeight.w400)),
              ),
              Text(widget.display, style: T.body(c.text2, tabular: true)),
              // reset: always occupies its slot, hidden (not removed) when unchanged
              Visibility(
                visible: _changed,
                maintainSize: true,
                maintainAnimation: true,
                maintainState: true,
                child: Semantics(
                  button: true,
                  label: '${widget.label}复位',
                  excludeSemantics: true,
                  child: Pressable(
                    key: widget.keyPrefix == null ? null : ValueKey('${widget.keyPrefix}-reset'),
                    onTap: () {
                      widget.onChanged(widget.def);
                      widget.onChangeEnd?.call(widget.def);
                    },
                    focusRadius: 22,
                    focusInset: const EdgeInsets.all(6),
                    builder: (context, p) => SizedBox(width: kHit, height: kHit, child: Center(child: Opacity(opacity: 1 - 0.4 * p, child: DIcon(DI.reset, size: 18, color: c.accent)))),
                  ),
                ),
              ),
            ]),
          ),
          LayoutBuilder(builder: (context, cons) {
            final w = cons.maxWidth;
            final usable = w - thumb;
            double x(double v) => thumb / 2 + pos(v) * usable;
            return Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (_) => _dragBegin(),
              onPointerUp: (_) => _dragEnd(),
              onPointerCancel: (_) => _dragEnd(),
              child: GestureDetector(
                key: widget.keyPrefix == null ? null : ValueKey('${widget.keyPrefix}-slider'),
                behavior: HitTestBehavior.opaque,
                onTapDown: (d) => _setFromDx(d.localPosition.dx - thumb / 2, usable),
                onHorizontalDragStart: (d) => _setFromDx(d.localPosition.dx - thumb / 2, usable),
                onHorizontalDragUpdate: (d) => _setFromDx(d.localPosition.dx - thumb / 2, usable),
                onHorizontalDragEnd: (_) => widget.onChangeEnd?.call(widget.value),
                onTapUp: (_) => widget.onChangeEnd?.call(widget.value),
                child: SizedBox(
                  height: 32,
                  width: w,
                  child: AnimatedBuilder(
                    animation: _glide,
                    builder: (context, _) {
                      final shown = _glide.value;
                      return Stack(clipBehavior: Clip.none, children: [
                        // track: a groove, or the data gradient inside a groove's inner edge
                        Positioned(
                          left: thumb / 2,
                          right: thumb / 2,
                          top: 16 - trackH / 2,
                          height: trackH,
                          child: widget.gradient == null
                              ? MatSurface(radius: trackH / 2, look: CeramicLook.wellThin(c), smooth: false, outline: c.highContrast ? c.text : null)
                              : MatSurface(
                                  radius: trackH / 2,
                                  smooth: false,
                                  look: CeramicLook(colors: widget.gradient!, outer: const [], inner: CeramicLook.wellThin(c).inner),
                                  begin: Alignment.centerLeft,
                                  end: Alignment.centerRight),
                        ),
                        // in-effect segment (tertiary glaze)
                        if (widget.gradient == null)
                          Positioned(
                            left: (x(widget.def) < x(shown) ? x(widget.def) : x(shown)),
                            width: (x(shown) - x(widget.def)).abs(),
                            top: 16 - trackH / 2,
                            height: trackH,
                            child: GlazeFill(tones: c.glaze.on, radius: trackH / 2, thin: true, smooth: false),
                          ),
                        // zero tick (bipolar only), over the track, does not intercept pointers
                        if (bipolar)
                          Positioned(
                            left: x(widget.def) - 1,
                            top: 6,
                            width: 2,
                            height: 20,
                            child: IgnorePointer(child: DecoratedBox(decoration: BoxDecoration(color: c.tick, borderRadius: BorderRadius.circular(1)))),
                          ),
                        Positioned(
                          left: x(shown) - thumb / 2,
                          top: 16 - thumb / 2,
                          width: thumb,
                          height: thumb,
                          child: TweenAnimationBuilder<double>(
                            tween: Tween(end: _down ? 1.0 : 0.0),
                            duration: _down ? MatMotion.pressDown : MatMotion.pressUp,
                            builder: (context, p, _) {
                              final knob = CeramicKnob(diameter: thumb, press: p);
                              return ring ? FocusRing(radius: thumb / 2, child: knob) : knob;
                            },
                          ),
                        ),
                      ]);
                    },
                  ),
                ),
              ),
            );
          }),
        ]),
      ),
    );
  }
}
