// The pad and the strength strip (docs/design/editor-panel.md sections 3 and 4). Both map the finger *absolutely*: the cursor
// sits under the finger, the pad reacts only inside its drawn area, and nothing else on the panel moves while they are
// dragged (only the cursor layer repaints, from the edit tick).
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'dart:ui' show PointMode;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';

import '../../model/catalog.dart';
import '../../model/params.dart' show PadState;
import '../../model/pad_model.dart';
import '../../theme/tokens.dart';
import '../../widgets/material/brush.dart';
import '../../widgets/material/ceramic.dart';
import '../../widgets/material/glaze.dart';
import '../../widgets/material/knob.dart';
import 'editor_controller.dart';
import 'pad_gestures.dart';
import 'pad_icons.dart';

/// The cursor can reach the pad's edge minus this inset (so it always stays inside the drawn field and under the finger).
const double kPadInset = 22;

/// Pad coordinates (-1..1, y up) of a local position in a field of [size].
Offset padFromLocal(Size size, Offset p) {
  final w = math.max(1.0, size.width / 2 - kPadInset), h = math.max(1.0, size.height / 2 - kPadInset);
  return Offset(((p.dx - size.width / 2) / w).clamp(-1.0, 1.0).toDouble(), (-(p.dy - size.height / 2) / h).clamp(-1.0, 1.0).toDouble());
}

Offset padToLocal(Size size, double x, double y) {
  final w = math.max(1.0, size.width / 2 - kPadInset), h = math.max(1.0, size.height / 2 - kPadInset);
  return Offset(size.width / 2 + x * w, size.height / 2 - y * h);
}

BoxDecoration padFieldDecoration(PadCat cat, bool dark, {double radius = 18}) {
  final r = BorderRadius.circular(radius);
  switch (cat) {
    case PadCat.light:
      return BoxDecoration(borderRadius: r, gradient: const LinearGradient(colors: [Color(0xFF34373D), Color(0xFFF4F5F6)]));
    case PadCat.color:
      return BoxDecoration(
        borderRadius: r,
        gradient: LinearGradient(colors: [const Color(0xFF3D78E2), dark ? const Color(0xFFD9D6D0) : const Color(0xFFE8E5DF), const Color(0xFFEE8F22)], stops: const [0, 0.5, 1]),
      );
    case PadCat.film:
      return BoxDecoration(borderRadius: r, gradient: const LinearGradient(colors: [Color(0xFFDCD6CC), Color(0xFFC08A4E)]));
    case PadCat.texture:
      return BoxDecoration(
        borderRadius: r,
        gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: dark ? const [Color(0xFF5A5F68), Color(0xFF3F434A)] : const [Color(0xFFBFC3CB), Color(0xFF9EA3AD)]),
      );
  }
}

/// A vertical overlay that explains the second axis where colour itself does (colour pad: fade to grey toward the bottom;
/// film pad: dark toward the bottom, light toward the top).
Widget? padFieldOverlay(PadCat cat, bool dark, double radius) {
  final r = BorderRadius.circular(radius);
  switch (cat) {
    case PadCat.color:
      return DecoratedBox(
          decoration: BoxDecoration(
              borderRadius: r,
              gradient: LinearGradient(begin: Alignment.bottomCenter, end: Alignment.topCenter, colors: [(dark ? const Color(0xFFB8B6B1) : const Color(0xFFDEDCD8)).withValues(alpha: 0.96), (dark ? const Color(0xFFB8B6B1) : const Color(0xFFDEDCD8)).withValues(alpha: 0)], stops: const [0, 0.86])));
    case PadCat.film:
      return DecoratedBox(
          decoration: BoxDecoration(
              borderRadius: r,
              gradient: const LinearGradient(begin: Alignment.bottomCenter, end: Alignment.topCenter, colors: [Color(0x801C1610), Color(0x001C1610), Color(0x00FFFFFF), Color(0x66FFFFFF)], stops: [0, 0.5, 0.5, 1])));
    case PadCat.light:
    case PadCat.texture:
      return null;
  }
}

