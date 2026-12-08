// The control surfaces of the fold layouts (docs/design/foldables.md): the histogram card, the workbench of the near-square window (the
// info half and the work half), the column beside a portrait photo, and the category grid. Everything inside is the phone panel's own
// pieces: the header (title, readout, 复位, 分项), the body (strength strip and pad, the film map, 分项, the complex editors, 裁切's chips and
// ruler, 局部's cards), the chips. Nothing is forked.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals;

import '../../editor/fold_layout.dart';
import '../../editor/editor_motion.dart';
import '../../editor/window_manager.dart' show Hand;
import '../../model/params.dart';
import '../../theme/tokens.dart';
import 'editor_controller.dart';
import 'local_panel.dart' show LocalHeader, LocalToolStrip, localToolsShown, toolStripH;
import 'pad_dock.dart' show DockItem, padDockH, DockRow;
import 'pad_panel.dart';

/// A fold layout always has a category open (the first one when nothing is).
void foldSync(EditorController ctl) {
  if (ctl.wm.focused == null) ctl.showCategory(EGroup.light);
}

/// Lines 局部's header holds under the title row at [width] (the area chips, the 光线 / 颜色 / 质地 switch): the info card has to make room.
int foldHeaderLines(EditorController ctl, double width, double textScale) =>
    ctl.wm.focused?.group == EGroup.local ? LocalHeader.belowLinesFor(ctl.local, width, textScale) : 0;

BoxDecoration foldCard(DC c) => BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(Rd.panel), border: Border.all(color: c.sep), boxShadow: Fx.shadowPanel);

/// The histogram of the rendered photo: a soft filled area on the panel's own ground.
class HistogramCard extends StatelessWidget {
  const HistogramCard({super.key, required this.ctl});
  final EditorController ctl;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return ListenableBuilder(
        listenable: Listenable.merge([ctl.app.editTick, ctl.engine]),
        builder: (context, _) {
          // A pending native analysis is not a uniform distribution. Keep this distinction
          // local to drawing; classification continues to use its existing analysis API.
          final hist = ctl.engine.live ? ctl.engine.analysis?.hist : ctl.analysis().hist;
          return DecoratedBox(
            key: const ValueKey('histogram'),
            decoration: BoxDecoration(color: c.bg, borderRadius: BorderRadius.circular(Rd.block)),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(Rd.block),
              child: _HistogramPlot(hist: hist),
            ),
          );
        },
    );
  }
}

class _HistogramPlot extends StatefulWidget {
  const _HistogramPlot({required this.hist});
  final List<double>? hist;
  @override State<_HistogramPlot> createState() => _HistogramPlotState();
}

class _HistogramPlotState extends State<_HistogramPlot> with SingleTickerProviderStateMixin {
  late final AnimationController motion;
  List<double> from = [], to = [];
  Timer? pendingLabel;
  bool showPending = false;
  bool get reduced => (MediaQuery.maybeDisableAnimationsOf(context) ?? false) || (MediaQuery.maybeOf(context)?.accessibleNavigation ?? false);

  static List<double> heights(List<double> values) {
    final ceiling = histogramCeiling(values);
    return values.map((value) => ceiling > 0 ? (value / ceiling).clamp(0.0, 1.0) : 0.0).toList();
  }

  List<double> get visible {
    if (motion.value == 1) return to;
    final t = EditorMotion.curve.transform(motion.value);
    return List.generate(to.length, (i) {
      final start = i < from.length ? from[i] : 0.0;
      return start + (to[i] - start) * t;
    });
  }

  @override void initState() {
    super.initState();
    motion = AnimationController(vsync: this, duration: EditorMotion.small, value: 1);
    from = to = widget.hist == null ? [] : heights(widget.hist!);
    _delayPendingLabel();
  }

  void _delayPendingLabel() {
    pendingLabel?.cancel();
    showPending = false;
    if (widget.hist == null) {
      pendingLabel = Timer(const Duration(milliseconds: 400), () {
        if (mounted && widget.hist == null) setState(() => showPending = true);
      });
    }
  }

