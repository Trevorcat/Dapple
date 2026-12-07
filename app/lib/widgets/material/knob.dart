// The white-ceramic knob (docs/design/ui/material.md 1.2; MAT-03 0.3.2): no outline; a hair of shade hugging it, a contact shadow and
// a soft drop keep it legible on the brightest track. Used by the slider, the switch and the pad handle.
import 'package:flutter/material.dart';

import '../../theme/tokens.dart';
import 'inset_shadow.dart';

class CeramicKnob extends StatelessWidget {
  const CeramicKnob({super.key, this.diameter = 22, this.press = 0});
  final double diameter;

  /// 0..1: the knob sinks 1 dp and its drop shadow tightens while pressed.
  final double press;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final cer = c.ceramic;
    final t = press.clamp(0.0, 1.0);
    final shadows = c.dark ? Ceramic.knobShadowDark : Ceramic.knobShadowLight;
    return Transform.translate(
      offset: Offset(0, t),
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: c.highContrast ? null : LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [cer.knobTop, cer.knobBottom]),
          color: c.highContrast ? cer.knobTop : null,
          border: c.highContrast ? Border.all(color: c.text) : null,
          boxShadow: t == 0 ? shadows : [for (final s in shadows) BoxShadow(color: s.color.withValues(alpha: s.color.a * (1 - 0.4 * t)), blurRadius: s.blurRadius, spreadRadius: s.spreadRadius, offset: s.offset)],
        ),
        child: SizedBox(
          width: diameter,
          height: diameter,
          child: CustomPaint(
            foregroundPainter: InsetShadowPainter(
              shape: const CircleBorder(),
              shadows: [
                const InsetShadow(Color(0xFFFFFFFF), dy: 1),
                if (!c.dark) const InsetShadow(Color(0x295A503C), dy: -1.5, blur: 2),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