/// The static part of a pad: the dot grid, the hairline border, the four edge icons and the ring that marks automatic.
class _FieldPainter extends CustomPainter {
  const _FieldPainter(this.cat, this.radius, [this.icons]);
  final PadCat cat;
  final double radius;
  final List<PadIconKind>? icons;

  @override
  void paint(Canvas canvas, Size size) {
    final rr = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    canvas.save();
    canvas.clipRRect(rr);
    // a fine dot grid
    final dots = <Offset>[];
    for (var x = 8.0; x < size.width; x += 16) {
      for (var y = 8.0; y < size.height; y += 16) {
        dots.add(Offset(x, y));
      }
    }
    canvas.drawPoints(
        PointMode.points,
        dots,
        Paint()
          ..color = const Color(0x55FFFFFF)
          ..strokeWidth = 1.6
          ..strokeCap = StrokeCap.round);
    canvas.restore();
    canvas.drawRRect(rr.deflate(0.5), Paint()..style = PaintingStyle.stroke..strokeWidth = 1..color = const Color(0x14000000));
    // the four direction icons, near the middle of each edge
    final ic = icons ?? cat.edgeIcons;
    const s = 20.0, m = 20.0;
    final centres = [Offset(m, size.height / 2), Offset(size.width - m, size.height / 2), Offset(size.width / 2, size.height - m), Offset(size.width / 2, m)];
    for (var i = 0; i < 4; i++) {
      paintPadIcon(canvas, ic[i], Rect.fromCenter(center: centres[i], width: s, height: s), Colors.white, shadow: true);
    }
    // automatic: a small ring in the centre
    final c = size.center(Offset.zero);
    canvas.drawCircle(c, 6.5, Paint()..style = PaintingStyle.stroke..strokeWidth = 1..color = const Color(0x4D000000));
    canvas.drawCircle(c, 6, Paint()..style = PaintingStyle.stroke..strokeWidth = 1..color = const Color(0xF2FFFFFF));
  }

  @override
  bool shouldRepaint(_FieldPainter o) => o.cat != cat || o.radius != radius || !identical(o.icons, icons);
}

/// The moving part: the cursor, and the grey-out of an unreachable area (the 曝光 pad of a modern rendering).
/// The cursor layer of a pad (public so tests can read the reachable area it dims).
class PadCursorPainter extends CustomPainter {
  PadCursorPainter(this.x, this.y, this.limits, this.radius, {this.scale = 1, this.top = const Color(0xFFFFFFFF), this.bottom = const Color(0xFFF2F0EB), this.shadows = Ceramic.knobShadowLight});
  final double x, y;
  final PadLimits limits;
  final double radius;

  /// The handle is a white-ceramic knob (22 dp, 1.18 times while it is held): the theme's knob colours and drop shadows.
  final double scale;
  final Color top, bottom;
  final List<BoxShadow> shadows;

  @override
  void paint(Canvas canvas, Size size) {
    if (!limits.isFull) {
      final dead = Paint()..color = const Color(0x40000000);
      canvas.save();
      canvas.clipRRect(RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius)));
      final lo = padToLocal(size, limits.xLo, limits.yLo), hi = padToLocal(size, limits.xHi, limits.yHi);
      // everything outside the reachable box is dimmed
      final reach = Rect.fromLTRB(lo.dx, hi.dy, hi.dx, lo.dy);
      final path = Path()
        ..addRect(Offset.zero & size)
        ..addRect(reach)
        ..fillType = PathFillType.evenOdd;
      canvas.drawPath(path, dead);
      canvas.restore();
    }
    final p = padToLocal(size, x, y);
    final r = 11.0 * scale;
    for (final s in shadows) {
      final paint = Paint()..color = s.color;
      if (s.blurRadius > 0) paint.maskFilter = MaskFilter.blur(BlurStyle.normal, s.blurRadius / 2);
      canvas.drawCircle(p + s.offset, r + s.spreadRadius, paint);
    }
    final body = Rect.fromCircle(center: p, radius: r);
    canvas.drawCircle(p, r, Paint()..shader = LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [top, bottom]).createShader(body));
    // the top edge catches the light
    canvas.drawArc(body.deflate(0.75), math.pi * 1.1, math.pi * 0.8, false, Paint()..style = PaintingStyle.stroke..strokeWidth = 1.2..color = const Color(0xCCFFFFFF));
  }

  @override
  bool shouldRepaint(PadCursorPainter o) => o.x != x || o.y != y || o.limits != limits || o.scale != scale || o.top != top;
}

