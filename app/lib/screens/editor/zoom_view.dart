// Zoomable photo stage of the editor: pure display + motion. It owns no gesture recognizers; the
// editor's single gesture arbiter (lib/editor/gesture_arbiter.dart) drives it through the
// [ZoomController]: pinch / pan with momentum and hard edge clamping, double-tap fit <-> 2x about the
// tap, and continuous neighboring pages with the editor's replaceable settle token. Zoom range 1x-8x.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';

import '../../editor/editor_motion.dart';
import '../../services/perf_probe.dart';

const double kZoomMax = 8;
const double kZoomDouble = 2;

/// Lets the page read the zoom state and drive the view.
class ZoomController extends ChangeNotifier {
  double scale = 1;
  Offset offset = Offset.zero;
  _ZoomViewState? _view;

  /// True once the picture is meaningfully magnified.
  bool get zoomed => scale > 1.02;

  /// Size of the frame at fit zoom and of the viewport (0 until laid out).
  Size get frame => _view?._frame ?? Size.zero;
  Size get viewport => _view?._vp ?? Size.zero;
  Rect get visibleViewport => _view?._visibleRect(scale) ?? (Offset.zero & viewport);

  void _set(double s, Offset o) {
    if (s == scale && o == offset) return;
    scale = s;
    offset = o;
    notifyListeners();
  }

  /// Back to fit. [animate] glides, otherwise it jumps (used when switching photo).
  void reset({bool animate = false}) {
    final v = _view;
    if (v != null) {
      v._resetTo(animate);
    } else {
      _set(1, Offset.zero);
    }
  }

  // ---- driven by the gesture arbiter ----
  void scaleStart(Offset focal) => _view?._scaleStart(focal);
  void scaleUpdate(Offset focal, double scale) => _view?._scaleUpdate(focal, scale);
  void scaleEnd(Offset velocity) => _view?._scaleEnd(velocity);
  void panBy(Offset d) => _view?._panBy(d);
  void panEnd(Offset velocity) => _view?._panEnd(velocity);
  void doubleTap(Offset at) => _view?._doubleTap(at);

  /// Animates to [targetScale] keeping the view centre (the 1:1 button).
  void zoomTo(double targetScale) => _view?._animateTo(targetScale.clamp(1.0, kZoomMax), offset * (targetScale / scale));

  void pageDrag(double dx) => _view?._pageDrag(dx);
  void pageEnd(double total, double vx, ValueChanged<int> onSwipe) => _view?._pageEnd(total, vx, onSwipe);
  void pageCancel() => _view?._pageSettle(0);
}

class ZoomView extends StatefulWidget {
  const ZoomView({
    super.key,
    required this.controller,
    required this.aspect,
    required this.builder,
    this.padding = const EdgeInsets.all(12),
    this.shiftY,
    this.onViewport,
    this.frameOverride,
    this.layoutMotion,
    this.viewportKey,
    this.verticalReveal,
    this.previous,
    this.next,
  });

  final ZoomController controller;

  /// Width / height of the picture frame.
  final double aspect;
  /// Animated frame bounds supplied by the editor; content draws with contain during a photo change.
  final Size? frameOverride;
  /// Coalesce viewport/detail work until the shared editor layout has settled.
  final Animation<double>? layoutMotion;
  /// Source identity, independent of callback closures and unchanged viewport geometry.
  final Object? viewportKey;
  final EdgeInsets? verticalReveal;
  final Widget? previous, next;

  /// Builds the picture at its fitted (unzoomed) frame size.
  final Widget Function(BuildContext context, Size frame) builder;

  /// Space kept around the picture at fit (system insets). Keep it symmetric: the frame is centred.
  final EdgeInsets padding;

  /// Extra vertical offset of the picture (window avoidance), animated by the page.
  final ValueListenable<double>? shiftY;

  /// Visible part of the frame (normalised 0..1), the zoom factor relative to fit and the frame size.
  /// Debounced while moving, immediate when the transform settles.
  final void Function(Rect visible, double scale, Size frame)? onViewport;

  @override
  State<ZoomView> createState() => _ZoomViewState();
}