  @override void didChangeDependencies() {
    super.didChangeDependencies();
    if (reduced) { motion.stop(); motion.value = 1; }
  }

  @override void didUpdateWidget(_HistogramPlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    final values = widget.hist;
    if ((oldWidget.hist == null) != (values == null)) _delayPendingLabel();
    if (values == null) {
      if (oldWidget.hist != null) {
        from = to = visible;
        motion.stop(); motion.value = 1;
      }
      return;
    }
    final next = heights(values);
    if (listEquals(next, to)) return;
    from = visible;
    to = next;
    if (from.isEmpty || reduced) {
      from = to;
      motion.stop(); motion.value = 1;
    } else {
      motion.forward(from: 0);
    }
  }

  @override void dispose() { pendingLabel?.cancel(); motion.dispose(); super.dispose(); }

  @override Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(label: widget.hist == null ? '直方图，更新中' : '直方图', image: true,
      child: Stack(fit: StackFit.expand, children: [
        AnimatedBuilder(animation: motion, builder: (context, _) => CustomPaint(
          painter: _HistPainter(visible, c.histFill, c.sep), child: const SizedBox.expand())),
        if (showPending) Positioned(top: 4, right: 6, child: ExcludeSemantics(
          child: Text('更新中', style: TextStyle(fontSize: 12, color: c.text2)))),
      ]));
  }
}

/// The height the histogram is scaled to: the tallest bin that is not an end bin, so a pile-up at the black or white end (clipping) does not
/// flatten the rest into a line. The end bins that exceed it are drawn cut off at the top. All mass at the ends: the tallest bin.
double histogramCeiling(List<double> h) {
  if (h.length < 3) return h.fold<double>(0, math.max);
  final inner = h.sublist(1, h.length - 1).fold<double>(0, math.max);
  final all = h.fold<double>(0, math.max);
  return inner > all * 0.02 ? inner : all;
}

class _HistPainter extends CustomPainter {
  const _HistPainter(this.hist, this.fill, this.grid);
  final List<double> hist;
  final Color fill, grid;

  @override
  void paint(Canvas canvas, Size size) {
    final g = Paint()..color = grid..strokeWidth = 1;
    for (var i = 1; i < 4; i++) {
      canvas.drawLine(Offset(size.width * i / 4, 0), Offset(size.width * i / 4, size.height), g);
    }
    if (hist.length < 2 || !hist.any((height) => height > 0)) return;
    final area = Path()..moveTo(0, size.height);
    for (var i = 0; i < hist.length; i++) {
      area.lineTo(i / (hist.length - 1) * size.width, size.height - hist[i] * size.height * 0.92);
    }
    area
      ..lineTo(size.width, size.height)
      ..close();
    canvas.drawPath(area, Paint()..color = fill);
  }

  @override
  bool shouldRepaint(_HistPainter o) => o.hist != hist || o.fill != fill || o.grid != grid;
}

/// The five categories as the dock's own items (icon over word, [DockItem]) in one row, for the column: the same item as the phone's
/// dock and the workbench's category row, a tap behaves as on the phone; only the press-and-hold popup is left out (it has no place to rise from
/// here: the pad is on the card).
class FoldCatGrid extends StatelessWidget {
  const FoldCatGrid({super.key, required this.ctl});
  final EditorController ctl;

  @override
  Widget build(BuildContext context) {
    final dh = padDockH(MediaQuery.textScalerOf(context).scale(15) / 15);
    return ListenableBuilder(
      listenable: Listenable.merge([ctl.wm, ctl.app.editTick, ctl.local]),
      builder: (context, _) => SizedBox(
        height: dh,
        child: DockRow(ctl: ctl, itemKey: (g) => ValueKey('fold-cat-${g.name}'), holdToAdjust: false),
      ),
    );
  }
}

/// Histogram card above the open category's header: the left half of the workbench and the top of the column. With little height the
/// histogram gives way and the header (which never shrinks) stays.
class FoldInfo extends StatelessWidget {
  const FoldInfo({super.key, required this.ctl, required this.textScale, this.linesWidth, this.headerOnly = false});
  final EditorController ctl;
  final double textScale;

