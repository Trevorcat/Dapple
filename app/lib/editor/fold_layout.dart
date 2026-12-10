// Layouts of the editor for large near-square windows and for a window folded half open (docs/design/foldables.md). Pure geometry,
// no widgets: the editor page lays the real widgets into these rectangles and the tests check the matrix.
//
// Chosen by the window's size class and posture, never by device model:
//   bench   a large near-square window (a book-style inner screen, a wide-fold inner screen, in either rotation) and a photo that is
//           wider than tall after crop and rotation: the photo whole at the top edge, under it a workbench with two halves.
//   column  the same window and a portrait photo: the photo beside one column of controls on the holding side.
//   half    a horizontal fold, half opened (flip style, a book standing): the photo above the fold, every control below it.
//   book    a vertical fold, half opened (a book standing): the column mode, with the photo on the half away from the holding hand and the
//           controls on the holding hand's half; nothing lies across the hinge (docs/design/ux/adaptive.md, 2026-12-10).
//   none    everything else: the existing phone layout (tall phones, a flip opened flat, small windows).
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/painting.dart' show EdgeInsets;

import 'window_manager.dart' show Hand;

enum FoldMode { none, bench, column, half }

/// The fold (or hinge) the window reports, in the window's own dp.
class FoldCrease {
  const FoldCrease(this.bounds, {required this.halfOpened});
  final Rect bounds;
  final bool halfOpened;

  /// A fold that lies across the window (zero-thickness folds have one dimension of 0).
  bool get horizontal => bounds.width > bounds.height;
  bool get vertical => !horizontal;

  @override
  bool operator ==(Object other) => other is FoldCrease && other.bounds == bounds && other.halfOpened == halfOpened;

  @override
  int get hashCode => Object.hash(bounds, halfOpened);
}

/// The first fold or hinge of [features] that reaches into a window of [size]; cut-outs and the like are not creases.
FoldCrease? creaseOf(Iterable<DisplayFeature> features, Size size) {
  for (final f in features) {
    if (f.type != DisplayFeatureType.fold && f.type != DisplayFeatureType.hinge) continue;
    final b = f.bounds;
    if (b.isEmpty && b.width == 0 && b.height == 0) continue;
    if (b.right < 0 || b.bottom < 0 || b.left > size.width || b.top > size.height) continue;
    // a fold that is not across the window (an edge sliver) is ignored
    final spans = b.width > b.height ? b.width : b.height;
    final full = b.width > b.height ? size.width : size.height;
    if (spans < full * 0.8) continue;
    return FoldCrease(b, halfOpened: f.state == DisplayFeatureState.postureHalfOpened);
  }
  return null;
}

/// A cover-size window: too small to edit in. It is for looking, picking and sharing; the editor shows the photo and says so.
bool isCoverSize(Size s) => s.width < 480 && s.height < 520;

/// A large, nearly square window: at least 600 dp on its short side and between 2:3 and 3:2 (the inner screens of the book-style and
/// the wide folding phones in either rotation; a tablet is taller than that, a slab phone is narrower).
bool isNearSquareLarge(Size s) {
  if (s.shortestSide < 600) return false;
  final r = s.width / s.height;
  return r >= 0.66 && r <= 1.52;
}

/// A vertical fold, half opened, with a window half at least as wide as the narrowest column: the photo and the controls stand on
/// either side of the hinge instead of the photo lying across it.
bool isBookPosture(Size s, FoldCrease? crease) {
  if (crease == null || !crease.vertical || !crease.halfOpened || isCoverSize(s)) return false;
  final cx = crease.bounds.center.dx;
  final half = math.max(kBenchGap / 2, crease.bounds.width / 2 + kCreaseClear);
  return cx - half >= kColumnMin && s.width - cx - half >= kColumnMin;
}

/// A wide, low window (a slab phone held in landscape): at least 1.6 times as wide as high, short side under 600 dp, at least 560 dp wide. A workbench under the
/// photo is impossible at this height; the controls stand in a column at the holding hand's short edge (owner's decision, 2026-11-16).
bool isWideLow(Size s) => s.width >= s.height * kWideLowRatio && s.shortestSide < 600 && s.width >= kWideLowMinW && !isCoverSize(s);