class _ZoomViewState extends State<ZoomView> with TickerProviderStateMixin {
  ZoomController get zc => widget.controller;

  Size _vp = Size.zero;
  Size _frame = Size.zero;
  Offset get _vc => Offset(_vp.width / 2, _vp.height / 2);

  late final AnimationController _anim = AnimationController(vsync: this);
  late final AnimationController _fling = AnimationController.unbounded(vsync: this);
  late final AnimationController _page = AnimationController.unbounded(vsync: this);
  bool _preservePage = false;
  int _pageGeneration = 0;
  final GlobalKey _currentHitKey = GlobalKey();

  double _s0 = 1;
  Offset _t0 = Offset.zero, _f0 = Offset.zero;
  Timer? _vpTimer;
  (Rect, double, Size)? _lastReport;

  @override
  void initState() {
    super.initState();
    zc._view = this;
    zc.addListener(_changed);
    widget.layoutMotion?.addStatusListener(_layoutStatus);
  }

  @override
  void didUpdateWidget(ZoomView old) {
    super.didUpdateWidget(old);
    if (old.viewportKey != widget.viewportKey) {
      _lastReport = null;
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _report(); });
    }
    if (old.layoutMotion != widget.layoutMotion) {
      old.layoutMotion?.removeStatusListener(_layoutStatus);
      widget.layoutMotion?.addStatusListener(_layoutStatus);
    }
    if (old.controller != widget.controller) {
      old.controller._view = null;
      old.controller.removeListener(_changed);
      widget.controller._view = this;
      widget.controller.addListener(_changed);
    }
  }

  @override
  void dispose() {
    if (zc._view == this) zc._view = null;
    zc.removeListener(_changed);
    widget.layoutMotion?.removeStatusListener(_layoutStatus);
    _page.dispose();
    _vpTimer?.cancel();
    _anim.dispose();
    _fling.dispose();
    super.dispose();
  }

  void _layoutStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _report(); });
  }

  bool get _layoutMoving => widget.layoutMotion?.status == AnimationStatus.forward || widget.layoutMotion?.status == AnimationStatus.reverse;
  Duration get _motionDuration => EditorMotion.duration(MediaQuery.disableAnimationsOf(context) || MediaQuery.accessibleNavigationOf(context));

  void _changed() {
    _scheduleReport();
  }

  // ------------------------------------------------------------ geometry

  Offset _clampOffset(Offset t, double s, {bool pinching = false}) {
    // During the pinch keep the original finger space. On release the existing settle moves
    // to the revealed viewport's legal edges, rather than shifting the focal point mid-gesture.
    final visible = pinching ? Offset.zero & _vp : _visibleRect(s);
    final left = _vc.dx - _frame.width * s / 2, right = _vc.dx + _frame.width * s / 2;
    final top = _vc.dy - _frame.height * s / 2, bottom = _vc.dy + _frame.height * s / 2;
    // If revelation temporarily exposes more than the scaled picture, keep its base-viewport
    // travel rather than snapping it to the expanded clip's centre under the fingers.
    final yUnderfilled = bottom - top < visible.height;
    final baseTravelY = math.max(0.0, (_frame.height * s - _vp.height) / 2);
    return Offset(t.dx.clamp(math.min(0.0, visible.right - right), math.max(0.0, visible.left - left)),
      t.dy.clamp(yUnderfilled ? -baseTravelY : math.min(0.0, visible.bottom - bottom),
        yUnderfilled ? baseTravelY : math.max(0.0, visible.top - top)));
  }

  Rect _visibleRect(double scale) => _revealBounds(_vp, widget.verticalReveal, scale);

  void _stopMotion() {
    _anim.stop();
    _fling.stop();
  }

  void _resetTo(bool animate) {
    _stopMotion();
    if (!_preservePage) {
      _pageGeneration++;
      _page.stop();
      _page.value = 0;
    }
    if (animate) {
      _animateTo(1, Offset.zero);
    } else {
      zc._set(1, Offset.zero);
      _report();
    }
  }

  void _animateTo(double s, Offset o) {
    _stopMotion();
    final s0 = zc.scale, o0 = zc.offset;
    final target = _clampOffset(o, s);
    if ((s0 - s).abs() < 1e-4 && (o0 - target).distance < 0.5) {
      zc._set(s, target);
      _report();
      return;
    }
    _anim.value = 0; // before listening: resetting a finished run reports `dismissed`
    _anim.duration = _motionDuration;
    EditorMotion.mark('zoom', 'start');
    final curve = CurvedAnimation(parent: _anim, curve: EditorMotion.curve);
    void tick() {
      final k = curve.value;
      zc._set(s0 + (s - s0) * k, Offset.lerp(o0, target, k)!);
    }

    void done(AnimationStatus st) {
      if (st == AnimationStatus.completed || st == AnimationStatus.dismissed) {
        _anim.removeStatusListener(done);
        curve.removeListener(tick);
        curve.dispose();
        EditorMotion.mark('zoom', 'end');
        if (st == AnimationStatus.completed) _report();
      }
    }

    curve.addListener(tick);
    _anim.addStatusListener(done);
    _anim.forward();
  }

  // ------------------------------------------------------------ pinch / pan

  void _scaleStart(Offset focal) {
    _stopMotion();
    _s0 = zc.scale;
    _t0 = zc.offset;
    _f0 = focal;
    if (_page.value != 0) _pageSettle(0);
  }

  void _scaleUpdate(Offset focal, double scale) {
    final s = (_s0 * scale).clamp(0.85, kZoomMax * 1.25);
    // Keep the content point that was under the start focal point under the current focal point.
    final q = _vc + (_f0 - _vc - _t0) / _s0;
    final t = focal - _vc - (q - _vc) * s;
    zc._set(s, _clampOffset(t, s, pinching: widget.verticalReveal != null));
  }

  void _scaleEnd(Offset v) {
    final s = zc.scale;
    if (s < 1 || s > kZoomMax) {
      _animateTo(s.clamp(1.0, kZoomMax), zc.offset);
      return;
    }
    final clamped = _clampOffset(zc.offset, s);
    if (clamped != zc.offset) {
      _animateTo(s, clamped);
      return;
    }
    if (zc.zoomed && v.distance > 120) {
      _startFling(v);
    } else {
      _report();
    }
  }

  void _panBy(Offset d) {
    _stopMotion();
    zc._set(zc.scale, _clampOffset(zc.offset + d, zc.scale));
  }

  void _panEnd(Offset v) {
    if (zc.zoomed && v.distance > 120) {
      _startFling(v);
    } else {
      _report();
    }
  }

  void _startFling(Offset v) {
    final o = zc.offset, s = zc.scale;
    final sx = FrictionSimulation(0.12, o.dx, v.dx);
    final sy = FrictionSimulation(0.12, o.dy, v.dy);
    final secs = math.min(1.6, math.max(_settle(sx, v.dx), _settle(sy, v.dy)));
    _fling.value = 0;
    void tick() {
      final t = _fling.value;
      final raw = Offset(sx.x(t), sy.x(t));
      final c = _clampOffset(raw, s);
      zc._set(s, c);
      // Hitting an edge kills that axis' momentum instead of sliding along it.
      if (c.dx != raw.dx && c.dy != raw.dy) _fling.stop();
    }

    _fling.addListener(tick);
    _fling.animateTo(secs, duration: Duration(milliseconds: (secs * 1000).round()), curve: Curves.linear).whenComplete(() {
      _fling.removeListener(tick);
      _report();
    });
  }

  double _settle(FrictionSimulation sim, double v) {
    if (v.abs() < 1) return 0;
    var t = 0.0;
    while (t < 1.6 && !sim.isDone(t)) {
      t += 0.05;
    }
    return t;
  }

  void _doubleTap(Offset at) {
    if (zc.zoomed) {
      _animateTo(1, Offset.zero);
    } else {
      const s = kZoomDouble;
      final q = _vc + (at - _vc - zc.offset) / zc.scale;
      _animateTo(s, -(q - _vc) * s);
    }
  }

  // ------------------------------------------------------------ page drag (browse mode, fit zoom)

  void _pageDrag(double dx) {
    _pageGeneration++;
    _page.stop();
    _page.value += dx;
  }

  void _pageSettle(double vx) {
    EditorMotion.mark('page', 'start');
    _page.animateTo(0, duration: _motionDuration, curve: EditorMotion.curve).whenCompleteOrCancel(() => EditorMotion.mark('page', 'end'));
  }

  void _pageEnd(double total, double vx, ValueChanged<int> onSwipe) {
    final w = math.max(1.0, _vp.width);
    final dir = total < 0 ? 1 : -1;
    final neighbor = dir > 0 ? widget.next : widget.previous;
    final commit = neighbor != null && (total.abs() > w * 0.35 || (vx.abs() > 600 && total.abs() > 24));
    if (!commit) {
      _pageSettle(vx);
      return;
    }
    final gen = ++_pageGeneration;
    EditorMotion.mark('page', 'start');
    _page.animateTo(-dir * w, duration: _motionDuration, curve: EditorMotion.curve).orCancel.then((_) {
      if (!mounted || gen != _pageGeneration) return;
      // The neighbor is exactly centered before it becomes the editable current photo.
      _preservePage = true;
      try { onSwipe(dir); } finally { _preservePage = false; }
      _page.value = 0;
    }, onError: (_) {}).whenComplete(() => EditorMotion.mark('page', 'end'));
  }

  // ------------------------------------------------------------ viewport report

  void _scheduleReport() {
    if (widget.onViewport == null) return;
    _vpTimer?.cancel();
    _vpTimer = Timer(const Duration(milliseconds: 120), _report);
  }

  void _report() {
    _vpTimer?.cancel();
    if (_layoutMoving) return;
    final cb = widget.onViewport;
    if (cb == null || _frame.isEmpty) return;
    final s = zc.scale, c = _vc + zc.offset;
    final fr = Rect.fromCenter(center: c, width: _frame.width * s, height: _frame.height * s);
    final vis = fr.intersect(_visibleRect(s));
    if (vis.isEmpty) return;
    final n = Rect.fromLTRB(
      ((vis.left - fr.left) / fr.width).clamp(0.0, 1.0),
      ((vis.top - fr.top) / fr.height).clamp(0.0, 1.0),
      ((vis.right - fr.left) / fr.width).clamp(0.0, 1.0),
      ((vis.bottom - fr.top) / fr.height).clamp(0.0, 1.0),
    );
    final report = (n, math.max(1.0, s), _frame);
    if (_lastReport == report) return;
    _lastReport = report;
    cb(report.$1, report.$2, report.$3);
  }

  Widget _timed(BuildContext context, Size frame) {
    final t0 = PerfProbe.begin();
    final w = widget.builder(context, frame);
    PerfProbe.end('zv_inner', t0);
    return w;
  }

  // ------------------------------------------------------------ build

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, cons) {
    PerfProbe.count('zoomView');
      final vp = Size(cons.maxWidth, cons.maxHeight);
      final pad = widget.padding;
      final inner = Size(math.max(0, vp.width - pad.horizontal), math.max(0, vp.height - pad.vertical));
      var w = inner.width, h = w / widget.aspect;
      if (h > inner.height) {
        h = inner.height;
        w = h * widget.aspect;
      }
      final frame = widget.frameOverride ?? ((w > 0 && h > 0) ? Size(w, h) : Size.zero);
      if (frame != _frame || vp != _vp) {
        _frame = frame;
        _vp = vp;
        if (_clampOffset(zc.offset, zc.scale) != zc.offset) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) zc._set(zc.scale, _clampOffset(zc.offset, zc.scale));
          });
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _report();
        });
      }
      if (frame.isEmpty) return const SizedBox.shrink();
      return _RevealViewport(controller: zc, reveal: widget.verticalReveal, hitKey: _currentHitKey,
        child: SizedBox.expand(
          child: ListenableBuilder(
            listenable: Listenable.merge([widget.shiftY ?? const _NoListenable(), _page, zc]),
            child: Stack(clipBehavior: Clip.none, children: [
              if (widget.previous != null) Positioned(left: -vp.width, top: 0, width: vp.width, height: vp.height, child: IgnorePointer(child: Center(child: SizedBox(width: frame.width, height: frame.height, child: RepaintBoundary(child: widget.previous))))),
              if (widget.next != null) Positioned(left: vp.width, top: 0, width: vp.width, height: vp.height, child: IgnorePointer(child: Center(child: SizedBox(width: frame.width, height: frame.height, child: RepaintBoundary(child: widget.next))))),
              Positioned.fill(child: ListenableBuilder(listenable: zc,
                child: Center(child: SizedBox(width: frame.width, height: frame.height, child: RepaintBoundary(child: _timed(context, frame)))),
                builder: (context, child) => Transform(key: _currentHitKey, alignment: Alignment.center,
                  transform: Matrix4.translationValues(zc.offset.dx, zc.offset.dy, 0) * Matrix4.diagonal3Values(zc.scale, zc.scale, 1), child: child))),
            ]),
            builder: (context, child) {
              final sy = widget.shiftY?.value ?? 0;
              return Transform(
                alignment: Alignment.center,
                transform: Matrix4.translationValues(_page.value, zc.zoomed ? 0 : sy, 0),
                child: child,
              );
            },
          ),
        ),
      );
    });
  }
}

