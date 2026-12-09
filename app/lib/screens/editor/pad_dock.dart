// The category dock (guidelines 15.2.2): five items, 光线 颜色 成像 质地 局部, each a static line icon over its word. The same item
// ([DockItem]) stands in every layout: the phone's dock, the fold column and workbench rows. A category changed from
// its default carries a small accent dot at the icon's corner; 局部 shows its number of areas there instead. Nothing on the item moves
// while a value is dragged. A tap opens the panel; on the phone's dock a press-and-hold (or starting to drag on the item) pops the pad
// up above the dock and the drag moves the value relative to where it started; releasing closes the popup. 裁切 is not a category:
// its entry is the top bar's crop button (editor_overlays.dart).
import 'dart:async';

import 'package:flutter/material.dart';

import '../../model/pad_model.dart';
import '../../model/params.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart' show ChangedDot, kHit;
import '../../widgets/float_bar.dart' show capsuleH;
import '../../widgets/icons.dart';
import '../../widgets/material/brush.dart';
import '../../widgets/material/ceramic.dart';
import '../../widgets/material/smooth_shape.dart';
import 'editor_controller.dart';
import '../../model/local_pad.dart' show localStripPercent, localUiOf;
import 'pad_widgets.dart';

/// The dock's categories, in order.
const List<EGroup> padDockOrder = [EGroup.light, EGroup.color, EGroup.style, EGroup.effects, EGroup.local];

/// The word of a category.
String dockLabel(EGroup g) => g == EGroup.crop ? '裁切' : (g == EGroup.local ? '局部' : PadCatX.ofGroup(g)!.label);

/// The icon of a dock category (guidelines 8): sun, drop, three circles, a square of grain from fine to coarse, a frame with one part
/// marked.
DI dockIcon(EGroup g) => switch (g) {
      EGroup.light => DI.light,
      EGroup.color => DI.color,
      EGroup.style => DI.styles,
      EGroup.effects => DI.texture,
      EGroup.local => DI.local,
      _ => DI.crop,
    };

/// Hold time before the popup appears (a drag beyond [kHoldSlop] starts it at once).
const Duration kHoldDelay = Mo.hold;
const double kHoldSlop = 8;

class PadDock extends StatelessWidget {
  const PadDock({super.key, required this.ctl});
  final EditorController ctl;

  @override
  Widget build(BuildContext context) {
    final dh = padDockH(MediaQuery.textScalerOf(context).scale(15) / 15);
    // the dock IS the well, standing straight on the stage (prototype `.dock.well`): no ceramic capsule under it
    return ListenableBuilder(
      listenable: Listenable.merge([ctl.wm, ctl.app.editTick, ctl.hold, ctl.local]),
      builder: (context, _) => SizedBox(height: dh, child: DockRow(ctl: ctl, itemKey: (g) => ValueKey('dock-$g'))),
    );
  }
}

/// The dock's padding (well edge to raised block, all round) and corner radius; the block's radius is concentric (26 - 5 = 21).
const double kDockPad = 5, kDockRadius = 26;

/// The well of the five categories with the one raised indicator that slides under the current one (370 ms + 60 ms per cell, the
/// brush curve, a dry-brush trail behind it clipped to the well). The phone's dock and the fold layouts' category row are both this, so the
/// item is the same everywhere. Fills the size it is given; the items fill the width inside the padding, and only a window too narrow
/// for five 48 dp items scrolls.
class DockRow extends StatelessWidget {
  const DockRow({super.key, required this.ctl, required this.itemKey, this.holdToAdjust = true});
  final EditorController ctl;
  final Key Function(EGroup) itemKey;
  final bool holdToAdjust;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([ctl.wm, ctl.hold]),
      builder: (context, _) {
        // the held item takes the block with it while its pad is up; otherwise the open category has it
        final held = ctl.hold.value?.cat;
        var idx = held == null ? -1 : padDockOrder.indexWhere((g) => PadCatX.ofGroup(g) == held);
        if (idx < 0) idx = padDockOrder.indexWhere((g) => ctl.wm.windowOf(g) != null);
        final n = padDockOrder.length;
        return LayoutBuilder(builder: (context, cons) {
          final content = Stack(children: [
            Positioned.fill(
              child: AnimatedOpacity(
                opacity: idx < 0 ? 0 : 1,
                duration: const Duration(milliseconds: 150),
                child: BrushIndicator(key: const ValueKey('dock-indicator'), count: n, index: idx < 0 ? 0 : idx, radius: kDockRadius - kDockPad, inset: 0),
              ),
            ),
            Row(children: [
              for (final g in padDockOrder) Expanded(child: KeyedSubtree(key: itemKey(g), child: DockItem(ctl: ctl, group: g, holdToAdjust: holdToAdjust))),
            ]),
          ]);
          final scrolls = (cons.maxWidth - 2 * kDockPad) / n < kHit - 0.5;
          return CeramicWell(
            radius: kDockRadius,
            overChild: false,
            child: SmoothClip(
              radius: kDockRadius,
              child: Padding(
                padding: const EdgeInsets.all(kDockPad),
                child: scrolls ? SingleChildScrollView(scrollDirection: Axis.horizontal, child: SizedBox(width: kHit * n, child: content)) : content,
              ),
            ),
          );
        });
      },
    );
  }
}

