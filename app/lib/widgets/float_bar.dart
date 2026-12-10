// The floating capsule of the home shell (docs/design/ui/components/selection.md, actions.md): the editor dock's own surface (a ceramic
// capsule, radius 30, 60 dp high). The tab bar is the dock again: the items sit in a well and one raised block slides to the current tab
// (370 ms + 60 ms per cell, brush curve, dry-brush trail). The selection bar has no well: its items are plain and the one main action
// (发布) is a primary glaze pill. The shell ends the pages above it ([floatBarReserve]), so no content, however short the window, sits under the bar;
// the pages end with [floatBarClearance] of air.
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/tokens.dart';
import 'icons.dart';
import 'material/brush.dart';
import 'material/ceramic.dart';
import 'material/glaze.dart';

/// Height of the capsule's items (the dock's), the gap between it and the bottom inset, the radius (the dock's).
const double kFloatBarH = 60, kFloatBarGap = 12, kFloatBarRadius = kFloatBarH / 2;

/// The capsule's and the dock's height at text scale [ts] (the one source): 60, taller when the 12 / 16 label grows with the system
/// text size (icon 24 + gap 2 + label + 18 of margin and air: 10 above the icon, 8 below the label at scale 1).
double capsuleH(double ts) => ts <= 1.0 ? kFloatBarH : 36 + 16 * ts;

const double _kTabPad = 5;

/// The height of the tab items inside the capsule's well (the capsule's own height less its padding).
double floatBarTabH(BuildContext context) => floatBarH(context) - 2 * _kTabPad;

/// The capsule's height at the system text size.
double floatBarH(BuildContext context) {
  final ts = MediaQuery.textScalerOf(context).scale(12) / 12;
  return capsuleH(ts);
}

/// The bottom edge the capsule stands on: the larger of the bottom inset and the system gesture inset (guidelines 15.6: nothing a finger
/// must reach sits where the system takes the touch).
double floatBarBase(BuildContext context) {
  final mq = MediaQuery.of(context);
  return math.max(mq.padding.bottom, mq.systemGestureInsets.bottom);
}

/// The band the shell keeps for the bar: the scrolling pages end above it, so nothing (a chip row, a section header) sits under the bar at rest.
double floatBarReserve(BuildContext context) => floatBarBase(context) + kFloatBarGap + floatBarH(context);

/// Air a page keeps at its own end, above the reserved band.
double floatBarClearance(BuildContext context) => Sp.l;

/// The capsule: centred above the bottom inset; the empty space beside it passes touches through to the page.
class FloatBar extends StatelessWidget {
  const FloatBar({super.key, required this.children, this.capsuleKey, this.tabIndex, this.tabWidth = 80});
  final List<Widget> children;

  /// A tab bar: the items sit in a well and the raised block stands under item [tabIndex] (the items then need [floatBarTabH]).
  final int? tabIndex;
  final double tabWidth;

  /// Key of the capsule itself (its rect is the visible bar; the widget's own box includes the inset and the gap).
  final Key? capsuleKey;

  @override
  Widget build(BuildContext context) {
    final bottom = floatBarBase(context);
    return Padding(
      padding: EdgeInsets.only(bottom: bottom + kFloatBarGap, left: Sp.l, right: Sp.l),
      child: Center(
        heightFactor: 1,
        child: tabIndex == null
            ? CeramicSurface(
                key: capsuleKey,
                radius: kFloatBarRadius,
                child: SizedBox(height: floatBarH(context), child: Row(mainAxisSize: MainAxisSize.min, children: children)),
              )
            : SizedBox(
                // the tab bar is the dock again: ONE well on the stage and one raised block in it (no capsule under the well)
                key: capsuleKey,
                height: floatBarH(context),
                width: tabWidth * children.length + 2 * _kTabPad,
                child: CeramicWell(
                  radius: kFloatBarRadius,
                  overChild: false,
                  child: Padding(
                    padding: const EdgeInsets.all(_kTabPad),
                    child: Stack(children: [
                      Positioned.fill(child: BrushIndicator(key: const ValueKey('nav-indicator'), count: children.length, index: tabIndex!, radius: kFloatBarRadius - _kTabPad, inset: 0)),
                      Row(children: children),
                    ]),
                  ),
                ),
              ),
      ),
    );
  }
}

/// One item of the capsule, drawn like a dock item: a 24 dp icon over a 12 / 16 word; the selected one on a tinted pill. [onTap] null = off.
class FloatBarItem extends StatelessWidget {
  const FloatBarItem({super.key, required this.label, required this.icon, this.selected = false, this.onTap, this.width = 80, this.semantics, this.primary = false, this.dimmed = false, this.tab = false});
  final String label;
  final DI icon;
  final bool selected;
  final VoidCallback? onTap;
  final double width;
  final String? semantics;

  /// The capsule's one main action (发布): the same icon-over-word item on a filled primary pill, at the same width as the others.
  final bool primary;

  /// Drawn as off but still tappable: the tap says why (合成 with fewer than two photos).
  final bool dimmed;

  /// An item of the tab bar: the raised block under it is drawn by the bar, so the item only changes its ink and weight.
  final bool tab;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final fg = primary ? c.glaze.action.ink : (tab ? (selected ? c.ceramic.raisedText : c.text2) : (selected ? c.text : c.text2));
    return Semantics(
      button: true,
      selected: selected,
      enabled: onTap != null,
      label: semantics ?? label,
      excludeSemantics: true,
      onTap: onTap,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Opacity(
          opacity: onTap == null || dimmed ? 0.4 : 1,
          child: SizedBox(
            width: width,
            height: tab ? floatBarTabH(context) : floatBarH(context),
            child: _pill(
              c,
              // the column sits 1 dp below the centre: 10 dp above the icon, 8 below the label
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(height: tab ? 0 : 2),
                  DIcon(icon, size: 24, color: fg, filled: (selected && !tab) || primary),
                  SizedBox(height: tab ? 0.5 : 2),
                  FittedBox(fit: BoxFit.scaleDown, child: Text(label, maxLines: 1, softWrap: false, style: T.cap(fg, w: selected || primary ? FontWeight.w600 : FontWeight.w400))),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The pill the item stands on: the primary glaze for the main action, nothing otherwise.
  Widget _pill(DC c, Widget column) => primary
      ? Padding(padding: const EdgeInsets.all(2), child: GlazeFill(tones: c.glaze.action, radius: kFloatBarH / 2 - 2, button: true, child: column))
      : (tab ? column : Padding(padding: const EdgeInsets.all(2), child: column)); // a tab item sits in the well, which is inset already
}
