import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../editor/fold_layout.dart';
import '../../editor/window_manager.dart' show Hand;
import '../../model/params.dart';
import '../../theme/tokens.dart';
import 'editor_controller.dart';
import 'fold_panels.dart';
import 'pad_dock.dart' show padDockH;
import 'pad_panel.dart';
import 'pad_widgets.dart';

/// One retained set of controls for the near-square workbench and portrait column.
/// Only rectangles change; the category, header, strip, pad and radar keep their elements.
class FoldSurfaces extends StatefulWidget {
  const FoldSurfaces({
    super.key,
    required this.ctl,
    required this.plan,
    required this.textScale,
    required this.hand,
    required this.onSwap,
    required this.geometry,
    this.joined = true,
  });
  final EditorController ctl;
  final FoldPlan plan;
  final double textScale;
  final Hand hand;
  final VoidCallback onSwap;
  final FoldSurfaceRects geometry;
  final bool joined;
  @override
  State<FoldSurfaces> createState() => _FoldSurfacesState();
}

class FoldSurfaceRects {
  const FoldSurfaceRects(
    this.info,
    this.work,
    this.histogram,
    this.categories,
    this.header,
    this.horizontal, {
    this.pad,
    this.strip,
  });
  final Rect info, work, histogram, categories, header;
  final double horizontal;
  final Rect? pad, strip;
  Rect get _inner => Rect.fromLTRB(
    work.left + Sp.m,
    work.top + kPanelTopGap,
    work.right - Sp.m,
    work.bottom - kPanelBottomPad,
  );
  Rect get padBounds =>
      pad ??
      (horizontal == 1
          ? Rect.fromLTWH(
              _inner.left,
              _inner.top + 48 + Sp.m,
              _inner.width,
              math.max(0, _inner.width),
            )
          : Rect.fromLTWH(
              _inner.left + 40 + Sp.m,
              _inner.top,
              math.max(0, _inner.width - 40 - Sp.m),
              _inner.height,
            ));
  Rect get stripBounds =>
      strip ??
      (horizontal == 1
          ? Rect.fromLTWH(_inner.left, _inner.top, _inner.width, 48)
          : Rect.fromLTWH(_inner.left, _inner.top, 40, _inner.height));
  static FoldSurfaceRects lerp(
    FoldSurfaceRects a,
    FoldSurfaceRects b,
    double t,
  ) {
    Rect rect(Rect from, Rect to) => Rect.lerp(from, to, t)!;
    return FoldSurfaceRects(
      rect(a.info, b.info),
      rect(a.work, b.work),
      rect(a.histogram, b.histogram),
      rect(a.categories, b.categories),
      rect(a.header, b.header),
      a.horizontal + (b.horizontal - a.horizontal) * t,
      pad: Rect.lerp(a.padBounds, b.padBounds, t),
      strip: Rect.lerp(a.stripBounds, b.stripBounds, t),
    );
  }

  bool same(FoldSurfaceRects other) =>
      info == other.info &&
      work == other.work &&
      histogram == other.histogram &&
      categories == other.categories &&
      header == other.header &&
      horizontal == other.horizontal &&
      padBounds == other.padBounds &&
      stripBounds == other.stripBounds;
}

class _FoldSurfacesState extends State<FoldSurfaces> {
  FoldSurfaceRects get now => widget.geometry;
  double dragX = 0;
  late final Listenable contents = Listenable.merge([
    widget.ctl.wm,
    widget.ctl.edits,
    widget.ctl.local,
    widget.ctl.editingRow,
  ]);
  late final Widget histogram = HistogramCard(ctl: widget.ctl);
  late final Widget categories = FoldCatGrid(ctl: widget.ctl);
  Widget? body, header;
  late FoldSurfaceRects rasterTarget = foldSurfaceRects(
    widget.ctl,
    widget.plan,
    widget.textScale,
  );

  @override
  void initState() {
    super.initState();
    contents.addListener(_invalidate);
  }

  void _invalidate() {
    body = null;
    header = null;
    rasterTarget = foldSurfaceRects(widget.ctl, widget.plan, widget.textScale);
  }