  /// The width 局部's header lines are laid out for (null: the card's own).
  final double? linesWidth;

  /// Only the title row and what hangs under it, no histogram (the column, when 局部's lines leave no room for one).
  final bool headerOnly;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([ctl.wm, ctl.edits, ctl.editingRow]),
      builder: (context, _) {
        final g = ctl.wm.focused?.group ?? EGroup.light;
        if (linesWidth != null) ctl.local.headerInnerW = linesWidth;
        final header = PanelHeaderOf(ctl: ctl, group: g, side: true, textScale: textScale);
        return LayoutBuilder(builder: (context, cons) {
          final lines = g == EGroup.local ? LocalHeader.belowLinesFor(ctl.local, ctl.local.headerInnerW ?? cons.maxWidth - 2 * Sp.l, textScale) : 0;
          final headerH = PanelHeader.heightOf(textScale: textScale, side: true, subTappable: true, lines: lines);
          final room = cons.maxHeight - headerH - Sp.s;
          if (headerOnly) return Padding(padding: const EdgeInsets.only(top: Sp.s), child: header);
          if (room < Sp.m + Sp.xs + 24) return SingleChildScrollView(physics: const ClampingScrollPhysics(), child: Padding(padding: const EdgeInsets.only(top: Sp.s), child: header));
          // the title row and its readout sit directly under the categories; the histogram takes the height that is left, down to the
          // card's bottom margin, so no empty band stands under the readout (step C: a fixed header above a flexible plot)
          return Column(children: [
            const SizedBox(height: Sp.xs),
            header,
            Expanded(child: Padding(padding: const EdgeInsets.fromLTRB(Sp.l, Sp.xs, Sp.l, Sp.m), child: HistogramCard(ctl: ctl))),
          ]);
        });
      },
    );
  }
}

/// The strength strip and the pad (or the film map, 分项, 裁切's chips, 局部's cards) of the open category: the right half of the workbench.
class FoldWork extends StatelessWidget {
  const FoldWork({super.key, required this.ctl});
  final EditorController ctl;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([ctl.wm, ctl.edits, ctl.editingRow]),
      builder: (context, _) => PanelBodyOf(ctl: ctl, group: ctl.wm.focused?.group ?? EGroup.light, side: false),
    );
  }
}

/// The workbench under a landscape photo: the info half and the work half, the fold (or the plain gap) between them where no control sits.
/// [plan] holds the two rectangles in window coordinates; this widget is laid out over the whole window.
class FoldBench extends StatelessWidget {
  const FoldBench({super.key, required this.ctl, required this.plan, required this.textScale});
  final EditorController ctl;
  final FoldPlan plan;
  final double textScale;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    Widget card(Key k, Rect r, Widget child) => Positioned.fromRect(
          rect: r,
          child: Container(key: k, decoration: foldCard(c), clipBehavior: Clip.antiAlias, child: child),
        );
    return ListenableBuilder(
      listenable: ctl.wm,
      builder: (context, _) {
        // both cards keep the full height of the bench in every category (a card shrunk to its title row would leave a blank strip under it)
        final info = plan.info;
        return Stack(children: [
          card(const ValueKey('fold-info'), info, Column(children: [
            FoldCatGrid(ctl: ctl),
            Expanded(child: FoldInfo(ctl: ctl, textScale: textScale, linesWidth: plan.info.width - 2 * Sp.l)),
          ])),
          card(const ValueKey('fold-work'), plan.work, FoldWork(ctl: ctl)),
        ]);
      },
    );
  }
}