/// What a pad and a strength strip read and write. The global categories use [CatPadSource]; a local area (局部) supplies its own,
/// so the same pad and strip drive it (docs/design/local-adjustments.md section 4).
abstract class PadSource {
  /// Repaints the cursor / thumb.
  Listenable get changes;
  PadState get view;
  PadLimits get limits;
  void begin();
  void move(double x, double y);
  void strip(double a);
  void end();
  void reset();
  String get readout;

  /// What the strip at [a] reads, in percent of the recommended amount (audit U1); the header readout and the screen reader say it.
  double percent(double a) => a.clamp(0.0, 1.0) * 200;

  /// False: drawn dimmed and ignores the finger (an empty 局部).
  bool get enabled => true;
}

class CatPadSource extends PadSource {
  CatPadSource(this.ctl, this.cat);
  final EditorController ctl;
  final PadCat cat;
  @override
  Listenable get changes => Listenable.merge([ctl.app.editTick, ctl.lookTick]);
  @override
  PadState get view => ctl.padView(cat);
  @override
  PadLimits get limits => ctl.padLimits(cat);
  @override
  void begin() => ctl.padBegin(cat);
  @override
  void move(double x, double y) => ctl.padMove(cat, x, y);
  @override
  void strip(double a) => ctl.stripSet(cat, a);
  @override
  void end() => ctl.padEnd();
  @override
  void reset() => ctl.resetPad(cat);
  @override
  String get readout => padReadout(cat, ctl.padView(cat), ctx: ctl.padCtx);
  @override
  double percent(double a) => stripPercent(cat, a, ctx: ctl.padCtx);
}

/// A pad of [cat]. [interactive] false = a picture of the pad (the hold popup, where the dock glyph takes the finger).
class PadFace extends StatefulWidget {
  const PadFace({super.key, required this.ctl, required this.cat, this.interactive = true, this.presets = false, this.radius = MatRadii.panelInner, this.source, this.edgeIcons, this.edgeWords});
  final EditorController ctl;
  final PadCat cat;
  final bool interactive, presets;
  final double radius;

  /// Where the cursor reads and writes; null = the category's own pad.
  final PadSource? source;

  /// The four edges' icons and words (left, right, bottom, top) when they differ from the category's (the 局部 质地 pad: 朦胧 / 通透).
  final List<PadIconKind>? edgeIcons;
  final List<String>? edgeWords;

  @override
  State<PadFace> createState() => _PadFaceState();
}

class _PadFaceState extends State<PadFace> {
  /// True while a finger is moving the handle (it follows 1:1); otherwise a jump of the value glides.
  final ValueNotifier<bool> _drag = ValueNotifier(false);

  /// The hold popup is driven from the dock: its handle is always "held" (1:1).
  static final ValueNotifier<bool> _held = ValueNotifier(true);
  ColorPreset? _cand, _pressed;
  Offset _down = Offset.zero;
  Size _size = Size.zero;
  bool _begun = false;

  EditorController get ctl => widget.ctl;
  late PadSource _src = widget.source ?? CatPadSource(ctl, widget.cat);

  @override
  void didUpdateWidget(PadFace old) {
    super.didUpdateWidget(old);
    if (old.source != widget.source || old.cat != widget.cat) _src = widget.source ?? CatPadSource(ctl, widget.cat);
  }

  ColorPreset? _hit(Offset p) {
    if (!widget.presets) return null;
    for (final pr in colorPresets) {
      if ((padToLocal(_size, pr.x, pr.y) - p).distance <= 22) return pr; // a 44 dp hit area
    }
    return null;
  }

  void _set(Offset p) {
    final v = padFromLocal(_size, p);
    _src.move(v.dx, v.dy);
  }

  void _onDown(Offset p) {
    _down = p;
    _begun = false;
    if (!_src.enabled) return;
    _cand = _hit(p);
    if (_cand != null) {
      setState(() => _pressed = _cand);
      return;
    }
    _src.begin();
    _begun = true;
    _drag.value = true;
    _set(p);
  }