  @override
  void didUpdateWidget(FoldSurfaces oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.plan != widget.plan ||
        oldWidget.textScale != widget.textScale) {
      _invalidate();
    }
  }

  @override
  void dispose() {
    contents.removeListener(_invalidate);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: contents,
    builder: (context, _) {
      final g = now;
      final ctl = widget.ctl;
      final column = widget.plan.mode == FoldMode.column;
      ctl.local.headerInnerW = g.header.width - 2 * Sp.l;
      Widget positioned(Rect r, Widget child) =>
          Positioned.fromRect(rect: r, child: child);
      return Stack(
        children: [
          if (widget.joined)
            positioned(g.info.expandToInclude(g.work), IgnorePointer(
              child: DecoratedBox(key: const ValueKey('shared-fold-surface'), decoration: foldCard(context.c)),
            ))
          else ...[
          positioned(
            g.info.expandToInclude(g.work),
            IgnorePointer(
              child: Opacity(
                opacity: g.horizontal,
                child: Container(
                  key: const ValueKey('fold-column-surface'),
                  decoration: foldCard(context.c),
                ),
              ),
            ),
          ),
          positioned(
            g.info,
            IgnorePointer(
              child: Opacity(
                opacity: 1 - g.horizontal,
                child: Container(
                  key: const ValueKey('fold-info-surface'),
                  decoration: foldCard(context.c),
                ),
              ),
            ),
          ),
          positioned(
            g.work,
            IgnorePointer(
              child: Opacity(
                opacity: 1 - g.horizontal,
                child: Container(key: const ValueKey('fold-work-surface'), decoration: foldCard(context.c)),
              ),
            ),
          ),
          ],
          // Transparent geometry anchors keep callers independent of the background partitioning.
          positioned(g.info.expandToInclude(g.work), IgnorePointer(child: SizedBox.expand(
            key: column ? const ValueKey('fold-column') : const ValueKey('fold-background')))),
          positioned(g.info, const IgnorePointer(child: SizedBox.expand(key: ValueKey('fold-info')))),
          positioned(
            g.work,
            Container(
              key: const ValueKey('fold-work'),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(Rd.panel),
                child: FoldPadLayout(
                  horizontal: g.horizontal,
                  padRect: g.padBounds.shift(
                    -g.work.topLeft - const Offset(Sp.m, kPanelTopGap),
                  ),
                  stripRect: g.stripBounds.shift(
                    -g.work.topLeft - const Offset(Sp.m, kPanelTopGap),
                  ),
                  child: body ??= PanelBodyOf(
                    ctl: ctl,
                    group: ctl.wm.focused?.group ?? EGroup.light,
                    side: false,
                  ),
                ),
              ),
            ),
          ),
          positioned(
            g.histogram,
            FittedBox(
              fit: BoxFit.fill,
              child: SizedBox(
                width: math.max(1, rasterTarget.histogram.width),
                height: math.max(1, rasterTarget.histogram.height),
                child: RepaintBoundary(child: histogram),
              ),
            ),
          ),
          positioned(g.categories, categories),
          positioned(
            g.header,
            ClipRect(
              child: SingleChildScrollView(
                physics: const ClampingScrollPhysics(),
                child: header ??= PanelHeaderOf(
                  ctl: ctl,
                  group: ctl.wm.focused?.group ?? EGroup.light,
                  side: true,
                  textScale: widget.textScale,
                ),
              ),
            ),
          ),
          if (column)
            Positioned(
              left: g.info.left,
              top: g.info.top,
              width: g.info.width,
              height: 44,
              child: GestureDetector(
                key: const ValueKey('fold-swap'),
                behavior: HitTestBehavior.opaque,
                onHorizontalDragStart: (_) => dragX = 0,
                onHorizontalDragUpdate: (d) => dragX += d.delta.dx,
                onHorizontalDragEnd: (_) {
                  if (widget.hand == Hand.right ? dragX < -48 : dragX > 48) {
                    widget.onSwap();
                  }
                },
                child: Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: context.c.sep,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    },
  );
}

FoldSurfaceRects foldSurfaceRects(
  EditorController ctl,
  FoldPlan plan,
  double textScale,
) {
  final p = plan;
  final column = p.mode == FoldMode.column;
  final width = column ? p.controls.width : p.info.width;
  final lines = foldHeaderLines(ctl, math.max(0, width - 2 * Sp.l), textScale);
  final headerH = PanelHeader.heightOf(
    textScale: textScale,
    side: true,
    subTappable: true,
    lines: lines,
  );
  final catsH = padDockH(textScale);
  if (!column) {
    final r = p.info;
    final categories = Rect.fromLTWH(r.left, r.top, r.width, catsH);
    // the title row and its readout stand directly under the categories; the histogram takes the height that is left, down to the
    // card's bottom margin (step C: no empty band under the readout)
    final header = Rect.fromLTWH(r.left, categories.bottom + Sp.xs, r.width, headerH);
    // the readout's 48 dp touch line is taller than its words: the histogram (not interactive) starts inside that line's empty lower
    // part, so the text and the plot are one block
    final histTop = header.bottom - 12;
    final hist = Rect.fromLTRB(
      r.left + Sp.l,
      histTop,
      r.right - Sp.l,
      math.max(histTop, r.bottom - Sp.m),
    );
    return FoldSurfaceRects(r, p.work, hist, categories, header, 0);
  }
  final r = p.controls;
  // The pad gets its full width and a near-square area; the histogram uses surplus height.
  final available = math.max(0.0, r.height - 16 - catsH - headerH);
  final desiredWork = r.width - 2 * Sp.m + 48 + Sp.m + kPanelTopGap + kPanelBottomPad;
  // Give up histogram space first; a short work viewport scrolls a full-width square pad.
  final histogramH = math.max(0.0, available - desiredWork - Sp.xs);
  final workH = math.min(desiredWork, available - (histogramH > 0 ? histogramH + Sp.xs : 0));
  final work = Rect.fromLTWH(r.left, r.bottom - workH, r.width, workH);
  final header = Rect.fromLTWH(r.left, work.top - headerH, r.width, headerH);
  final categories = Rect.fromLTWH(r.left, header.top - catsH, r.width, catsH);
  final hist = Rect.fromLTRB(
    r.left + Sp.l,
    r.top + 16,
    r.right - Sp.l,
    math.max(r.top + 16, categories.top - Sp.xs),
  );
  return FoldSurfaceRects(
    Rect.fromLTRB(r.left, r.top, r.right, work.top),
    work,
    hist,
    categories,
    header,
    1,
  );
}