class _NoListenable implements Listenable {
  const _NoListenable();
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
}

Rect _revealBounds(Size size, EdgeInsets? reveal, double scale) {
  final t = EditorMotion.curve.transform(((scale - 1) / .2).clamp(0.0, 1.0));
  return Rect.fromLTRB(0, -(reveal?.top ?? 0) * t, size.width, size.height + (reveal?.bottom ?? 0) * t);
}

class _RevealViewport extends SingleChildRenderObjectWidget {
  const _RevealViewport({required this.controller, required this.reveal, required this.hitKey, required super.child});
  final ZoomController controller;
  final EdgeInsets? reveal;
  final GlobalKey hitKey;
  @override RenderObject createRenderObject(BuildContext context) => _RenderRevealViewport(controller, reveal, hitKey);
  @override void updateRenderObject(BuildContext context, _RenderRevealViewport renderObject) {
    renderObject..controller = controller..reveal = reveal..hitKey = hitKey;
  }
}

class _RenderRevealViewport extends RenderProxyBox {
  _RenderRevealViewport(this._controller, this._reveal, this.hitKey);
  ZoomController _controller;
  EdgeInsets? _reveal;
  GlobalKey hitKey;
  set controller(ZoomController value) {
    if (value == _controller) return;
    if (attached) _controller.removeListener(_changed);
    _controller = value;
    if (attached) _controller.addListener(_changed);
    _changed();
  }
  set reveal(EdgeInsets? value) { if (value != _reveal) { _reveal = value; _changed(); } }
  void _changed() { markNeedsPaint(); markNeedsSemanticsUpdate(); }
  Rect get bounds => _revealBounds(size, _reveal, _controller.scale);
  @override void attach(PipelineOwner owner) { super.attach(owner); _controller.addListener(_changed); }
  @override void detach() { _controller.removeListener(_changed); super.detach(); }
  @override Rect get paintBounds => hasSize ? bounds : Rect.zero;
  @override Rect? describeApproximatePaintClip(RenderObject child) => bounds;
  @override void paint(PaintingContext context, Offset offset) => context.pushClipRect(needsCompositing, offset, bounds, super.paint, clipBehavior: Clip.hardEdge);
  @override bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!bounds.contains(position)) return false;
    if (hitTestChildren(result, position: position)) { result.add(BoxHitTestEntry(this, position)); return true; }
    // A transformed local handle outside the base viewport still belongs to the current photo.
    final target = hitKey.currentContext?.findRenderObject();
    if (target is RenderBox && !size.contains(position)) {
      return result.addWithPaintTransform(transform: target.getTransformTo(this), position: position,
        hitTest: (result, at) => target.hitTest(result, position: at));
    }
    return false;
  }
}
