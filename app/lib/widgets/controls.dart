// Shared controls on the new materials (docs/design/ui/components/): ceramic buttons and chips, a well with a raised sliding
// indicator for segments, glaze for what is on. Public constructors are the ones the pages already call; the slider and the toast
// live in their own files and are exported from here.
import 'package:flutter/material.dart';

import '../theme/tokens.dart';
import 'icons.dart';
import 'material/brush.dart';
import 'material/ceramic.dart';
import 'material/glaze.dart';
import 'material/knob.dart';
import 'material/press.dart';

export 'd_slider.dart';
export 'toast_layer.dart';

/// Minimum touch target on Android.
const double kHit = 48;

/// The touch target of a control whose picture is smaller than [kHit] (geometry.md 3): the visual keeps its size and
/// sits centred in a box of at least 48 x 48. Put it inside the GestureDetector (opaque), so the whole box takes the tap. Rows
/// of such controls wrap when they do not fit; they never shrink the box.
class HitBox extends StatelessWidget {
  const HitBox({super.key, required this.child, this.minWidth = kHit, this.minHeight = kHit});
  final Widget child;
  final double minWidth, minHeight;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
        constraints: BoxConstraints(minWidth: minWidth, minHeight: minHeight),
        child: Align(widthFactor: 1, heightFactor: 1, child: child),
      );
}

Widget _dim(bool enabled, Widget child) => enabled ? child : Opacity(opacity: 0.4, child: child);

// ---------------------------------------------------------------- buttons

/// The main button: primary glaze (one per screen). [danger] is a ceramic button with danger-coloured text, never a filled red
/// (actions.md: a destructive action is text, not a loud fill).
class PrimaryButton extends StatelessWidget {
  const PrimaryButton(this.label, {super.key, this.onPressed, this.danger = false, this.height = 52});
  final String label;
  final VoidCallback? onPressed;
  final bool danger;
  final double height;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(
      button: true,
      enabled: onPressed != null,
      label: label,
      excludeSemantics: true,
      child: _dim(
        onPressed != null,
        Pressable(
          onTap: onPressed,
          focusRadius: MatRadii.cta,
          builder: (context, p) {
            final text = Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: T.body17(danger ? c.danger : c.onAccent, w: FontWeight.w500));
            return SizedBox(
              height: height,
              child: danger
                  ? CeramicSurface(radius: MatRadii.cta, press: p, padding: const EdgeInsets.symmetric(horizontal: 24), child: Center(child: text))
                  : GlazeFill(tones: c.glaze.action, radius: MatRadii.cta, button: true, press: p, padding: const EdgeInsets.symmetric(horizontal: 24), child: Center(child: text)),
            );
          },
        ),
      ),
    );
  }
}

/// Secondary large button: glazed ceramic; [soft] keeps the accent-coloured text.
class SecondaryButton extends StatelessWidget {
  const SecondaryButton(this.label, {super.key, this.onPressed, this.soft = false, this.height = 52});
  final String label;
  final VoidCallback? onPressed;
  final bool soft;
  final double height;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(
      button: true,
      enabled: onPressed != null,
      label: label,
      excludeSemantics: true,
      child: _dim(
        onPressed != null,
        Pressable(
          onTap: onPressed,
          focusRadius: MatRadii.cta,
          builder: (context, p) => SizedBox(
            height: height,
            child: CeramicSurface(
              radius: MatRadii.cta,
              press: p,
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Center(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: T.body17(soft ? c.accent : c.text, w: FontWeight.w500))),
            ),
          ),
        ),
      ),
    );
  }
}