  void _onMove(Offset p) {
    if (_cand != null) {
      if ((p - _down).distance < 8) return;
      _cand = null;
      setState(() => _pressed = null);
      _src.begin();
      _begun = true;
      _drag.value = true;
    }
    if (_begun) _set(p);
  }

  void _onEnd(Offset p, bool cancelled) {
    final c = _cand;
    _cand = null;
    if (c != null) {
      setState(() => _pressed = null);
      if (!cancelled) ctl.selectPreset(c);
      return;
    }
    if (_begun) _src.end();
    _begun = false;
    _drag.value = false;
  }

  @override
  void dispose() {
    _drag.dispose();
    super.dispose();
  }

  /// One character beside each edge icon (left, right, bottom, top), low emphasis: the pad says which way is which without a legend.
  List<Widget> _edgeLabels(List<String> words) {
    const m = 36.0; // the icon sits 20 from its edge and is 20 wide: the character starts after it
    Widget t(String w) => ExcludeSemantics(child: Text(edgeChar(w), key: ValueKey('pad-edge-$w'), style: kPadEdgeStyle));
    return [
      Positioned(left: m, top: 0, bottom: 0, child: Center(child: t(words[0]))),
      Positioned(right: m, top: 0, bottom: 0, child: Center(child: t(words[1]))),
      Positioned(bottom: 20 - 8, left: 0, right: 0, child: Center(child: Padding(padding: const EdgeInsets.only(left: 44), child: t(words[2])))),
      Positioned(top: 20 - 8, left: 0, right: 0, child: Center(child: Padding(padding: const EdgeInsets.only(left: 44), child: t(words[3])))),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final cat = widget.cat;
    final src = _src;
    final dark = context.c.dark;
    final r = widget.radius;
    final overlay = padFieldOverlay(cat, dark, r);
    final words = widget.edgeWords ?? cat.edgeWords;
    Widget face = LayoutBuilder(builder: (context, cons) {
      _size = Size(cons.maxWidth, cons.maxHeight);
      return Stack(fit: StackFit.expand, children: [
        DecoratedBox(decoration: padFieldDecoration(cat, dark, radius: r)),
        ?overlay,
        RepaintBoundary(child: CustomPaint(painter: _FieldPainter(cat, r, widget.edgeIcons))),
        if (widget.interactive) ..._edgeLabels(words),
        RepaintBoundary(
          child: ListenableBuilder(
            listenable: src.changes,
            builder: (context, _) {
              final children = <Widget>[
                if (src.enabled) PadCursor(source: src, radius: r, drag: widget.interactive ? _drag : _held),
              ];
              if (widget.presets) children.addAll(_presetWidgets(context, _size));
              return Stack(fit: StackFit.expand, clipBehavior: Clip.hardEdge, children: children);
            },
          ),
        ),
      ]);
    });
    if (widget.interactive) {
      face = ClaimSurface(onDown: _onDown, onMove: _onMove, onEnd: _onEnd, child: face);
    }
    return Semantics(
      key: ValueKey('pad-${cat.name}'),
      container: true,
      label: '${cat.label}：横向 ${words[0]} 到 ${words[1]}，纵向 ${words[2]} 到 ${words[3]}',
      value: src.readout,
      increasedValue: words[1],
      decreasedValue: words[0],
      onIncrease: () => _step(0.1, 0),
      onDecrease: () => _step(-0.1, 0),
      customSemanticsActions: {
        CustomSemanticsAction(label: '往${words[3]}'): () => _step(0, 0.1),
        CustomSemanticsAction(label: '往${words[2]}'): () => _step(0, -0.1),
        const CustomSemanticsAction(label: '回到自动'): src.reset,
      },
      child: ClipRRect(borderRadius: BorderRadius.circular(r), child: Opacity(opacity: src.enabled ? 1 : 0.38, child: face)),
    );
  }

  void _step(double dx, double dy) {
    final s = _src.view;
    _src.begin();
    _src.move(s.x + dx, s.y + dy);
    _src.end();
  }

  List<Widget> _presetWidgets(BuildContext context, Size size) {
    final e = ctl.edit;
    final cur = e.look ?? ctl.app.settings.defaultLookId;
    final out = <Widget>[];
    final sw = ctl.lookSwatches..start(); // real renderings of the photo with each look, on its current base
    for (final p in colorPresets) {
      final at = padToLocal(size, p.x, p.y);
      final look = lookById(p.look);
      final selected = p.look == cur;
      final pressed = identical(_pressed, p);
      final showName = selected || pressed;
      // the label goes to the side that has room for it (about 12 dp per character plus its padding)
      final labelW = p.name.runes.length * 12.0 + 16;
      final right = at.dx + 14 + labelW <= size.width - 4;
      out.add(Positioned(
        left: at.dx - 22,
        top: at.dy - 22,
        width: 44,
        height: 44,
        child: Center(child: LookDot(key: ValueKey('preset-${p.look}'), image: sw.imageOf(p.look), tint: look.swatch.last, selected: selected)),
      ));
      if (showName) {
        out.add(Positioned(
          left: right ? at.dx + 14 : null,
          right: right ? null : size.width - at.dx + 14,
          top: at.dy - 9,
          child: IgnorePointer(
            child: Container(
              key: ValueKey('preset-name-${p.look}'),
              height: 18,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              alignment: Alignment.center,
              decoration: BoxDecoration(color: Fx.padLabel, borderRadius: BorderRadius.circular(Rd.thumb), boxShadow: const [BoxShadow(color: Color(0x26000000), blurRadius: 3)]),
              child: Text(p.name, style: T.cap(Fx.onPadLabel, w: FontWeight.w600)),
            ),
          ),
        ));
      }
    }
    return out;
  }
}

// ------------------------------------------------------------------------------------------------ strength strip

/// The vertical strength strip: bottom 0 (the category has no effect), the middle line 100 %, the top heavier. Absolute: the
/// thumb is under the finger.
class StrengthStrip extends StatefulWidget {
  const StrengthStrip({super.key, required this.ctl, required this.cat, this.width = 40, this.source, this.label, this.axis = Axis.vertical, this.followFoldLayout = false});
  final bool followFoldLayout;
  final Axis axis;
  final EditorController ctl;
  final PadCat cat;
  final double width;