const double kWideLowMinW = 560;
const double kWideLowRatio = 1.6; // a small, nearly square window (600 x 560) is not a landscape phone

/// The mode for a window of [size], its [crease] and a photo of [aspect] (width / height after crop and rotation).
/// Test hook: false keeps the ordinary phone / side-pane layouts on every window (the tests of that placement logic run on fold-sized windows).
bool debugFoldLayouts = true;

FoldMode foldModeOf(Size size, FoldCrease? crease, double aspect, {double topInset = 36, double bottomInset = 20}) {
  if (!debugFoldLayouts) return FoldMode.none;
  if (crease != null && crease.horizontal && crease.halfOpened) {
    final y = crease.bounds.center.dy;
    if (y > size.height * 0.25 && y < size.height * 0.8) return FoldMode.half;
  }
  if (isBookPosture(size, crease)) return FoldMode.column;
  if (isNearSquareLarge(size)) {
    // Not by the photo's orientation alone: on a given window the layout that shows this photo larger wins. A landscape photo
    // naturally takes the workbench and a portrait one the column; the other is chosen when it shows the photo clearly larger
    // (a 4:5 photo on a tall window is bigger above a workbench, a 5:4 one on a wide window is bigger beside a column).
    double area(FoldMode m) {
      final p = FoldPlan.compute(mode: m, size: size, pad: EdgeInsets.only(top: topInset), bottomInset: bottomInset, crease: crease, aspect: aspect, hand: Hand.right);
      final r = p.photoRect(aspect);
      return r.width * r.height;
    }

    final natural = aspect >= 1 ? FoldMode.bench : FoldMode.column;
    final other = aspect >= 1 ? FoldMode.column : FoldMode.bench;
    return area(other) > area(natural) * kFoldSwitchGain ? other : natural;
  }
  if (isWideLow(size) && !(crease != null && crease.halfOpened)) return FoldMode.column;
  return FoldMode.none;
}

const double kFoldSwitchGain = 1.06; // the other layout must show the photo this much larger before it replaces the natural one

const double kBenchMin = 236; // the least height of the workbench (the pad keeps 150 dp)
const double kBenchGap = 48; // the gap between the two halves when there is no fold to tell where it is
const double kBenchGapPlain = 16; // the gap between the halves when no vertical fold lies there
const double kBenchWorkShare = 0.58; // the pad half's share of the width without a vertical fold
const double kHalfBenchMinW = 600; // a half-opened window this wide gets the workbench's two halves under the fold
const double kFoldTopGap = 64; // 8 above the 48 dp toolbar, then an 8 dp gap before the fitted photo
const double kCreaseClear = 24; // what stays free beside a fold
// the column takes what the photo leaves, between these; at its narrowest (inner width colW - 12) it still holds the five categories in
// one row of 48 dp items inside a 4 dp inset
const double kColumnMin = 260, kColumnMax = 400;

/// Where everything goes. The rectangles are in window coordinates.
class FoldPlan {
  const FoldPlan({required this.mode, required this.photo, this.controls = Rect.zero, this.info = Rect.zero, this.work = Rect.zero, this.split, this.low = false});
  static const none = FoldPlan(mode: FoldMode.none, photo: Rect.zero);

  final FoldMode mode;

  /// The area the photo is fitted in (it is shown whole and sits at the top edge of it).
  final Rect photo;

  /// All the controls (bench / column / the area under the fold).
  final Rect controls;

  /// Bench: the half with the histogram and the title row; the half with the strength strip and the pad.
  final Rect info, work;

  /// Column: a horizontal fold that crosses the column splits it into an upper and a lower block here (top and bottom of the band).
  final (double, double)? split;

  /// The column of a wide, low window: tighter rows (see FoldColumn); the photo and the column keep to the system insets.
  final bool low;

  /// A half-opened window wide enough for the workbench's two halves under the fold ([info] and [work] are set).
  bool get hasHalves => !info.isEmpty;

