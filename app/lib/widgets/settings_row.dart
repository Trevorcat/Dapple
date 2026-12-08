// The row of a settings card (docs/design/ui/components/lists-settings.md): the whole row is the hit area (52 dp and up), pressing
// sinks it into the card, one semantics node with its value. The card itself is a CeramicSurface with 6 dp inside (radius 26), so the row's
// pressed highlight is concentric (radius 20).
import 'package:flutter/material.dart';

import '../theme/tokens.dart';
import 'material/press.dart';

class SettingsRow extends StatelessWidget {
  const SettingsRow(this.title, {super.key, this.sub, this.trailing, this.leading, this.onTap, this.onLongPress});
  final String title;
  final String? sub;
  final Widget? trailing, leading;
  final VoidCallback? onTap, onLongPress;

  static const double radius = MatRadii.card - 6;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final body = Row(children: [
      if (leading != null) Padding(padding: const EdgeInsets.only(right: Sp.m), child: leading),
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Text(title, style: T.body17(c.text)),
          if (sub != null) Text(sub!, style: T.smallL(c.text2)),
        ]),
      ),
      ?trailing,
    ]);
    Widget cell(double p) => ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 52),
          child: DecoratedBox(
            decoration: BoxDecoration(color: c.ceramic.wellTop.withValues(alpha: p), borderRadius: BorderRadius.circular(radius)),
            child: Padding(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: Sp.s), child: body),
          ),
        );
    if (onTap == null && onLongPress == null) return cell(0);
    return MergeSemantics(
      child: Pressable(onTap: onTap, onLongPress: onLongPress, focusRadius: radius, builder: (context, p) => cell(p)),
    );
  }
}

/// A one-dp hairline between two rows of a card (inset like the rows).
class SettingsDivider extends StatelessWidget {
  const SettingsDivider({super.key});
  @override
  Widget build(BuildContext context) => Padding(padding: const EdgeInsets.symmetric(horizontal: 10), child: Container(height: 1, color: context.c.sep));
}