  /// Where the thumb reads and writes; null = the category's own strip.
  final PadSource? source;

  /// Spoken name; null = the category's.
  final String? label;

  @override
  State<StrengthStrip> createState() => _StrengthStripState();
}

/// Usable part of the strip's height: the thumb travels between 10 % and 90 %.
double stripFromLocal(double h, double y) => ((1 - y / h - 0.1) / 0.8).clamp(0.0, 1.0).toDouble();
double stripToLocal(double h, double a) => h * (1 - (0.1 + a * 0.8));

class _StrengthStripState extends State<StrengthStrip> {
  final ValueNotifier<bool> _drag = ValueNotifier(false);
  Size _size = Size.zero;
  double _horizontal = 0;
  bool _begun = false;

  EditorController get ctl => widget.ctl;

  PadSource get _src => widget.source ?? (_own ??= CatPadSource(ctl, widget.cat));
  PadSource? _own;

  void _set(Offset p) {
    final x = p.dx / math.max(1, _size.width);
    final y = 1 - p.dy / math.max(1, _size.height);
    _src.strip(((x * _horizontal + y * (1 - _horizontal) - .1) / .8).clamp(0.0, 1.0));
  }

  @override
  void dispose() {
    _drag.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(StrengthStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cat != widget.cat || oldWidget.ctl != widget.ctl) _own = null;
  }

  void _nudge(double d) {
    _src.begin();
    _src.strip(_src.view.a + d);
    _src.end();
  }

