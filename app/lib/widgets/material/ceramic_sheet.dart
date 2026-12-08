// Floating ceramic layers (docs/design/ui/components/panels.md): panels, bottom sheets, dialogs and menus are ceramic with smooth
// corners, inset from the screen edge (8 dp) with all four corners round, concentric with what they hold.
import 'package:flutter/material.dart';

import '../../theme/tokens.dart';
import 'ceramic.dart';
import 'press.dart';

/// A floating ceramic layer. [radius] 34 for panels, sheets and dialogs, 22 for menus; [margin] is the distance from the screen edge
/// (8 on a phone, plus the safe area, which the caller adds).
class CeramicSheet extends StatelessWidget {
  const CeramicSheet({super.key, this.radius = MatRadii.panel, this.margin = EdgeInsets.zero, this.padding = EdgeInsets.zero, required this.child});
  final double radius;
  final EdgeInsetsGeometry margin, padding;
  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
        padding: margin,
        child: CeramicSurface(radius: radius, padding: padding, child: child),
      );
}

/// A menu row: 44 high, radius 16 (concentric inside a menu of radius 22 and padding 6); pressing sinks it into the menu
/// (motion.md 1: a cell in a well sinks 1 dp, 97 %).
class CeramicMenuItem extends StatelessWidget {
  const CeramicMenuItem({super.key, required this.label, this.onTap, this.danger = false, this.leading, this.sub});
  final String label;

  /// A second line under the label, small, in the secondary ink (the scope of an action).
  final String? sub;
  final VoidCallback? onTap;

  /// Destructive items go last and are danger-coloured text (no icon colour change, no fill).
  final bool danger;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(
      button: true,
      label: sub == null ? label : '$label，$sub',
      enabled: onTap != null,
      excludeSemantics: true,
      child: Pressable(
        onTap: onTap,
        focusRadius: MatRadii.menuItem,
        builder: (context, p) => pressTransform(
          p,
          1,
          0.97,
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: DecoratedBox(
              decoration: BoxDecoration(color: c.ceramic.wellTop.withValues(alpha: p), borderRadius: BorderRadius.circular(MatRadii.menuItem)),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(children: [
                  if (leading != null) ...[leading!, const SizedBox(width: 12)],
                  Expanded(
                    child: Padding(
                      padding: EdgeInsets.symmetric(vertical: sub == null ? 0 : 7),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                      Text(label, style: T.body(danger ? c.danger : c.text)),
                      if (sub != null) Text(sub!, style: T.cap(c.text2)),
                    ]),
                    ),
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