/// Why a greyed dock category has nothing to show right now and what to do, one plain line; null when the category is not greyed
/// (nothing is said then).
String? dockDimReason(EditorController ctl, EGroup g) {
  if (g == EGroup.local) return ctl.edit.local.isEmpty ? '还没有区域，点「+」新建' : null;
  final pc = PadCatX.ofGroup(g);
  if (pc == null) return null;
  if (pc == PadCat.film && ctl.edit.film == null) return '还没有选成像，在面板里选一个';
  if (padViewOf(ctl.edit, pc, ctl.padCtx).a < 0.02) return '现在是 0，拖动盘面开始调整';
  return null;
}

class DockItem extends StatefulWidget {
  const DockItem({super.key, required this.ctl, required this.group, this.holdToAdjust = true});
  final EditorController ctl;
  final EGroup group;

  /// False where the hold popup has no place to rise from (the fold layouts' column): a tap still opens the category.
  final bool holdToAdjust;

  @override
  State<DockItem> createState() => _DockItemState();
}

class _DockItemState extends State<DockItem> {
  Timer? _timer;
  Offset _start = Offset.zero, _startGlobal = Offset.zero;
  bool _down = false, _holding = false;
  int? _pointer;

  EditorController get ctl => widget.ctl;
  PadCat? get cat => PadCatX.ofGroup(widget.group);

  @override
  void dispose() {
    _timer?.cancel();
    if (_holding) ctl.holdEnd();
    super.dispose();
  }

  void _begin() {
    final c = cat;
    if (c == null || !_down || _holding || !widget.holdToAdjust) return;
    _holding = true;
    ctl.holdBegin(c, _startGlobal.dx);
  }

  void _onDown(PointerDownEvent e) {
    if (_pointer != null) return;
    _pointer = e.pointer;
    _down = true;
    _holding = false;
    _start = e.position;
    _startGlobal = e.position;
    _timer?.cancel();
    if (cat != null && widget.holdToAdjust) _timer = Timer(kHoldDelay, _begin);
  }

  void _onMove(PointerMoveEvent e) {
    if (e.pointer != _pointer) return;
    final d = e.position - _start;
    if (!_holding && cat != null && widget.holdToAdjust && d.distance > kHoldSlop) {
      _timer?.cancel();
      _begin();
    }
    if (_holding) ctl.holdMove(d.dx, d.dy);
  }

  void _onUp(PointerEvent e, {required bool cancelled}) {
    if (e.pointer != _pointer) return;
    _pointer = null;
    _timer?.cancel();
    final wasHolding = _holding;
    _down = false;
    _holding = false;
    if (wasHolding) {
      ctl.holdEnd();
    } else if (!cancelled) {
      final why = dockDimReason(ctl, widget.group);
      ctl.openCategory(widget.group);
      // after the switch: a tab change clears the previous page's toast
      if (why != null) ctl.app.showToast(why);
    }
  }

  @override
  Widget build(BuildContext context) {
    final g = widget.group;
    final selected = ctl.wm.windowOf(g) != null;
    final pressed = ctl.hold.value?.cat == cat && cat != null;
    final on = selected || pressed;
    final label = dockLabel(g);
    final ed = ctl.edit;
    final pc = cat;
    final PadState s = pc == null ? PadState.centre : padViewOf(ed, pc, ctl.padCtx);
    final local = g == EGroup.local;
    final areas = ed.local;
    final la = local && !areas.isEmpty ? (areas.byId(ctl.local.selId ?? '') ?? areas.items.last) : null;
    // greyed: nothing to show yet (strength 0, no stock chosen, no area); a tap still opens it and says why
    final dim = local ? areas.isEmpty : pc != null && (s.a < 0.02 || (pc == PadCat.film && ed.film == null));
    final adjusted = pc != null && padCatAdjusted(ed, pc, ctl.padCtx);
    return Semantics(
      selected: on,
      button: true,
      label: local ? '$label${areas.isEmpty ? '' : '，${areas.length} 个区域'}${la == null ? '' : '，强度 ${localStripPercent(la, localUiOf(la).a).round()}%'}' : (pc == null ? label : '$label，${padReadout(pc, s, ctx: ctl.padCtx)}${adjusted ? '，已调整' : ''}${widget.holdToAdjust ? '，按住拖动直接调整' : ''}'),
      excludeSemantics: true,
      onTap: () => ctl.openCategory(g),
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _onDown,
        onPointerMove: _onMove,
        onPointerUp: (e) => _onUp(e, cancelled: false),
        onPointerCancel: (e) => _onUp(e, cancelled: true),
        child: DockItemFace(
          icon: dockIcon(g),
          label: label,
          on: on,
          dim: dim,
          changed: adjusted,
          count: local && !areas.isEmpty ? areas.length : null,
          iconKey: ValueKey('glyph-${pc?.name ?? g.name}'),
          markKey: ValueKey('dock-mark-${pc?.name ?? g.name}'),
        ),
      ),
    );
  }
}