  @override
  Widget build(BuildContext context) {
    final src = _src;
    _horizontal = widget.followFoldLayout ? FoldPadLayout.of(context) : (widget.axis == Axis.horizontal ? 1 : 0);
    final a = src.view.a;
    return Semantics(
      key: ValueKey('strip-${widget.source == null ? widget.cat.name : 'local'}'),
      slider: true,
      label: widget.label ?? '${widget.cat.label}强度',
      hint: _horizontal > .5 ? '向右增加，向左减少' : '向上增加，向下减少',
      // the same words as the header readout (audit U1)
      value: '${src.percent(a).round()}%',
      increasedValue: '${src.percent(a + 0.05).round()}%',
      decreasedValue: '${src.percent(a - 0.05).round()}%',
      onIncrease: () => _nudge(0.05),
      onDecrease: () => _nudge(-0.05),
      customSemanticsActions: {const CustomSemanticsAction(label: '重置强度'): () => _nudge(.5 - _src.view.a)},
      child: SizedBox(
        width: widget.axis == Axis.vertical ? widget.width : null,
        height: widget.axis == Axis.horizontal ? 48 : null,
        child: LayoutBuilder(builder: (context, cons) {
          _size = cons.biggest;
          return ClaimSurface(
            onDown: (p) {
              if (!src.enabled) return;
              src.begin();
              _begun = true;
              _drag.value = true;
              _set(p);
            },
            onMove: (p) {
              if (_begun) _set(p);
            },
            onEnd: (p, cancelled) {
              if (_begun) src.end();
              _begun = false;
              _drag.value = false;
            },
            child: Opacity(
              opacity: src.enabled ? 1 : 0.38,
              child: RepaintBoundary(child: _StripView(source: src, horizontal: _horizontal, drag: _drag)),
            ),
          );
        }),
      ),
    );
  }
}

/// A stable subtree while the fold's vertical strip becomes a horizontal one.
class FoldPadLayout extends InheritedWidget {
  const FoldPadLayout({super.key, required this.horizontal, this.padRect, this.stripRect, required super.child});
  final double horizontal;
  final Rect? padRect, stripRect;
  static double of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<FoldPadLayout>()?.horizontal ?? 0;
  @override bool updateShouldNotify(FoldPadLayout oldWidget) => horizontal != oldWidget.horizontal || padRect != oldWidget.padRect || stripRect != oldWidget.stripRect;
}

class AdaptivePadRow extends StatelessWidget {
  const AdaptivePadRow({super.key, required this.strip, required this.pad});
  final Widget strip, pad;
  @override Widget build(BuildContext context) {
    final t = FoldPadLayout.of(context);
    final bounds = context.dependOnInheritedWidgetOfExactType<FoldPadLayout>();
    return LayoutBuilder(builder: (context, cons) {
      final w = cons.maxWidth, h = cons.maxHeight;
      final verticalStrip = Rect.fromLTWH(0, 0, 40, h);
      final verticalPad = Rect.fromLTWH(40 + Sp.m, 0, math.max(0, w - 40 - Sp.m), h);
      final horizontalStrip = Rect.fromLTWH(0, 0, w, 48);
      final horizontalPad = Rect.fromLTWH(0, 48 + Sp.m, w, math.max(0, math.min(w, h - 48 - Sp.m)));
      return Stack(children: [
        Positioned.fromRect(rect: bounds?.stripRect ?? Rect.lerp(verticalStrip, horizontalStrip, t)!, child: strip),
        Positioned.fromRect(rect: bounds?.padRect ?? Rect.lerp(verticalPad, horizontalPad, t)!, child: pad),
      ]);
    });
  }
}

/// A colour look on the pad: a small round thumbnail of the photo with that look on its current base (the engine's rendering), over
/// a placeholder in the look's own colour until it arrives; white ring; selected (audit U7) = the white ring with an accent ring outside it.
class LookDot extends StatelessWidget {
  const LookDot({super.key, required this.image, required this.tint, required this.selected, this.size = 26});
  final ui.Image? image;
  final Color tint;
  final bool selected;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: Fx.handle, width: selected ? 2 : 1.5),
        boxShadow: [BoxShadow(color: selected ? context.c.accentBtn : Fx.handleRim, blurRadius: 0, spreadRadius: selected ? 2 : 1)],
      ),
      child: ClipOval(
        child: Stack(fit: StackFit.expand, children: [
          ColoredBox(key: const ValueKey('look-placeholder'), color: tint),
          AnimatedOpacity(
            opacity: image == null ? 0 : 1,
            duration: Mo.small,
            child: image == null ? const SizedBox.shrink() : RawImage(key: const ValueKey('look-image'), image: image, fit: BoxFit.cover, filterQuality: FilterQuality.low),
          ),
        ]),
      ),
    );
  }
}