  /// The widest the photo can be drawn in [photo] for [aspect]: the rectangle of the photo itself, top-aligned in its area.
  Rect photoRect(double aspect) {
    if (photo.isEmpty) return photo;
    final h = math.min(photo.height, photo.width / aspect);
    final w = h * aspect;
    return Rect.fromLTWH(photo.left + (photo.width - w) / 2, photo.top, w, h);
  }

  /// The two halves of the workbench inside [c]: the pad half on the holding side. A vertical fold lies in the gap between them; without
  /// one the gap is small and the pad half is the wider one. Both halves are as tall as [c]: no strip is left under either card.
  static (Rect, Rect) _halves(Rect c, FoldCrease? crease, Hand hand) {
    final holdRight = hand == Hand.right;
    Rect left, right;
    if (crease != null && crease.vertical) {
      final cx = crease.bounds.center.dx;
      final half = math.max(kBenchGap / 2, crease.bounds.width / 2 + kCreaseClear);
      left = Rect.fromLTRB(c.left, c.top, cx - half, c.bottom);
      right = Rect.fromLTRB(cx + half, c.top, c.right, c.bottom);
    } else {
      final total = c.width - kBenchGapPlain;
      final workW = total * kBenchWorkShare;
      final infoW = total - workW;
      final infoR = Rect.fromLTWH(holdRight ? c.left : c.right - infoW, c.top, infoW, c.height);
      final workR = Rect.fromLTWH(holdRight ? c.right - workW : c.left, c.top, workW, c.height);
      left = holdRight ? infoR : workR;
      right = holdRight ? workR : infoR;
    }
    return (holdRight ? left : right, holdRight ? right : left);
  }