/// What a dock item shows: the icon over the word; the current item's icon and word cross-fade from `text2` to the block's ink over
/// 200 ms (prototype `transition: color .2s`) while the block travels to it, the word going bold; greyed = the icon at 38 % (the word
/// stays readable). A category changed from its default carries the 7 dp red glaze dot at top 9, 9 dp right of the item's centre, which
/// scales in over 200 ms on (.2, .8, .3, 1) (it appears when the category becomes changed, and goes at once when it is reset) (the prototype's 9 dp is for a 22 dp icon; 10 dp here for the 24 dp icon); 局部 shows the number of areas at the icon's corner instead ([count]). Static: nothing in it
/// follows a value while it is dragged.
class DockItemFace extends StatelessWidget {
  const DockItemFace({super.key, required this.icon, required this.label, this.on = false, this.dim = false, this.changed = false, this.count, this.iconSize = 24, this.iconKey, this.markKey});
  final DI icon;
  final String label;
  final bool on, dim, changed;
  final int? count;
  final double iconSize;
  final Key? iconKey, markKey;

  static const Duration fade = Duration(milliseconds: 200);
  static const Curve dotCurve = Cubic(.2, .8, .3, 1);

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final k = iconSize / 24;
    final d = (MediaQuery.maybeDisableAnimationsOf(context) ?? false) ? Duration.zero : fade;
    return TweenAnimationBuilder<Color?>(
      tween: ColorTween(end: on ? c.ceramic.raisedText : c.text2),
      duration: d,
      builder: (context, fg0, _) {
        final fg = fg0 ?? c.text2;
        Widget? mark;
        if (count != null) {
          mark = Text('$count', key: markKey, maxLines: 1, textScaler: TextScaler.noScaling,
              style: _scaled(T.mini(fg, w: FontWeight.w600), k).copyWith(height: 1, fontFeatures: const [FontFeature.tabularFigures()]));
        }
        return Stack(alignment: Alignment.center, fit: StackFit.expand, children: [
          // the column sits 1 dp below the centre (10 dp above the icon, 8 below the label), as in the float bar
          Column(mainAxisAlignment: MainAxisAlignment.center, mainAxisSize: MainAxisSize.min, children: [
            SizedBox(height: 2 * k),
            SizedBox(
              width: iconSize,
              height: iconSize,
              child: Stack(clipBehavior: Clip.none, children: [
                Opacity(opacity: dim && !on ? 0.38 : 1, child: DIcon(icon, key: iconKey, size: iconSize, color: fg)),
                if (mark != null) Positioned(left: iconSize + k, top: -1 * k, child: mark),
              ]),
            ),
            SizedBox(height: 2 * k),
            // one line at any text size: a long word shrinks to the item rather than wrapping under it (text scale 2.0)
            FittedBox(fit: BoxFit.scaleDown, child: Text(label, maxLines: 1, softWrap: false, style: _scaled(T.cap(fg, w: on ? FontWeight.w600 : FontWeight.w400), k))),
          ]),
          if (count == null && changed)
            Positioned.fill(
              child: Align(
                alignment: Alignment.topCenter,
                child: Padding(
                  padding: EdgeInsets.only(top: 9 * k, left: 27 * k),
                  child: TweenAnimationBuilder<double>(
                    tween: Tween(begin: 0, end: 1),
                    duration: d,
                    curve: dotCurve,
                    builder: (context, s, dot) => Transform.scale(scale: s, child: dot),
                    child: ChangedDot(key: markKey, size: 7 * k),
                  ),
                ),
              ),
            ),
        ]);
      },
    );
  }
}

TextStyle _scaled(TextStyle s, double k) => k == 1 ? s : s.copyWith(fontSize: (s.fontSize ?? 12) * k);

/// Dock height: the prototype's 64 (the float bar's 60 plus 4: the block's 5 dp inset all round), taller when the label (12 / 16, guidelines 3.2)
/// grows with the system text size (the float bar's formula [capsuleH], plus the same 4).
double padDockH(double textScale) => capsuleH(textScale) + 4;

/// The popup above the dock while an item is held: the pad at full size, the photo stays where it is.
class HoldPopupLayer extends StatelessWidget {
  const HoldPopupLayer({super.key, required this.ctl, required this.dockTop, required this.screenW});
  final EditorController ctl;
  final double dockTop, screenW;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<HoldPopup?>(
      valueListenable: ctl.hold,
      builder: (context, h, _) {
        if (h == null) return const SizedBox.shrink();
        const side = 216.0;
        final left = (h.anchorX - side / 2).clamp(8.0, screenW - side - 8).toDouble();
        return Positioned(
          left: left,
          top: dockTop - 10 - side,
          width: side,
          height: side,
          child: IgnorePointer(
            child: CeramicSurface(
              key: const ValueKey('hold-popup'),
              radius: MatRadii.panel,
              padding: const EdgeInsets.all(MatRadii.panelGap),
              child: PadFace(ctl: ctl, cat: h.cat, interactive: false, presets: h.cat == PadCat.color),
            ),
          ),
        );
      },
    );
  }
}