/// The edge characters of a pad: 12 px, weight 500, white at 80 % with a soft shadow like the icons.
const TextStyle kPadEdgeStyle = TextStyle(
  fontSize: 12,
  height: 1,
  fontWeight: FontWeight.w500,
  color: Color(0xF2FFFFFF),
  // readable on the light end of a pad too: a tight dark edge plus a soft halo
  shadows: [Shadow(color: Color(0xE6000000), blurRadius: 1.5), Shadow(color: Color(0x99000000), blurRadius: 4), Shadow(color: Color(0x66000000), blurRadius: 8)],
);

/// First-use hint near the pad: one short line, shown until the first touch, once per install.
class PadHintPill extends StatelessWidget {
  const PadHintPill({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: Sp.l, vertical: Sp.s),
      decoration: BoxDecoration(color: c.surfaceHi, borderRadius: BorderRadius.circular(20), border: Border.all(color: c.sep)),
      child: Text('在盘面上拖动圆点来调整', style: T.cap(c.text, w: FontWeight.w500)),
    );
  }
}

/// The pad's handle: a white-ceramic knob. It follows the finger 1:1 while held (and is 1.18 times larger, 150 ms decelerating, no
/// bounce); a jump of the value while nobody holds it (reset, another category, an action) glides 0.46 s along the brush curve.
class PadCursor extends StatefulWidget {
  const PadCursor({super.key, required this.source, required this.radius, required this.drag});
  final PadSource source;
  final double radius;
  final ValueListenable<bool> drag;

  @override
  State<PadCursor> createState() => _PadCursorState();
}

class _PadCursorState extends State<PadCursor> with TickerProviderStateMixin {
  late BrushGlide _x, _y;
  late final GlideSlot _slot;
  late final AnimationController _grow = AnimationController(vsync: this, duration: const Duration(milliseconds: 150));

  @override
  void initState() {
    super.initState();
    final v = widget.source.view;
    // a copy replacing another (the category changed) starts where that one stood and glides to its own value
    _slot = GlideSlot.open('pad-cursor', () => [_x.value, _y.value]);
    final from = _slot.start;
    _x = BrushGlide(this, value: from?[0] ?? v.x);
    _y = BrushGlide(this, value: from?[1] ?? v.y);
    if (from != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_slot.replaced) {
          _sync();
        } else {
          _x.jump(widget.source.view.x);
          _y.jump(widget.source.view.y);
        }
      });
    }
    widget.source.changes.addListener(_sync);
    widget.drag.addListener(_held);
  }

  @override
  void didUpdateWidget(PadCursor old) {
    super.didUpdateWidget(old);
    if (old.source != widget.source) {
      old.source.changes.removeListener(_sync);
      widget.source.changes.addListener(_sync);
      final v = widget.source.view;
      _x.jump(v.x);
      _y.jump(v.y);
    }
  }

  void _sync() {
    if (!mounted) return;
    final v = widget.source.view;
    if (widget.drag.value) {
      _x.jump(v.x);
      _y.jump(v.y);
    } else {
      final reduce = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
      _x.glideTo(v.x, reduceMotion: reduce);
      _y.glideTo(v.y, reduceMotion: reduce);
    }
  }

  void _held() {
    if (widget.drag.value) {
      _grow.animateTo(1, curve: Curves.easeOutCubic);
    } else {
      _grow.animateTo(0, curve: Curves.easeOutCubic);
    }
  }

  @override
  void dispose() {
    _slot.close('pad-cursor');
    widget.source.changes.removeListener(_sync);
    widget.drag.removeListener(_held);
    _x.dispose();
    _y.dispose();
    _grow.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final src = widget.source;
    return AnimatedBuilder(
      animation: Listenable.merge([_x, _y, _grow]),
      builder: (context, _) => CustomPaint(
        painter: PadCursorPainter(_x.value, _y.value, src.limits, widget.radius,
            scale: 1 + 0.18 * _grow.value, top: c.ceramic.knobTop, bottom: c.ceramic.knobBottom, shadows: c.dark ? Ceramic.knobShadowDark : Ceramic.knobShadowLight),
      ),
    );
  }
}