  static FoldPlan compute({
    required FoldMode mode,
    required Size size,
    required EdgeInsets pad,
    required double bottomInset,
    required FoldCrease? crease,
    required double aspect,
    required Hand hand,
    double textScale = 1,
    double benchExtra = 0,
  }) {
    final w = size.width, h = size.height;
    final edge = math.max(16.0, math.max(pad.left, pad.right));
    final top = pad.top + kFoldTopGap;
    switch (mode) {
      case FoldMode.none:
        return FoldPlan.none;
      case FoldMode.bench:
        final bottom = h - bottomInset;
        var photoH = math.min(w / aspect, bottom - top - (kBenchMin + benchExtra) * math.max(1.0, textScale * 0.9));
        photoH = math.max(0.0, photoH);
        var benchTop = top + photoH;
        // a fold across the bench zone: the bench lies wholly below it, the photo wholly above
        if (crease != null && crease.horizontal && crease.bounds.bottom + 8 + kBenchMin + benchExtra <= bottom && crease.bounds.top > top + 8 && crease.bounds.top < benchTop + 40) {
          benchTop = crease.bounds.bottom + 4;
          photoH = crease.bounds.top - 8 - top;
        }
        final c = Rect.fromLTRB(edge, benchTop + 12, w - edge, bottom - 8);
        final (infoR, workR) = _halves(c, crease, hand);
        return FoldPlan(mode: mode, photo: Rect.fromLTWH(0, top, w, photoH), controls: Rect.fromLTRB(0, benchTop, w, bottom), info: infoR, work: workR);
      case FoldMode.column:
        final bottom = h - bottomInset;
        if (isWideLow(size)) {
          // the photo whole at the full height on the side away from the hand, the column on the holding side; both keep to the
          // system insets on their outer edges (a cut-out, the gesture bar)
          final hr = hand == Hand.right;
          final outerC = math.max(8.0, hr ? pad.right : pad.left), outerP = math.max(0.0, hr ? pad.left : pad.right);
          final availW = w - outerC - outerP;
          final pw = math.min((bottom - top) * aspect, availW - kColumnMin);
          final cw = (availW - pw).clamp(kColumnMin, kColumnMax).toDouble();
          final col = hr ? Rect.fromLTWH(w - outerC - cw, top + 4, cw, bottom - top - 8) : Rect.fromLTWH(outerC, top + 4, cw, bottom - top - 8);
          final ar = hr ? Rect.fromLTRB(outerP, top, col.left, bottom) : Rect.fromLTRB(col.right, top, w - outerP, bottom);
          return FoldPlan(mode: mode, photo: Rect.fromLTWH(ar.left, ar.top, ar.width, math.min(ar.height, ar.width / aspect)), controls: col, low: true);
        }
        if (isBookPosture(size, crease)) {
          // the hinge stands between the two halves: the controls fill the holding hand's half, the photo sits whole in the other, centred
          final cx = crease!.bounds.center.dx;
          final half = math.max(kBenchGap / 2, crease.bounds.width / 2 + kCreaseClear);
          final holdR = hand == Hand.right;
          final holdSide = holdR ? Rect.fromLTRB(cx + half, top, w - edge, bottom) : Rect.fromLTRB(edge, top, cx - half, bottom);
          final photoSide = holdR ? Rect.fromLTRB(edge, top, cx - half, bottom) : Rect.fromLTRB(cx + half, top, w - edge, bottom);
          final cw = math.min(holdSide.width, kColumnMax);
          final col = holdR ? Rect.fromLTWH(holdSide.left, top + 8, cw, bottom - top - 16) : Rect.fromLTWH(holdSide.right - cw, top + 8, cw, bottom - top - 16);
          final ph = math.min(photoSide.height, photoSide.width / aspect);
          return FoldPlan(mode: mode, photo: Rect.fromLTWH(photoSide.left, top + (bottom - top - ph) / 2, photoSide.width, ph), controls: col);
        }
        // the photo is shown whole at the full height; the column takes the width it leaves (within its limits), on the holding side, so
        // no empty strip is left beside the photo: only when the column is at its widest does the photo sit in the middle of the rest
        const gap = 16.0;
        final usable = w - 2 * edge - gap;
        final photoW = math.min((bottom - top) * aspect, usable - kColumnMin);
        final colW = (usable - photoW).clamp(kColumnMin, kColumnMax).toDouble();
        final holdRight = hand == Hand.right;
        final col = holdRight ? Rect.fromLTWH(w - edge - colW, top + 8, colW, bottom - top - 16) : Rect.fromLTWH(edge, top + 8, colW, bottom - top - 16);
        final area = holdRight ? Rect.fromLTRB(edge, top, col.left - gap, bottom) : Rect.fromLTRB(col.right + gap, top, w - edge, bottom);
        (double, double)? split;
        if (crease != null && crease.horizontal && crease.bounds.bottom > col.top + 160 && crease.bounds.top < col.bottom - 200) {
          split = (crease.bounds.top - 8, crease.bounds.bottom + 8);
        }
        final photoH = math.min(area.height, area.width / aspect);
        if (split != null) return FoldPlan(mode: mode, photo: Rect.fromLTWH(area.left, area.top, area.width, photoH), controls: col, split: split);
        // The whole equal-height pair is centered below the toolbar; extra letterbox is symmetric.
        final pairTop = top + (bottom - top - photoH) / 2;
        return FoldPlan(mode: mode, photo: Rect.fromLTWH(area.left, pairTop, area.width, photoH),
          controls: Rect.fromLTWH(col.left, pairTop, col.width, photoH));
      case FoldMode.half:
        final c = crease!.bounds;
        final bottom = h - bottomInset;
        final avail = math.max(120.0, c.top - 8 - top);
        // the photo gets the whole area above the fold and sits in the middle of it, so no band is left between it and the fold
        final photo = Rect.fromLTWH(0, top, w, avail);
        final below = Rect.fromLTRB(0, c.bottom + 8, w, bottom);
        // a wide window (a book standing half open) has room for the workbench's two halves under the fold: the same workbench as the
        // flat window; a narrow one (flip style) gets the phone's panel and dock
        if (w >= kHalfBenchMinW && below.height >= kBenchMin + 20 && avail >= 220) {
          final cr = Rect.fromLTRB(edge, below.top + 4, w - edge, below.bottom - 8);
          final (infoR, workR) = _halves(cr, null, hand);
          return FoldPlan(mode: mode, photo: photo, controls: below, info: infoR, work: workR);
        }
        return FoldPlan(mode: mode, photo: photo, controls: below);
    }
  }
}