/// Small action chip (visual 36, hit 48): a ceramic chip with accent text. [color] overrides the fill with a flat colour (legacy).
class ActionChip32 extends StatelessWidget {
  const ActionChip32(this.label, {super.key, this.onPressed, this.color});
  final String label;
  final VoidCallback? onPressed;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final text = Text(label, style: T.small(c.accent, w: FontWeight.w500));
    return Semantics(
      button: true,
      enabled: onPressed != null,
      label: label,
      excludeSemantics: true,
      child: _dim(
        onPressed != null,
        Pressable(
          onTap: onPressed,
          focusRadius: MatRadii.chip,
          focusInset: const EdgeInsets.symmetric(vertical: 6),
          builder: (context, p) => ConstrainedBox(
            constraints: const BoxConstraints(minHeight: kHit, minWidth: kHit),
            child: Center(
              child: SizedBox(
                height: 36,
                child: color != null
                    ? DecoratedBox(decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(MatRadii.chip)), child: Padding(padding: const EdgeInsets.symmetric(horizontal: 14), child: Center(widthFactor: 1, child: text)))
                    : CeramicSurface(radius: MatRadii.chip, press: p, padding: const EdgeInsets.symmetric(horizontal: 14), child: Center(widthFactor: 1, child: text)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Plain text button (accent), 48 hit; dims while pressed.
class TextAction extends StatelessWidget {
  const TextAction(this.label, {super.key, this.onPressed, this.color, this.size = 15, this.bold = false});
  final String label;
  final VoidCallback? onPressed;
  final Color? color;
  final double size;
  final bool bold;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(
      button: true,
      enabled: onPressed != null,
      label: label,
      excludeSemantics: true,
      child: Pressable(
        onTap: onPressed,
        focusRadius: 10,
        builder: (context, p) => ConstrainedBox(
          constraints: const BoxConstraints(minHeight: kHit, minWidth: kHit),
          child: Center(
            widthFactor: 1,
            child: Opacity(
              opacity: (onPressed == null ? 0.4 : 1) * (1 - 0.4 * p),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text(label, maxLines: 1, style: TextStyle(fontSize: size, color: color ?? c.accent, fontWeight: bold ? FontWeight.w500 : FontWeight.w400)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A round icon button. Plain by default (the icon on whatever surface it sits on; pressing shows a well disc behind it);
/// [ceramic] makes it the 44 dp ceramic disc of the top bar (MAT-02), which the editor and the page bars adopt page by page.
class DIconButton extends StatelessWidget {
  const DIconButton(this.icon, {super.key, required this.label, this.onPressed, this.color, this.size = 24, this.pressed, this.bg, this.ceramic = false});
  final DI icon;

  /// Semantics label (every icon button needs a text label).
  final String label;
  final VoidCallback? onPressed;
  final Color? color;
  final double size;

  /// Toggle state (aria-pressed); null = not a toggle.
  final bool? pressed;
  final Color? bg;
  final bool ceramic;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final enabled = onPressed != null;
    return Semantics(
      button: true,
      toggled: pressed,
      enabled: enabled,
      label: label,
      excludeSemantics: true,
      child: Pressable(
        onTap: onPressed,
        focusRadius: 22,
        focusInset: const EdgeInsets.all(2),
        builder: (context, p) {
          final glyph = DIcon(icon, size: size, color: color ?? c.text);
          return SizedBox(
            width: kHit,
            height: kHit,
            child: Center(
              child: Opacity(
                opacity: enabled ? 1 : 0.4,
                child: ceramic
                    ? SizedBox(width: 44, height: 44, child: CeramicSurface(radius: 22, press: p, child: Center(child: glyph)))
                    : Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: bg ?? c.ceramic.wellTop.withValues(alpha: p),
                          shape: BoxShape.circle,
                        ),
                        alignment: Alignment.center,
                        child: glyph,
                      ),
              ),
            ),
          );
        },
      ),
    );
  }
}

// ---------------------------------------------------------------- chips / segmented / switch / checkbox

/// Filter chip: 36 high, radius 14. Unselected sits in a well; selected is tertiary glaze (and keeps a check mark, so selection is
/// not colour alone).
class FilterChip32 extends StatelessWidget {
  const FilterChip32(this.label, {super.key, required this.selected, this.onTap, this.leading});
  final String label;
  final bool selected;
  final VoidCallback? onTap;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final ink = selected ? c.glaze.on.ink : c.text2;
    return Semantics(
      button: true,
      toggled: selected,
      label: label,
      excludeSemantics: true,
      child: Pressable(
        onTap: onTap,
        focusRadius: MatRadii.chip,
        focusInset: const EdgeInsets.symmetric(vertical: 6),
        builder: (context, p) => ConstrainedBox(
          constraints: const BoxConstraints(minHeight: kHit),
          child: Center(
            child: SizedBox(
              height: 36,
              child: pressTransform(
                p,
                1,
                0.97,
                Stack(fit: StackFit.passthrough, children: [
                  Positioned.fill(child: CeramicWell(radius: MatRadii.chip, press: p, moves: false)),
                  GlazeFill(
                    tones: c.glaze.on,
                    radius: MatRadii.chip,
                    on: selected,
                    press: p,
                    moves: false,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      if (selected) ...[DIcon(DI.check, size: 16, color: ink, stroke: 2.4), const SizedBox(width: 6)],
                      if (leading != null) ...[leading!, const SizedBox(width: 6)],
                      Text(label, style: T.small(ink, w: FontWeight.w500)),
                    ]),
                  ),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Segmented control: a well (radius 16) with a raised block (radius 13, 3 dp in) that slides to the chosen cell along the brush
/// curve, leaving a dry-brush trail.
class DSegmented extends StatelessWidget {
  const DSegmented({super.key, required this.labels, required this.index, required this.onChanged, this.semanticsLabel});
  final List<String> labels;
  final int index;
  final ValueChanged<int> onChanged;
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(
      label: semanticsLabel,
      container: true,
      child: SizedBox(
        height: 40,
        child: Stack(children: [
          const Positioned.fill(child: _SegTrack()),
          Positioned.fill(child: BrushIndicator(count: labels.length, index: index, radius: MatRadii.segmentItem)),
          Padding(
            padding: const EdgeInsets.all(MatRadii.segmentGap),
            child: Row(children: [
              for (var i = 0; i < labels.length; i++)
                Expanded(
                  child: Semantics(
                    inMutuallyExclusiveGroup: true,
                    checked: i == index,
                    label: labels[i],
                    excludeSemantics: true,
                    child: Pressable(
                      onTap: () => onChanged(i),
                      focusRadius: MatRadii.segmentItem,
                      delayInScrollable: false,
                      builder: (context, p) => pressTransform(
                        p,
                        1,
                        0.97,
                        Center(
                          // a long label (S-Log3, or the large system text) shrinks to the segment instead of overflowing
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(labels[i],
                                maxLines: 1,
                                style: T.small(i == index ? c.ceramic.raisedText : c.text2, w: i == index ? FontWeight.w600 : FontWeight.w500)),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ]),
          ),
        ]),
      ),
    );
  }
}

class _SegTrack extends StatelessWidget {
  const _SegTrack();
  @override
  Widget build(BuildContext context) => const CeramicWell(radius: MatRadii.segment);
}

/// Switch: a well track (48 x 28), tertiary glaze when on, a white-ceramic knob (22) that glides 0.26 s along the brush curve.
class DSwitch extends StatefulWidget {
  const DSwitch({super.key, required this.value, required this.onChanged, this.label});
  final bool value;
  final ValueChanged<bool> onChanged;
  final String? label;

  @override
  State<DSwitch> createState() => _DSwitchState();
}

class _DSwitchState extends State<DSwitch> with SingleTickerProviderStateMixin {
  late final BrushGlide _pos = BrushGlide(this, value: widget.value ? 1 : 0, duration: MatMotion.switchKnob);

  @override
  void didUpdateWidget(DSwitch old) {
    super.didUpdateWidget(old);
    if (old.value != widget.value) _pos.glideTo(widget.value ? 1 : 0, reduceMotion: MediaQuery.maybeDisableAnimationsOf(context) ?? false);
  }

  @override
  void dispose() {
    _pos.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(
      label: widget.label,
      toggled: widget.value,
      container: true,
      excludeSemantics: true,
      onTap: () => widget.onChanged(!widget.value),
      child: Pressable(
        onTap: () => widget.onChanged(!widget.value),
        focusRadius: MatRadii.chip,
        focusInset: const EdgeInsets.symmetric(vertical: 8),
        builder: (context, p) => HitBox(
          minWidth: 48,
          minHeight: 44,
          child: SizedBox(
            width: 48,
            height: 28,
            child: Stack(children: [
              const Positioned.fill(child: CeramicWell(radius: 14)),
              Positioned.fill(child: GlazeFill(tones: c.glaze.on, radius: 14, on: widget.value, thin: true)),
              AnimatedBuilder(
                animation: _pos,
                builder: (context, _) => Positioned(left: 3 + _pos.value * 20, top: 3, child: CeramicKnob(diameter: 22, press: p)),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Checkbox 22 x 22: a well square; tertiary glaze with a check when on.
class DCheckbox extends StatelessWidget {
  const DCheckbox({super.key, required this.value, this.size = 22});
  final bool value;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return SizedBox(
      width: size,
      height: size,
      child: Stack(children: [
        const Positioned.fill(child: CeramicWell(radius: 7)),
        Positioned.fill(
          child: GlazeFill(
            tones: c.glaze.on,
            radius: 7,
            on: value,
            thin: true,
            child: value ? Center(child: DIcon(DI.check, size: size - 6, color: c.glaze.on.ink, stroke: 3.4)) : null,
          ),
        ),
      ]),
    );
  }
}

/// Selection circle on thumbnails (right-top): a small opaque tertiary-glaze circle with the number when selected (media.md), 35 %
/// black when not. The white 2 dp ring stays: it separates the circle from any photo.
class SelectDot extends StatelessWidget {
  const SelectDot({super.key, required this.number, this.size = 24});
  final int number; // 0 = unselected
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final on = number > 0;
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: on ? null : c.badge(Fx.overlay35),
        gradient: on ? LinearGradient(begin: const Alignment(-0.342, -0.94), end: const Alignment(0.342, 0.94), colors: c.glaze.on.stops) : null,
        border: Border.all(color: Colors.white, width: 2),
      ),
      // the number keeps the disc's size at any text size (the selection count is read in the bar and by the screen reader)
      child: on ? Text('$number', textScaler: TextScaler.noScaling, style: TextStyle(color: c.glaze.on.ink, fontSize: size * .5, fontWeight: FontWeight.w600)) : null,
    );
  }
}

// ---------------------------------------------------------------- misc

/// Status dot with fixed size and an optional white ring.
class Dot extends StatelessWidget {
  const Dot(this.color, {super.key, this.size = 10, this.ring = false, this.hollow = false});
  final Color color;
  final double size;
  final bool ring;
  final bool hollow;

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: hollow ? Fx.overlay35 : color,
          shape: BoxShape.circle,
          border: ring || hollow ? Border.all(color: Colors.white, width: hollow ? 2 : 1.5) : null,
        ),
      );
}

/// The "changed" mark: a red-glaze dot, no white ring (color.md 1.3). 6 dp on a category icon, 8 dp on a photo tile.
class ChangedDot extends StatelessWidget {
  const ChangedDot({super.key, this.size = 6});
  final double size;

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: LinearGradient(begin: const Alignment(-0.342, -0.94), end: const Alignment(0.342, 0.94), colors: context.c.changedGlaze),
        ),
      );
}

/// Linear progress bar (determinate), height 4 / 6: a thin well with a primary-glaze fill.
class DProgress extends StatelessWidget {
  const DProgress(this.value, {super.key, this.height = 4});
  final double value;
  final double height;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(
      label: '进度',
      value: '${(value * 100).round()}%',
      child: SizedBox(
        height: height,
        child: Stack(children: [
          Positioned.fill(child: MatSurface(radius: height / 2, look: CeramicLook.wellThin(c), smooth: false, outline: c.highContrast ? c.text : null)),
          Positioned.fill(
            child: FractionallySizedBox(
              alignment: Alignment.centerLeft,
              widthFactor: value.clamp(0.0, 1.0),
              child: GlazeFill(tones: c.glaze.action, radius: height / 2, thin: true, smooth: false),
            ),
          ),
        ]),
      ),
    );
  }
}

/// Rotating spinner (3/4 arc). Static when reduced motion is requested.
class Spinner extends StatefulWidget {
  const Spinner({super.key, this.size = 18, this.color});
  final double size;
  final Color? color;
  @override
  State<Spinner> createState() => _SpinnerState();
}

class _SpinnerState extends State<Spinner> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(seconds: 1));
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduce = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduce) {
      _c.stop();
      _started = false;
    } else if (!_started) {
      _c.repeat();
      _started = true;
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RotationTransition(
      turns: _c, child: DIcon(DI.spinner, size: widget.size, color: widget.color ?? Colors.white));
}