/// The strength bar's body: a groove, the tertiary glaze from the bottom (left) up to the knob, the middle line (100 %) and a white
/// ceramic knob. The knob follows the finger 1:1; a jump while nobody holds it glides 0.46 s (brush curve).
class _StripView extends StatefulWidget {
  const _StripView({required this.source, required this.horizontal, required this.drag});
  final PadSource source;
  final double horizontal;
  final ValueListenable<bool> drag;

  @override
  State<_StripView> createState() => _StripViewState();
}

class _StripViewState extends State<_StripView> with TickerProviderStateMixin {
  late final GlideSlot _slot = GlideSlot.open('strip', () => [_a.value]);
  late final BrushGlide _a = BrushGlide(this, value: _slot.start?[0] ?? widget.source.view.a);
  late final AnimationController _press = AnimationController(vsync: this, duration: MatMotion.pressDown, reverseDuration: MatMotion.pressUp);

  @override
  void initState() {
    super.initState();
    if (_slot.start != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_slot.replaced) {
          _sync();
        } else {
          _a.jump(widget.source.view.a);
        }
      });
    }
    widget.source.changes.addListener(_sync);
    widget.drag.addListener(_held);
  }

  @override
  void didUpdateWidget(_StripView old) {
    super.didUpdateWidget(old);
    if (old.source != widget.source) {
      old.source.changes.removeListener(_sync);
      widget.source.changes.addListener(_sync);
      _a.jump(widget.source.view.a);
    }
  }

  void _sync() {
    if (!mounted) return;
    final a = widget.source.view.a;
    if (widget.drag.value) {
      _a.jump(a);
    } else {
      _a.glideTo(a, reduceMotion: MediaQuery.maybeDisableAnimationsOf(context) ?? false);
    }
  }

  void _held() => widget.drag.value ? _press.forward() : _press.reverse();

  @override
  void dispose() {
    _slot.close('strip');
    widget.source.changes.removeListener(_sync);
    widget.drag.removeListener(_held);
    _a.dispose();
    _press.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final hz = widget.horizontal;
    const knob = 28.0;
    return LayoutBuilder(builder: (context, cons) {
      final w = cons.maxWidth, h = cons.maxHeight;
      return AnimatedBuilder(
        animation: Listenable.merge([_a, _press]),
        builder: (context, _) {
          final a = _a.value;
          final y = stripToLocal(h, a), x = w - stripToLocal(w, a);
          final p = Offset.lerp(Offset(w / 2, y), Offset(x, h / 2), hz)!;
          final filled = Rect.lerp(Rect.fromLTRB(5, y, w - 5, h - 5), Rect.fromLTRB(5, 5, x, h - 5), hz)!;
          final my = h * 0.5;
          return Stack(clipBehavior: Clip.none, children: [
            Positioned.fill(child: CeramicWell(radius: math.min(24, math.min(w, h) / 2))),
            if (filled.width > 2 && filled.height > 2)
              Positioned.fromRect(rect: filled, child: GlazeFill(tones: c.glaze.on, radius: math.min(14, math.min(filled.width, filled.height) / 2), thin: true)),
            Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(
                  painter: _MidLine(Offset.lerp(Offset(10, my), Offset(w / 2, 10), hz)!, Offset.lerp(Offset(w - 10, my), Offset(w / 2, h - 10), hz)!, c.text2.withValues(alpha: 0.45)),
                ),
              ),
            ),
            Positioned(left: p.dx - knob / 2, top: p.dy - knob / 2, width: knob, height: knob, child: CeramicKnob(diameter: knob, press: _press.value)),
          ]);
        },
      );
    });
  }
}

class _MidLine extends CustomPainter {
  const _MidLine(this.a, this.b, this.color);
  final Offset a, b;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) => canvas.drawLine(a, b, Paint()..color = color..strokeWidth = 1);
  @override
  bool shouldRepaint(_MidLine o) => o.a != a || o.b != b || o.color != color;
}