/// The column beside a portrait photo: histogram and title row on top, the five categories, then the strength strip and the pad (swapping
/// with 分项 in the same place), and a way to move the column to the other side. A horizontal fold across the column splits it in two
/// blocks with nothing in the band between.
class FoldColumn extends StatelessWidget {
  const FoldColumn({super.key, required this.ctl, required this.plan, required this.textScale, required this.hand, required this.onSwap});
  final EditorController ctl;
  final FoldPlan plan;
  final double textScale;
  final Hand hand;
  final VoidCallback onSwap;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final r = plan.controls;
    // drag the column's top handle toward the other side to move it there
    Widget withHandle(Widget child) {
      var dx = 0.0;
      return Stack(children: [
        child,
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: 48,
          child: Semantics(
            label: '拖到另一边',
            child: GestureDetector(
              key: const ValueKey('fold-swap'),
              behavior: HitTestBehavior.translucent,
              onHorizontalDragStart: (_) => dx = 0,
              onHorizontalDragUpdate: (d) => dx += d.delta.dx,
              onHorizontalDragEnd: (_) {
                if (hand == Hand.right ? dx < -48 : dx > 48) onSwap();
              },
              child: Align(
                alignment: Alignment.topCenter,
                child: Padding(padding: const EdgeInsets.only(top: 6), child: Container(width: 36, height: 4, decoration: BoxDecoration(color: c.sep, borderRadius: BorderRadius.circular(2)))),
              ),
            ),
          ),
        ),
      ]);
    }

    // one row of five: the column is at least wide enough for five 48 dp items inside a 4 dp inset (kColumnMin)
    final cats = Padding(padding: const EdgeInsets.fromLTRB(Sp.xs, 0, Sp.xs, Sp.xs), child: FoldCatGrid(ctl: ctl));
    final catsH = padDockH(textScale) + Sp.xs;
    // the handle (drag to the other side) has its own band above the histogram
    final histogram = Padding(padding: const EdgeInsets.fromLTRB(Sp.l, 16, Sp.l, Sp.xs), child: HistogramCard(ctl: ctl));
    // The hierarchy reads top to bottom: the histogram, the five categories (level 1), then the open category's own header (title, readout,
    // 复位, 分项, and 局部's area chips with the 光线 / 颜色 / 质地 switch, or 成像's stock chip), then the strength strip and the pad (or what
    // swaps with it). The header has its natural height: the readout keeps its own line.
    Widget header({bool hist = false}) => ListenableBuilder(
          listenable: Listenable.merge([ctl.wm, ctl.edits, ctl.editingRow, ctl.local]),
          builder: (context, _) {
            final g = ctl.wm.focused?.group ?? EGroup.light;
            ctl.local.headerInnerW = r.width - 2 * Sp.l;
            return Padding(padding: const EdgeInsets.only(top: Sp.xs), child: PanelHeaderOf(ctl: ctl, group: g, side: true, textScale: textScale));
          },
        );
    // the histogram gives way when the rest leaves it too little (its height is a share of what the fixed rows leave)
    Widget upperRows(double height, {required bool withHeader}) => ListenableBuilder(
          listenable: Listenable.merge([ctl.wm, ctl.edits, ctl.editingRow, ctl.local]),
          builder: (context, _) {
            final lines = foldHeaderLines(ctl, r.width - 2 * Sp.l, textScale);
            final headerMax = PanelHeader.heightOf(textScale: textScale, side: true, subTappable: true, lines: lines) + Sp.xs;
            final room = height - catsH - (withHeader ? headerMax : 0) - (withHeader ? 220 : 0);
            return Column(children: [
              if (room >= 56) Expanded(flex: 2, child: histogram) else const SizedBox(height: 16),
              cats,
              if (withHeader) header(),
              if (withHeader) Expanded(flex: room >= 56 ? 5 : 1, child: FoldWork(ctl: ctl)),
            ]);
          },
        );
    if (plan.low) return _low(context, c, r, withHandle);
    final split = plan.split;
    if (split == null) {
      return Positioned.fromRect(
        rect: r,
        child: Container(
          key: const ValueKey('fold-column'),
          decoration: foldCard(c),
          clipBehavior: Clip.antiAlias,
          child: withHandle(upperRows(r.height, withHeader: true)),
        ),
      );
    }
    final topH = (split.$1 - r.top).clamp(0.0, r.height).toDouble();
    final lowTop = split.$2;
    return Stack(children: [
      Positioned(left: r.left, top: r.top, width: r.width, height: topH, child: Container(key: const ValueKey('fold-column'), decoration: foldCard(c), clipBehavior: Clip.antiAlias, child: withHandle(upperRows(topH, withHeader: false)))),
      Positioned(
        left: r.left,
        top: lowTop,
        width: r.width,
        height: math.max(0.0, r.bottom - lowTop),
        child: Container(key: const ValueKey('fold-column-low'), decoration: foldCard(c), clipBehavior: Clip.antiAlias, child: Column(children: [header(), Expanded(child: FoldWork(ctl: ctl))])),
      ),
    ]);
  }

  /// The column of a wide, low window (a slab phone held in landscape). Every row keeps its natural height, in this order of priority when
  /// the height runs short: the pad (at least [kPadMinH]), the title row, the five categories; the histogram is dropped first, the
  /// two-line title row (readout on its own line) gives way to the one-line one next. If even that does not fit (large text) the
  /// column scrolls. 局部's tool strip stands between the title row and the pad: nothing interactive is left under the photo.
  Widget _low(BuildContext context, DC c, Rect r, Widget Function(Widget) withHandle) {
    return Positioned.fromRect(
      rect: r,
      child: Container(
        key: const ValueKey('fold-column'),
        decoration: foldCard(c),
        clipBehavior: Clip.antiAlias,
        child: withHandle(ListenableBuilder(
          listenable: Listenable.merge([ctl.wm, ctl.edits, ctl.editingRow, ctl.local, ctl.app.editTick]),
          builder: (context, _) => LayoutBuilder(builder: (context, cons) {
            final g = ctl.wm.focused?.group ?? EGroup.light;
            final innerW = r.width - 2 * Sp.l;
            ctl.local.headerInnerW = innerW;
            final lines = foldHeaderLines(ctl, innerW, textScale);
            final strip = g == EGroup.local && localToolsShown(ctl);
            final stripH = strip ? toolStripH(r.width - 16) : 0.0;
            const handleBand = 10.0;
            final catsH = padDockH(textScale);
            final bodyMin = kPadLowMinH + kPanelTopGap + kPanelBottomPad;
            final sideH = PanelHeader.heightOf(textScale: textScale, side: true, subTappable: true, lines: lines) + Sp.xs;
            final compH = PanelHeader.heightOf(textScale: textScale, side: false, lines: lines);
            final h = cons.maxHeight;
            final fixed = handleBand + catsH + stripH;
            final side = h - fixed - sideH >= bodyMin;
            final hdrH = side ? sideH : compH;
            final room = h - fixed - hdrH - bodyMin;
            // the histogram block: 16 above (the swap handle's band), the card, 4 below
            final histBlock = room >= 80 ? math.min(room, 112.0) : 0.0;
            final scrolls = room < 0;
            final rows = <Widget>[
              if (histBlock > 0)
                SizedBox(height: histBlock + handleBand, child: Padding(padding: const EdgeInsets.fromLTRB(Sp.l, 16, Sp.l, Sp.xs), child: HistogramCard(ctl: ctl)))
              else
                const SizedBox(height: handleBand),
              Padding(padding: const EdgeInsets.symmetric(horizontal: Sp.xs), child: FoldCatGrid(ctl: ctl)),
              Padding(padding: EdgeInsets.only(top: side ? Sp.xs : 0), child: PanelHeaderOf(ctl: ctl, group: g, side: side, textScale: textScale)),
              if (strip) SizedBox(height: stripH, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 8), child: LocalToolStrip(ctl: ctl))),
            ];
            final work = FoldWork(ctl: ctl);
            if (scrolls) {
              return SingleChildScrollView(physics: const ClampingScrollPhysics(), child: Column(children: [...rows, SizedBox(height: bodyMin, child: work)]));
            }
            return Column(children: [...rows, Expanded(child: work)]);
          }),
        )),
      ),
    );
  }
}
