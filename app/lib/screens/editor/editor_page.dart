// Viewer / editor, interaction v2 (requirements 4.15). The photo fills the screen; a floating top
// bar, a category dock and up to two floating category windows sit on top. One pointer listener
// ([EditorGestureSurface]) feeds a gesture state machine; the page itself never rebuilds per
// pointer move: every moving part listens to its own small notifier.
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';

import '../../platform/mac_capture.dart';
import '../../services/base_swatches.dart' show SwatchSource;
import '../../editor/fold_layout.dart';
import '../../editor/editor_motion.dart';
import '../../editor/handedness.dart';
import '../../editor/haptics.dart';
import '../../editor/panel_layout.dart';
import '../../editor/window_manager.dart';
import '../../model/catalog.dart';
import '../../model/pad_model.dart';
import '../../model/params.dart';
import '../../models.dart';
import '../../services/editor_engine.dart';
import '../../services/library_prune.dart' show SourceFailure;
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/icons.dart';
import '../../widgets/photo_art.dart';
import '../../widgets/desktop_photos.dart';
import '../publish/publish_page.dart';
import '../photo_actions.dart';
import 'fold_panels.dart';
import 'fold_surfaces.dart';
import 'page_photo_preview.dart';
import 'pad_dock.dart';
import 'pad_panel.dart';
import '../home/library_controls.dart';
import 'editor_controller.dart';
import 'editor_overlays.dart';
import 'gesture_surface.dart';
import '../../services/local_ai.dart';
import 'pad_widgets.dart' show PadHintPill;
import 'local_panel.dart' show LocalHeader, LocalToolStrip, actionsBodyNeed, localToolsShown, portraitBodyNeed, shapeCardBodyNeed, toolStripH;
import 'local_layer.dart';
import 'sync_dialog.dart';
import 'zoom_view.dart';
import '../../services/perf_probe.dart';

/// Opens the viewer / editor on [photoId] (full-screen route; the global navigation is hidden).
void openEditor(BuildContext context, AppState app, String photoId, {List<String>? viewerIds, EGroup? initialGroup, String? initialRow, bool initialCollapsed = false, String? initialHold, (double, double, double)? initialZoom}) {
  OpenTiming.tap();
  // The RAW decode starts with the tap, not with the first build of the editor page (a frame or more later, and then after the placeholder's head
  // start): the editor claims the same session. A no-op when the finger-down warm-up already opened it, or without the engine.
  final tapped = app.photoById(photoId);
  if (tapped != null) unawaited(app.sessions.get(tapped));
  Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => EditorPage(app: app, photoId: photoId, viewerIds: viewerIds, initialGroup: initialGroup, initialRow: initialRow, initialCollapsed: initialCollapsed, initialHold: initialHold, initialZoom: initialZoom)));
}

class EditorPage extends StatefulWidget {
  const EditorPage({super.key, required this.app, required this.photoId, this.viewerIds, this.resamplePointers = true, this.lookSwatchSource, this.initialGroup, this.initialRow, this.initialCollapsed = false, this.initialHold, this.localAi, this.initialZoom});
  final AppState app;
  final String photoId;
  final List<String>? viewerIds;

  /// Merge pointer events per frame (requirements 4.15.16). Tests switch it off.
  final bool resamplePointers;

  /// Opens with this category (and parameter row, folded or not) selected: debug deep link and tests.
  final EGroup? initialGroup;
  final String? initialRow;
  final bool initialCollapsed;

  /// Debug link / tests: shows the hold popup of this pad category (name) without a finger.
  final String? initialHold;

  /// Test hook: the AI masks service of 局部 (null = the engine's when the native library is there).
  final LocalAi? localAi;

  /// Debug link: (scale, x, y) zooms the photo to [scale] about the screen point (x, y as fractions of the screen) once it is shown.
  final (double, double, double)? initialZoom;

  /// Test hook: replaces the engine query for the film pads' effective ranges.

  /// Test hook: where the colour looks' swatches come from (photo id, current base id).
  final SwatchSource Function(String photoId, String? baseId)? lookSwatchSource;
  @override
  State<EditorPage> createState() => _EditorPageState();
}

/// The least height the photo keeps while the shape card is open (the card scrolls for the rest).
const double kCardPhotoMinH = 150;

class _EditorPageState extends State<EditorPage> with TickerProviderStateMixin, WidgetsBindingObserver {
  AppState get app => widget.app;
  List<Photo> get _viewerPhotos => widget.viewerIds == null ? app.editable : [
    for (final id in widget.viewerIds!)
      if (app.photoById(id) case final Photo ph when ph.openable) ph,
  ];
  late String id = widget.photoId;
  late final EditorEngine engine = EditorEngine(app);
  final ZoomController zoom = ZoomController();
  late final WindowManager wm;
  late final EditorController ctl;
  late final Haptics haptics = Haptics(enabled: app.settings.haptics);
  /// Progress of the layout transition (photo region, panel and dock move from the previous geometry to the target).
  late final AnimationController _t = AnimationController(vsync: this, value: 1);
  double _lastAspect = 0;

  FoldPlan _plan = FoldPlan.none;
  bool _lastPortrait = false, _lastPortraitKnown = false;
  bool menuOpen = false;
  final GlobalKey _moreAnchorKey = GlobalKey();
  Set<EditorToolbarAction> _toolbarOverflow = {};
  final Map<String, (String?, ui.Image)> _pagePreviews = {};

  void _retainPagePreview(Photo photo, ui.Image image) {
    _pagePreviews.remove(photo.id)?.$2.dispose();
    _pagePreviews[photo.id] = (photo.previewPath, image.clone());
    while (_pagePreviews.length > 3) {
      final old = _pagePreviews.keys.firstWhere((key) => key != id);
      _pagePreviews.remove(old)?.$2.dispose();
    }
  }

  /// A cover-size window (docs/design/foldables.md section 9): the photo to look at, previous / next, 发布; the editing waits for a larger window.
  bool _cover = false;
  String? _newestId; // the newest photo seen while in a cover-size window: when it arrives from the camera the viewer follows it
  int lastRev = 0;
  bool _resampling = false;

  bool get _desktop => defaultTargetPlatform == TargetPlatform.macOS;
  bool _showLibrary = true;

  Photo get ph => app.photoById(id)!;

  @override
  void initState() {
    super.initState();
    final s = app.settings;
    final side = _desktop || s.handedness == 1 ? Hand.left : (s.handedness == 2 ? Hand.right : (s.handSide == 0 ? Hand.left : Hand.right));
    wm = WindowManager(side: side);
    ctl = EditorController(
      app: app,
      photoId: () => id,
      engine: engine,
      zoom: zoom,
      wm: wm,
      haptics: haptics,
      hand: HandednessInferrer(screenWidth: 412, initial: side),
      analysis: () => _analysis(ph, false),
      onSwipe: _go,
      onToggleImmersive: () => ctl.immersive.value = !ctl.immersive.value,
      lookSwatchSource: widget.lookSwatchSource,
      localAi: widget.localAi ?? (app.sessions.available ? EngineLocalAi(app) : const NoLocalAi()),
    );
    lastRev = app.editRevision;
    WidgetsBinding.instance.addObserver(this);
    app.addListener(_onApp);
    app.editTick.addListener(_onApp);
    wm.addListener(_onWm);
    ctl.edits.addListener(_onEdits);
    ctl.local.addListener(_onEdits); // the tool strip's line is reserved only while a tool shows
    ctl.editingRow.addListener(_onEdits);
    ctl.dragging.addListener(_onDragging);
    _t.addListener(() => _panelRect.value = _geoNow().panel);
    engine.attach(ph, neighbors: _neighborsOf(id));
    WidgetsBinding.instance.addPostFrameCallback((_) => OpenTiming.mark('editor_first_frame'));
    if (widget.initialGroup != null || widget.initialHold != null) WidgetsBinding.instance.addPostFrameCallback((_) => _applyInitial());
    final iz = widget.initialZoom;
    if (iz != null) {
      Future<void>.delayed(const Duration(milliseconds: 1500), () {
        final s = _env?.size;
        if (!mounted || s == null) return;
        final f = Offset(s.width * iz.$2, s.height * iz.$3);
        zoom.scaleStart(f);
        zoom.scaleUpdate(f, iz.$1);
        zoom.scaleEnd(Offset.zero);
      });
    }
    if (widget.resamplePointers) {
      GestureBinding.instance.resamplingEnabled = true;
      _resampling = true;
    }
  }

  @override
  void dispose() {
    if (_resampling) GestureBinding.instance.resamplingEnabled = false;
    WidgetsBinding.instance.removeObserver(this);
    ctl.local.releaseAi(); // leaving the editor: the models and the tap encoder go
    app.removeListener(_onApp);
    app.editTick.removeListener(_onApp);
    wm.removeListener(_onWm);
    ctl.edits.removeListener(_onEdits);
    ctl.local.removeListener(_onEdits);
    ctl.editingRow.removeListener(_onEdits);
    ctl.dragging.removeListener(_onDragging);
    final p = app.photoById(id);
    if (p != null && !app.isDeletingPhoto(p.id)) Future.microtask(() => app.commitEdit(p));
    zoom.dispose();
    _t.dispose();
    _geoRev.dispose();
    _panelRect.dispose();
    ctl.dispose();
    wm.dispose();
    engine.dispose();
    for (final cached in _pagePreviews.values) { cached.$2.dispose(); }
    _pagePreviews.clear();
    super.dispose();
  }

  void _applyInitial() {
    final g = widget.initialGroup;
    final hold = PadCat.values.where((c) => c.name == widget.initialHold).firstOrNull;
    if (mounted && hold != null) ctl.hold.value = HoldPopup(hold, _env == null ? 200 : _env!.size.width / 2);
    if (!mounted || g == null) return;
    ctl.showCategory(g);
    // initialRow names the layer: items (分项), map (胶片地图), curve / hsl / grade / paper (the complex editors)
    switch (widget.initialRow) {
      case 'items':
        ctl.setItemised(true);
      case 'map':
        ctl.setFilmMap(true);
      case 'curve':
        ctl.openExtra(PanelExtra.curve);
      case 'hsl':
        ctl.openExtra(PanelExtra.hsl);
      case 'grade':
        ctl.openExtra(PanelExtra.grade);
      case 'paper':
        ctl.openExtra(PanelExtra.paper);
      case 'tone':
        ctl.openExtra(PanelExtra.tone);
    }
    if (widget.initialCollapsed) wm.setCollapsed(g, true);
  }

  /// The system is short of memory: the AI models (and the tap encoder) are freed now instead of after their idle time.
  @override
  void didHaveMemoryPressure() => ctl.local.releaseAi();

  void _onApp() {
    if (!mounted) return;
    if (_cover) {
      // the latest photo arriving from the camera: a viewer resting on the newest one moves on to the new one
      final list = _viewerPhotos;
      if (list.isNotEmpty) {
        final newest = list.first.id;
        if (_newestId != null && newest != _newestId && id == _newestId && app.photoById(id) != null) _switchTo(list.first);
        _newestId = newest;
      }
    }
    haptics.enabled = app.settings.haptics;
    if (app.editRevision != lastRev) {
      lastRev = app.editRevision;
      engine.edited();
      // undo / redo / paste refresh the windows; a drag step is announced by the controller itself (first step only)
      if (!ctl.dragging.value) ctl.edits.value++;
    }
  }

  /// A new selection (or a changed crop) can change the controls the panel needs.
  void _onEdits() {
    if (mounted) WidgetsBinding.instance.addPostFrameCallback((_) => _retarget());
  }

  void _onDragging() {
    if (!ctl.dragging.value && mounted) WidgetsBinding.instance.addPostFrameCallback((_) => _retarget());
  }

  EGroup? _toastGroup;
  void _onWm() {
    // a tab switch ends the "已复位光线" style toast: it is about the page the user just left
    final g = wm.focused?.group;
    if (g != _toastGroup) {
      _toastGroup = g;
      final t = app.toast;
      if (t != null) app.clearToast(t.id);
    }
    if (mounted) WidgetsBinding.instance.addPostFrameCallback((_) => _retarget());
  }

  void _onViewport(Rect visible, double scale, Size frame) {
    final t0 = PerfProbe.begin();
    _onViewport2(visible, scale, frame);
    PerfProbe.end('viewport', t0);
  }

  void _onViewport2(Rect visible, double scale, Size frame) {
    final img = engine.image;
    if (img == null || !engine.live) return;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    engine.setDisplayLongEdge((math.max(frame.width, frame.height) * dpr).round());
    engine.setViewport(visible, scale * frame.width * dpr / img.width);
  }

  // ------------------------------------------------------------ adaptive panel layout (docs/design/editor-panel.md section 6)

  /// The current target geometry of photo region, panel and dock, and the one animated from.
  _PanelGeo? _to;
  _PanelGeo _from = _PanelGeo.empty;
  _Env? _env;
  PanelPlace _place = PanelPlace.bottom;
  String _placeKey = '';

  final ValueNotifier<int> _geoRev = ValueNotifier(0);
  final ValueNotifier<Rect> _panelRect = ValueNotifier(Rect.zero);

  _PanelGeo _geoNow() => _PanelGeo.lerp(_from, _to ?? _PanelGeo.empty, EditorMotion.curve.transform(_t.value));

  /// Solves the layout for the open category (or the browse layout without one). The placement (bottom / side) is
  /// chosen per category from its tallest control, so moving between its parameters never flips it; it is
  /// re-evaluated when the photo, the screen size, the category or the hand side changes, never during a drag.
  _PanelGeo _targetGeo() {
    if (_cover) {
      final e = _env!;
      // the photo takes the whole window above the bar of previous / next and the one line
      return _PanelGeo(
        region: Rect.fromLTRB(0, e.topBarBottom + 8, e.size.width, math.max(e.topBarBottom + 8, e.size.height - math.max(e.pad.bottom, 8.0) - kCoverBar)),
        panel: Rect.zero,
        // the dock keeps its phone place (not drawn here), so the geometry never animates it from nothing when the window grows
        dock: Rect.fromLTWH(e.marginL, e.size.height - e.dockBottom - padDockH(e.textScale), e.size.width - e.marginL - e.marginR, padDockH(e.textScale)),
        place: PanelPlace.bottom,
        open: false,
        group: null,
        collapsed: false,
      );
    }
    if (_plan.mode != FoldMode.none) return _foldGeo(_plan);
    final e = _env!;
    final w = wm.focused;
    final dockH = padDockH(e.textScale);
    final kb = e.keyboard > 0;
    final size = kb ? Size(e.size.width, e.size.height - e.keyboard) : e.size;
    final dockBottom = kb ? 8.0 : e.dockBottom;
    final dockTop = size.height - dockBottom - dockH;
    final full = Rect.fromLTRB(0, e.topBarBottom + 8, e.size.width, dockTop - 8);
    if (w == null) {
      return _PanelGeo(
        region: full,
        panel: Rect.fromLTWH(e.marginL, dockTop - 8, e.size.width - e.marginL - e.marginR, 0),
        dock: Rect.fromLTWH(e.marginL, dockTop, e.size.width - e.marginL - e.marginR, dockH),
        place: PanelPlace.bottom,
        open: false,
        group: null,
        collapsed: false,
      );
    }
    final regionTop = e.topBarBottom + 8;
    final aspect = _frameRatio(ph, false);
    final trailing = wm.side == Hand.right;
    final sw = sidePaneWidth(size.width);
    PanelLayout solve(PanelNeeds n, {PanelPlace? force}) => solvePanelLayout(
          size: size,
          regionTop: regionTop,
          paneTop: regionTop,
          dockH: dockH,
          dockBottom: dockBottom,
          aspect: aspect,
          needBottom: n.bottom,
          needSide: n.side,
          needSideMin: isWideLow(size) ? math.min(n.sideMin, math.max(0, size.height - dockBottom - dockH - 8 - regionTop)) : n.sideMin,
          growBottom: n.growBottom,
          growSide: n.growSide,
          growMin: n.growMin,
          trailing: trailing,
          photoInsetH: e.photoPad.horizontal / 2,
          margin: e.marginL,
          force: force ?? (isWideLow(size) ? PanelPlace.side : null),
          // beside the pane the top bar is a vertical rail on the photo column's outer edge: the photo takes the full height
          sideTop: regionTop,
          sideLead: trailing ? e.marginL : e.marginR,
        );
    // The panel is as tall as its category needs and never changes height within it; the placement (bottom / side) is
    // decided per category, screen, photo and hand side, never during a drag.
    final region = dockTop - 8 - regionTop;
    // 局部's header lines under the title (the area chips, and the 光线 / 颜色 / 质地 switch where it has no room beside them): sized for the width
    // of the panel where it stands now (the placement is decided per category and screen, above), and the header builds with the same width,
    // so the panel height and the header agree
    var localHeaderExtra = 0.0;
    if (w.group == EGroup.local) {
      final panelW = _place == PanelPlace.side ? sw - e.marginL : math.min(size.width - 2 * e.marginL, kPanelMaxW);
      final inner = panelW - 2 * Sp.l;
      ctl.local.headerInnerW = inner;
      localHeaderExtra = LocalHeader.belowLinesFor(ctl.local, inner, e.textScale) * kHeaderH;
    }
    PanelNeeds needsFor({required bool collapsed, required bool itemised, double? bodyNeed, bool shortBody = false}) => panelNeeds(
        screenW: size.width, paneW: sw - e.marginL, screenH: e.size.height, region: region, photoW: size.width - e.photoPad.horizontal, aspect: aspect,
        textScale: e.textScale, collapsed: collapsed, itemised: itemised, headerExtra: localHeaderExtra, bodyNeed: bodyNeed, shortBody: shortBody);
    // heights follow the content of the layer (guidelines 15.1-7); a change between layers is animated by _retarget
    final bodyW = math.min(size.width - 2 * e.marginL, kPanelMaxW) - 2 * Sp.m;
    final localFlat = w.group == EGroup.local && !ctl.itemised;
    final portraitNeed = localFlat ? portraitBodyNeed(ctl.local, bodyW, e.textScale) : null;
    // the action card is as tall as its tiles, hung under the chips: no empty band where the pad was
    final actionsNeed = localFlat && portraitNeed == null ? actionsBodyNeed(ctl.local, bodyW, TextScaler.linear(e.textScale)) : null;
    // the shape card shows all three of its groups when the window has the room (its own scroll is for the rest)
    final cardNeed = localFlat && portraitNeed == null && actionsNeed == null ? shapeCardBodyNeed(ctl.local, bodyW, TextScaler.linear(e.textScale)) : null;
    PanelNeeds needs() => needsFor(
        collapsed: w.collapsed,
        itemised: ctl.itemised && (PadCatX.ofGroup(w.group) != null || w.group == EGroup.local),
        // the portrait chips are shorter than a pad: the panel is as tall as they are, no empty band under them
        bodyNeed: portraitNeed ?? actionsNeed ?? cardNeed,
        // the shape card too is its own content: on a tall photo the panel must not stop at the pad's least and cut the last group off
        shortBody: actionsNeed != null || cardNeed != null);
    final key = '${w.group.name}|${size.width.round()}x${size.height.round()}|${aspect.toStringAsFixed(3)}|$trailing|$id';
    if (key != _placeKey && !ctl.dragging.value) {
      _placeKey = key;
      _place = solve(needsFor(collapsed: false, itemised: false)).place;
    }
    final l = solve(needs(), force: _place);
    // a wide screen (the unfolded inner screen, a tablet) does not stretch the panel into a long strip
    var panel = l.panel;
    if (l.place == PanelPlace.bottom && panel.width > kPanelMaxW) panel = Rect.fromCenter(center: panel.center, width: kPanelMaxW, height: panel.height);
    // 局部: the tool strip (brush, ranges, 点选, 点一下祛斑, the parts) has a line under the photo while a tool that uses it is showing:
    // the region ends above it, the strip never lies over the photo, and with no tool the photo gets the line back (animated)
    var photoRegion = l.photoRegion;
    // a window too low for photo + panel (flip cover, wide-fold cover): the photo keeps a minimum visible height and the panel gives
    // way (its body shrinks / scrolls), so the panel never reaches up under the top bar or over the photo
    if (l.place == PanelPlace.bottom && !w.collapsed) {
      final regionBottom = dockTop - 8;
      // 分项 is the precise layer and takes what the window has: only the top bar stays clear of it, no photo minimum
      // the shape card is as tall as its three groups, but on a small phone the photo keeps a usable height and the card scrolls
      final minPhoto = cardNeed != null ? kCardPhotoMinH : kMinPhotoH;
      final maxH = ctl.itemised ? regionBottom - regionTop : regionBottom - regionTop - 8 - minPhoto;
      final minH = panelCollapsedH(e.textScale) + (w.group == EGroup.local ? kHeaderH : 0);
      if (panel.height > maxH && panel.height > minH) {
        final h = math.min(panel.height, math.max(maxH, minH));
        panel = Rect.fromLTWH(panel.left, regionBottom - h, panel.width, h);
        photoRegion = Rect.fromLTRB(photoRegion.left, regionTop, photoRegion.right, math.max(regionTop, panel.top - 8));
      }
    }
    if (w.group == EGroup.local && localToolsShown(ctl)) photoRegion = Rect.fromLTRB(photoRegion.left, photoRegion.top, photoRegion.right, math.max(photoRegion.top, photoRegion.bottom - toolStripH(photoRegion.width)));
    return _PanelGeo(
        region: photoRegion,
        panel: panel,
        dock: l.dock,
        place: l.place,
        open: true,
        group: w.group,
        collapsed: w.collapsed);
  }

  /// The fold layouts: the photo region from the plan (the workbench and the column are their own widgets); below the fold the
  /// ordinary panel and dock are laid into the area under it.
  _PanelGeo _foldGeo(FoldPlan p) {
    final e = _env!;
    final w = wm.focused;
    var region = p.photo;
    var panel = Rect.zero;
    // the dock keeps its phone place in every layout (not drawn in the workbench and the column), so the geometry never animates it from nothing
    final dockH = padDockH(e.textScale);
    final dockTop = e.size.height - e.dockBottom - dockH;
    final dock = Rect.fromLTWH(e.marginL, dockTop, e.size.width - e.marginL - e.marginR, dockH);
    if (p.mode == FoldMode.half && !p.hasHalves) {
      final cw = math.min(p.controls.width - e.marginL - e.marginR, kPanelMaxW);
      final left = p.controls.left + (p.controls.width - cw) / 2;
      panel = Rect.fromLTWH(left, p.controls.top, cw, math.max(0.0, dockTop - 8 - p.controls.top));
      ctl.local.headerInnerW = cw - 2 * Sp.l;
    }
    // 局部's tool strip hangs under the photo, as on the phone
    // (the wide, low window keeps the strip in its column: nothing but the corner buttons lies over or under the photo)
    if (!p.low && w?.group == EGroup.local && localToolsShown(ctl)) region = Rect.fromLTRB(region.left, region.top, region.right, math.max(region.top, region.bottom - toolStripH(region.width)));
    return _PanelGeo(region: region, panel: panel, dock: dock, place: PanelPlace.bottom, open: w != null, group: w?.group, collapsed: false);
  }

  /// A hand side chosen by hand (the column handle): kept for the session and the next editor; the passive
  /// inference stops moving it.
  void _setHand(Hand side) {
    ctl.handPinned = true;
    if (side == wm.side) return;
    wm.setSide(side, manual: true);
    final s = app.settings;
    s.handSide = side == Hand.left ? 0 : 1;
    if (s.handedness != 0) s.handedness = side == Hand.left ? 1 : 2;
    app.updateSettings((_) {});
  }

  /// What the fold layout was computed from: the page body is not rebuilt by the panel's own notifications, so a change here rebuilds it.
  String _foldSig = '';

  String _foldSigNow() {
    final g = wm.focused?.group;
    final controlWidth = _plan.mode == FoldMode.column ? _plan.controls.width : _plan.info.width;
    final lines = _plan.mode != FoldMode.none && g == EGroup.local && _env != null ? foldHeaderLines(ctl, controlWidth - 2 * Sp.l, _env!.textScale) : 0;
    return '${wm.side.name}|${g?.name}|$lines|${_frameRatio(ph, false).toStringAsFixed(3)}';
  }

  void _retarget() {
    if (!mounted || _env == null) return;
    if (_foldSigNow() != _foldSig) setState(() {});
    final next = _withFit(_targetGeo());
    if (next == _to) return;
    _from = _to == null ? next : _geoNow();
    _to = next;
    _t.value = 0;
    final reduce = MediaQuery.disableAnimationsOf(context) || MediaQuery.accessibleNavigationOf(context);
    EditorMotion.mark('layout', 'start');
    _t.animateTo(1, duration: EditorMotion.duration(reduce)).whenCompleteOrCancel(() => EditorMotion.mark('layout', 'end'));
    _panelRect.value = _geoNow().panel;
    _geoRev.value++;
  }

  /// Insets that fit the photo view into [_PanelGeo.region]; the view itself keeps its symmetric system insets
  /// (its zoom maths centres the frame), so the rest is applied as padding around it.
  EdgeInsets _regionInset() {
    final e = _env;
    if (e == null) return EdgeInsets.zero;
    final r = _geoNow().region, b = e.photoPad;
    return EdgeInsets.fromLTRB(
      math.max(0.0, r.left - b.left),
      math.max(0.0, r.top - b.top),
      math.max(0.0, e.size.width - r.right - b.right),
      math.max(0.0, e.size.height - r.bottom - b.bottom),
    );
  }

  // ------------------------------------------------------------ navigation

  _PanelGeo _withFit(_PanelGeo g) {
    final e = _env!;
    final b = e.photoPad;
    final r = g.region.intersect(Rect.fromLTRB(b.left, b.top, e.size.width - b.right, e.size.height - b.bottom));
    final a = _frameRatio(ph, false);
    final h = math.max(0.0, math.min(r.width / a, r.height));
    final shared = _plan.mode == FoldMode.bench || _plan.hasHalves || (_plan.mode == FoldMode.column && !_plan.low && _plan.split == null);
    return g.withFit(Rect.fromCenter(center: r.center, width: h * a, height: h), shared ? foldSurfaceRects(ctl, _plan, e.textScale) : null);
  }

  /// Next and previous photo of [of] in the editable list (prefetch targets).
  List<Photo> _navigationPhotos(String photoId) {
    final list = _viewerPhotos;
    if (!_desktop || !app.desktopSelection.contains(photoId)) return list;
    final ids = app.desktopSelection.toSet();
    return list.where((p) => ids.contains(p.id)).toList();
  }

  List<Photo> _neighborsOf(String of) {
    final list = _navigationPhotos(of);
    final i = list.indexWhere((p) => p.id == of);
    if (i < 0 || list.length < 2) return const [];
    final n = list[(i + 1) % list.length], pv = list[(i - 1 + list.length) % list.length];
    return n.id == pv.id ? [n] : [n, pv];
  }

  void _go(int delta) {
    final list = _navigationPhotos(id);
    if (list.isEmpty) return;
    var i = list.indexWhere((p) => p.id == id);
    if (i < 0) i = 0;
    final next = list[(i + delta + list.length) % list.length];
    _switchTo(next, announce: '${(i + delta + list.length) % list.length + 1} / ${list.length}');
  }

  void _switchTo(Photo next, {String? announce}) {
    final prev = ph;
    Future.microtask(() => app.commitEdit(prev));
    zoom.reset();
    ctl.compare.value = false;
    setState(() => id = next.id);
    ctl.local.photoChanged();
    engine.attach(next, neighbors: _neighborsOf(next.id));
    ctl.edits.value++;
    if (announce != null) ctl.showText(announce);
  }

  // ------------------------------------------------------------ derived data

  Analysis _analysis(Photo p, bool original) {
    if (engine.live) {
      final a = original ? engine.originalAnalysis : engine.analysis;
      if (a != null) return a;
    }
    final di = p.demo;
    if (di != null) {
      final spec = demoPhotos[di];
      final l = DemoEdit.of(app, p).look(spec, original);
      return Analysis.demo(spec, brightness: l.b, contrast: l.c);
    }
    return Analysis(List<double>.filled(64, 1 / 64), .1, .5, .9, p.nearest ?? 'mid-mid');
  }

  double _photoRatio(Photo p) => p.demo != null ? demoPhotos[p.demo!].ratio : (p.ratio ?? 1.5);

  double _frameRatio(Photo p, bool original) {
    if (engine.live && p.id == engine.photo?.id) {
      final ga = original ? null : engine.gpuAspect;
      if (ga != null) return ga;
      final img = original ? (engine.original ?? engine.image) : engine.image;
      if (img != null) return img.width / img.height;
      final pl = engine.placeholder;
      if (pl != null && p.ratio == null) return pl.width / pl.height;
    }
    final pr = _photoRatio(p);
    if (original) return pr;
    final e = p.edit;
    if (e.crop != 'orig') {
      final s = e.crop.split(':');
      final r = double.parse(s[0]) / double.parse(s[1]);
      return e.rot.isOdd || (e.rot ~/ 90).isOdd ? 1 / r : r;
    }
    return (e.rot ~/ 90).isOdd ? 1 / pr : pr;
  }

  /// The photo's picture; on a live photo the placeholder -> engine frame swap is a short cross-fade.
  Widget _art(Photo p, bool original) {
    final inner = _artNow(p, original);
    if (!engine.live) return inner;
    final real = original || engine.image != null || engine.gpuTextureId != null;
    return OpenTiming.legacy ? inner : ArtCrossFade(key: ValueKey('photo-art-${p.id}'), real: real, child: inner);
  }

  Widget _artNow(Photo p, bool original) {
    if (engine.live) {
      final tex = original ? null : engine.gpuTextureId; // zero-copy texture (stage d) while it is live
      if (tex != null) return macCaptureTexture(Texture(textureId: tex, filterQuality: FilterQuality.medium));
      final img = original ? (engine.original ?? engine.image) : engine.image;
      if (img != null) return RawImage(image: img, fit: BoxFit.cover);
      final pl = engine.placeholder;
      if (pl != null && (engine.placeholderDeveloped || !(p.status == PhotoStatus.done && p.previewPath != null))) {
        WidgetsBinding.instance.addPostFrameCallback((_) => OpenTiming.mark('first_pixels', extra: engine.placeholderDeveloped ? 'developed_1280' : 'embedded'));
        return RawImage(image: pl, fit: BoxFit.cover);
      }
      // the grid's own 400 px decode (same image-cache entry): on screen at once, sharper placeholder follows
      final cached = _pagePreviews[p.id];
      if (cached != null && cached.$1 == p.previewPath) return RawImage(image: cached.$2, fit: BoxFit.contain);
      return PhotoArt(p, key: ValueKey('photo-file-${p.id}'), cacheWidth: OpenTiming.legacy ? null : 400, onShown: () => OpenTiming.mark('first_pixels', extra: 'thumbnail'));
    }
    final pr = _photoRatio(p);
    final e = p.edit;
    final Widget art = PhotoArt(p, key: ValueKey('photo-file-${p.id}'), demoEdit: p.demo != null ? DemoEdit.of(app, p) : null, original: original);
    Widget inner = SizedBox(width: pr * 100, height: 100, child: art);
    if (!original) {
      if ((e.rot ~/ 90) % 2 == 1) inner = RotatedBox(quarterTurns: e.rot ~/ 90, child: inner);
      if (e.rot == 180) inner = RotatedBox(quarterTurns: 2, child: inner);
      if (e.flip) inner = Transform.flip(flipX: true, child: inner);
      final s = e.value('straighten');
      if (s != 0) {
        inner = Transform.rotate(angle: s * math.pi / 180, child: Transform.scale(scale: 1 + s.abs() / 45 * 0.7, child: inner));
      }
    }
    return FittedBox(fit: BoxFit.cover, clipBehavior: Clip.hardEdge, child: inner);
  }

  // ------------------------------------------------------------ build

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Scaffold(
      backgroundColor: c.stage,
      resizeToAvoidBottomInset: false,
      body: ListenableBuilder(
        listenable: Listenable.merge([wm, zoom, ctl.immersive, ctl.editingRow, ctl.edits, ctl.local]),
        builder: (context, child) => PopScope(
          canPop: !menuOpen && ctl.canPop,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            if (menuOpen) {
              setState(() => menuOpen = false);
            } else if (!ctl.handleBack()) {
              Navigator.of(context).pop(); // canPop was stale: nothing transient is open, so back leaves
            }
          },
          child: child!,
        ),
        child: _desktop ? _desktopEditor() : LayoutBuilder(builder: _body),
      ),
    );
  }

  double _thumbnailSize = .5;

  Widget _desktopEditor() {
    final c = context.c;
    return Focus(
      autofocus: true,
      onKeyEvent: (_, event) {
        final target = FocusManager.instance.primaryFocus?.context;
        if (event is! KeyDownEvent || target?.findAncestorWidgetOfExactType<EditableText>() != null) {
          return KeyEventResult.ignored;
        }
        final keys = HardwareKeyboard.instance;
        final key = event.logicalKey;
        if (keys.isMetaPressed && key == LogicalKeyboardKey.keyZ) {
          if (keys.isShiftPressed) {
            app.redo(id);
          } else {
            app.undo(id);
          }
        } else if (keys.isMetaPressed && keys.isAltPressed && key == LogicalKeyboardKey.keyR) {
          setState(() => _showLibrary = !_showLibrary);
        } else if (keys.isMetaPressed && key == LogicalKeyboardKey.keyE) {
          app.saveOneToAlbum(ph);
        } else if (!keys.isMetaPressed && key == LogicalKeyboardKey.arrowLeft) {
          _go(-1);
        } else if (!keys.isMetaPressed && key == LogicalKeyboardKey.arrowRight) {
          _go(1);
        } else if (key == LogicalKeyboardKey.backslash) {
          ctl.toggleCompareA11y();
        } else {
          return KeyEventResult.ignored;
        }
        return KeyEventResult.handled;
      },
      child: LayoutBuilder(
        builder: (context, bounds) {
          final wide = bounds.maxWidth >= 1060;
          final photos = _navigationPhotos(id);
          ctl.controlsHome = true;
          ctl.docked = true;
          ctl.availableHeight = bounds.maxHeight;
          ctl.hand.screenWidth = bounds.maxWidth;
          ctl.local.headerInnerW = 320 - 2 * Sp.l;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) foldSync(ctl);
          });
          final stage = Expanded(
            child: Column(
              children: [
                Expanded(
                  child: Listener(
                    onPointerSignal: (event) {
                      if (event is PointerScrollEvent) {
                        GestureBinding.instance.pointerSignalResolver.register(event, (_) {
                          zoom.scaleStart(event.localPosition);
                          zoom.scaleUpdate(event.localPosition, math.exp(-event.scrollDelta.dy / 240));
                          zoom.scaleEnd(Offset.zero);
                        });
                      }
                    },
                    onPointerPanZoomStart: (e) => zoom.scaleStart(e.localPosition),
                    onPointerPanZoomUpdate: (e) => zoom.scaleUpdate(e.localPosition, e.scale * math.exp(-e.pan.dy / 240)),
                    onPointerPanZoomEnd: (_) => zoom.scaleEnd(Offset.zero),
                    child: ColoredBox(
                      key: const ValueKey('desktop-stage'),
                      color: DC.darkTheme.stage,
                      child: ListenableBuilder(
                        listenable: engine,
                        builder: (_, _) => engine.openFailure != null
                            ? _openFailed(engine.openFailure!)
                            : EditorGestureSurface(sink: ctl, child: _photoStage()),
                      ),
                    ),
                  ),
                ),
                if (!wide && _showLibrary) SizedBox(height: 100, child: _desktopStrip(photos, false)),
              ],
            ),
          );
          return Stack(
            children: [
              Column(
                children: [
                  Material(
                    color: c.surface,
                    child: ListenableBuilder(
                      listenable: Listenable.merge([app, app.editTick, ctl.compare, wm]),
                      builder: (_, _) => SizedBox(
                        height: 46,
                        child: Row(
                          children: [
                            IconButton(
                              tooltip: '返回照片',
                              onPressed: () => Navigator.of(context).pop(),
                              icon: const DIcon(DI.back, size: 19),
                            ),
                            Expanded(
                              child: Text(
                                ph.name,
                                key: const ValueKey('desktop-filename'),
                                overflow: TextOverflow.ellipsis,
                                style: T.small(c.text, w: FontWeight.w600),
                              ),
                            ),
                            IconButton(
                              tooltip: '裁切',
                              onPressed: ctl.toggleCrop,
                              isSelected: wm.focused?.group == EGroup.crop,
                              icon: const DIcon(DI.crop, size: 17),
                            ),
                            TextButton.icon(
                              onPressed: app.settings.autoProcess ? () => ctl.setAuto(!ph.edit.auto) : null,
                              style: TextButton.styleFrom(foregroundColor: ph.edit.auto ? c.accent : c.text2),
                              icon: const DIcon(DI.auto, size: 16),
                              label: const Text('自动'),
                            ),
                            IconButton(
                              tooltip: '撤销',
                              onPressed: app.canUndo(id) ? () => app.undo(id) : null,
                              icon: const DIcon(DI.undo, size: 17),
                            ),
                            IconButton(
                              tooltip: '重做',
                              onPressed: app.canRedo(id) ? () => app.redo(id) : null,
                              icon: const DIcon(DI.redo, size: 17),
                            ),
                            IconButton(
                              tooltip: '对比原片',
                              isSelected: ctl.compare.value,
                              onPressed: ctl.toggleCompareA11y,
                              icon: const DIcon(DI.compare, size: 18),
                            ),
                            IconButton(key: _moreAnchorKey, tooltip: '更多', onPressed: () => _toggleMenu(const {}), icon: const DIcon(DI.more, size: 18)),
                            const VerticalDivider(indent: 12, endIndent: 12),
                            IconButton(
                              tooltip: '显示或隐藏照片',
                              isSelected: _showLibrary,
                              onPressed: () => setState(() => _showLibrary = !_showLibrary),
                              icon: const DIcon(DI.photos, size: 17),
                            ),
                            const SizedBox(width: 8),
                            FilledButton.icon(
                              onPressed: app.isSaving(id) ? null : () => app.saveOneToAlbum(ph),
                              icon: const DIcon(DI.save, size: 16),
                              label: const Text('导出 JPEG'),
                            ),
                            const SizedBox(width: 12),
                          ],
                        ),
                      ),
                    ),
                  ),
                  Divider(height: 1, color: c.sep),
                  Expanded(
                    child: Row(
                      children: [
                        SizedBox(width: 320, child: _desktopPanel()),
                        VerticalDivider(width: 1, color: c.sep),
                        stage,
                        if (wide && _showLibrary) ...[
                          VerticalDivider(width: 1, color: c.sep),
                          SizedBox(width: (bounds.maxWidth * .185).clamp(192.0, 320.0), child: _desktopStrip(photos, true)),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
              if (menuOpen) _menu(bounds.biggest, const []),
            ],
          );
        },
      ),
    );
  }

  Widget _desktopPanel() {
    final c = context.c;
    final mq = MediaQuery.of(context);
    return ColoredBox(
      color: c.surface,
      child: MediaQuery(
        data: mq.copyWith(textScaler: _PanelTextScaler(mq.textScaler)),
        child: ListenableBuilder(
          listenable: Listenable.merge([wm, ctl.edits, ctl.local, ctl.editingRow]),
          builder: (_, _) {
            final g = wm.focused?.group ?? EGroup.light;
            return ListView(
              padding: const EdgeInsets.fromLTRB(10, 14, 10, 16),
              children: [
                SizedBox(height: 94, child: HistogramCard(ctl: ctl)),
                ListenableBuilder(
                  listenable: engine,
                  builder: (_, _) => ph.exif?.isNotEmpty == true
                      ? Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Text(ph.exif!, style: T.small(c.text2, tabular: true)),
                        )
                      : const SizedBox.shrink(),
                ),
                Divider(height: 20, color: c.sep),
                FoldCatGrid(ctl: ctl),
                Divider(height: 16, color: c.sep),
                PanelHeaderOf(ctl: ctl, group: g, side: true, textScale: mq.textScaler.scale(13) / 13),
                const SizedBox(height: 8),
                SizedBox(height: 338, child: FoldWork(ctl: ctl)),
                if (g == EGroup.local && localToolsShown(ctl)) SizedBox(height: 96, child: LocalToolStrip(ctl: ctl)),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _desktopStrip(List<Photo> photos, bool vertical) {
    Widget tile(Photo p) => ListenableBuilder(
      listenable: app.editTick,
      builder: (_, _) => DesktopThumbnail(
        photo: p,
        selected: p.id == id,
        onTap: () {
          if (p.id != id) _switchTo(p);
        },
      ),
    );
    final size = ThumbnailSize(value: _thumbnailSize, onChanged: (v) => setState(() => _thumbnailSize = v));
    if (!vertical) {
      return Material(
        color: context.c.surface,
        child: Row(
          children: [
            Expanded(
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.all(4),
                itemCount: photos.length,
                separatorBuilder: (_, _) => const SizedBox(width: 4),
                itemBuilder: (_, i) => SizedBox(width: 86 + _thumbnailSize * 85, child: tile(photos[i])),
              ),
            ),
            size,
          ],
        ),
      );
    }
    return Material(
      color: context.c.surface,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 10),
            child: Row(
              children: [
                Text('照片', style: T.small(context.c.text, w: FontWeight.w600)),
                const Spacer(),
                size,
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: LayoutBuilder(
              builder: (_, b) {
                final count = (b.maxWidth / (86 + 120 * _thumbnailSize)).round().clamp(1, 4);
                final width = (b.maxWidth - 12 - 4 * (count - 1)) / count;
                return GridView.builder(
                  padding: const EdgeInsets.all(6),
                  itemCount: photos.length,
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: count,
                    crossAxisSpacing: 4,
                    mainAxisSpacing: 6,
                    mainAxisExtent: width * .72 + 28,
                  ),
                  itemBuilder: (_, i) => tile(photos[i]),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _body(BuildContext context, BoxConstraints cons) {
    final mq = MediaQuery.of(context);
    final size = Size(cons.maxWidth, cons.maxHeight);
    final textScale = mq.textScaler.scale(15) / 15;
    ctl.hand.screenWidth = size.width;
    ctl.exploring = mq.accessibleNavigation;
    final pad = mq.padding.copyWith(top: math.max(mq.padding.top, mq.viewPadding.top));
    final gi = mq.systemGestureInsets;
    final marginL = math.max(16.0, math.max(pad.left, gi.left)), marginR = math.max(16.0, math.max(pad.right, gi.right));
    final topBarTop = pad.top + 8;
    final topBarBottom = topBarTop + 48;
    // the system gesture / navigation zone counts as well as the reported inset (some devices report one without the other): the
    // dock and the controls above it never lie where the system takes the touch (guidelines 15.6)
    final dockBottom = math.max(math.max(pad.bottom, gi.bottom), 16.0) + 8;
    final dockTop = size.height - dockBottom - padDockH(textScale);
    final keyboard = mq.viewInsets.bottom;
    ctl.availableHeight = size.height - pad.vertical;
    ctl.readoutArea = Rect.fromLTWH(size.width / 2 - 130, topBarBottom + 8, 260, 96);
    // the fold layouts (docs/design/foldables.md): chosen by window size class and posture, never by device model
    final crease = creaseOf(mq.displayFeatures, size);
    final grp = wm.focused?.group;
    final realAspect = _frameRatio(ph, false);
    if (grp != EGroup.crop) {
      _lastPortrait = realAspect < 1;
      _lastPortraitKnown = true;
    }
    // while cropping the photo's orientation is the one it had: choosing a ratio does not turn the layout over
    final modeAspect = grp == EGroup.crop && _lastPortraitKnown ? (_lastPortrait ? 0.75 : 1.5) : realAspect;
    final foldBottom = math.max(math.max(pad.bottom, gi.bottom), 8.0);
    final cover = isCoverSize(size) && keyboard == 0;
    final mode = foldModeOf(size, crease, modeAspect);
    FoldPlan plan({double extra = 0}) => FoldPlan.compute(mode: mode, size: size, pad: pad, bottomInset: foldBottom, crease: crease, aspect: realAspect, hand: wm.side, textScale: textScale, benchExtra: extra);
    var fp = plan();
    if (mode == FoldMode.bench && grp == EGroup.local) {
      final lines = foldHeaderLines(ctl, fp.info.width - 2 * Sp.l, textScale);
      if (lines > 0) fp = plan(extra: lines * kHeaderH);
    }
    _plan = fp;
    ctl.controlsHome = mode != FoldMode.none && !cover;
    final fold = mode != FoldMode.none;
    // in the fold layouts the photo's region already excludes the system insets: the zoom view needs none of its own
    final photoPad = fold || cover ? EdgeInsets.zero : EdgeInsets.symmetric(vertical: math.max(pad.top, pad.bottom), horizontal: math.max(pad.left, pad.right));
    final c = context.c;
    // The controls are always the panel (docked under the photo or as a side pane, whichever leaves the larger photo).
    ctl.docked = true;
    _env = _Env(size, pad, marginL, marginR, topBarBottom, dockBottom, keyboard, textScale, photoPad);
    _cover = cover;
    _foldSig = _foldSigNow();
    if (_to == null) {
      _to = _withFit(_targetGeo());
      _from = _to!;
      _panelRect.value = _to!.panel;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _retarget());
    if (cover) return _coverBody(context, size, pad, textScale);
    final wide = size.width >= 600 && !fold;
    if (fold) WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted && _plan.mode != FoldMode.none) foldSync(ctl); });

    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _dismissPadHint(),
      child: Stack(children: [
      // 0 photo + the single gesture surface
      Positioned.fill(
        child: EditorGestureSurface(
          sink: ctl,
          child: ColoredBox(
            color: c.stage,
            child: Semantics(
              label: '照片。双指缩放，双击放大，按住查看原片',
              customSemanticsActions: {
                const CustomSemanticsAction(label: '显示原片 / 恢复成片'): ctl.toggleCompareA11y,
                const CustomSemanticsAction(label: '放大 / 适合'): () => ctl.doubleTap(size.width / 2, size.height / 2),
              },
              child: _photoStage(),
            ),
          ),
        ),
      ),
      // 局部: the tool strip on its reserved line under the photo
      AnimatedBuilder(
        animation: _t,
        builder: (context, _) {
          final g = _geoNow();
          if (g.group != EGroup.local || !localToolsShown(ctl) || fp.low) return const SizedBox.shrink();
          final r = g.region;
          // photo and strip are one group: the strip hangs directly under the photo's lower edge (the photo is centred in the region
          // that already excludes the strip's line, so the group is centred); a second line grows upward from the line's bottom
          final pr = _photoRect();
          final photoBottom = pr.isEmpty ? r.bottom : pr.bottom;
          return Positioned(left: r.left + 8, width: math.max(0.0, r.width - 16), top: photoBottom + toolStripH(r.width) - 2 * kHit, height: 2 * kHit, child: LocalToolStrip(ctl: ctl));
        },
      ),
      // browse-mode filmstrip on wide screens
      if (wide) _filmstrip(bottom: dockBottom + padDockH(textScale) + 12, left: marginL, right: marginR),
      // 1 the control panel: under the photo or beside it
      ListenableBuilder(
        listenable: Listenable.merge([wm, ctl.edits, _geoRev]),
        builder: (context, _) {
          // everything the panel shows comes from the same snapshot as its size, so a frame never mixes old and new
          final to = _to!;
          return DockedPanelHost(
            controller: ctl,
            rect: _panelRect,
            contentSize: to.panel.size,
            group: to.group,
            collapsed: to.collapsed,
            side: to.place == PanelPlace.side,
          );
        },
      ),
      // the workbench under a landscape photo, the column beside a portrait one
      if (fp.mode == FoldMode.bench || fp.hasHalves || (fp.mode == FoldMode.column && !fp.low && fp.split == null))
        AnimatedBuilder(animation: _t, builder: (context, _) => FoldSurfaces(ctl: ctl, plan: fp, textScale: textScale, hand: wm.side,
          joined: fp.mode != FoldMode.half && (crease == null ||
            (!crease.halfOpened && (crease.bounds.width == 0 || crease.bounds.height == 0))),
          geometry: _geoNow().surfaces ?? foldSurfaceRects(ctl, fp, textScale), onSwap: () => _setHand(otherHand(wm.side)))),
      if (fp.mode == FoldMode.column && (fp.low || fp.split != null)) FoldColumn(ctl: ctl, plan: fp, textScale: textScale, hand: wm.side, onSwap: () => _setHand(otherHand(wm.side))),
      // 2 readout: counters and the original pill; for a 2D value driven by the photo, the live readout too
      ListenableBuilder(
        listenable: ctl.readout,
        builder: (context, _) {
          final show = ctl.readout.compare || ctl.readout.name.isNotEmpty;
          return Positioned(
            left: 0,
            right: 0,
            top: fold ? _photoRect().top + 8 : topBarBottom + 8,
            child: Center(
              child: Visibility(
                visible: show,
                maintainState: true,
                maintainAnimation: true,
                child: ReadoutOverlay(controller: ctl),
              ),
            ),
          );
        },
      ),
      ListenableBuilder(
        listenable: engine,
        // one position in every layout: the photo's top leading corner, inside the photo
        builder: (context, _) => engine.previewOnly
            ? AnimatedBuilder(
                animation: _t,
                builder: (context, _) {
                  final ph = _photoRect();
                  return Positioned(left: ph.left + 8, top: ph.top + 8, child: _previewPill());
                },
              )
            : const SizedBox.shrink(),
      ),
      // the photo's source is gone or cannot be opened: one line and the one step that helps, over the photo and every control under the bar
      ListenableBuilder(
        listenable: engine,
        builder: (context, _) => engine.openFailure == null ? const SizedBox.shrink() : Positioned.fill(child: _openFailed(engine.openFailure!)),
      ),
      // 3 top bar and dock (hidden in immersive mode)
      ValueListenableBuilder<bool>(
        valueListenable: ctl.immersive,
        // immersive hides the dock and the bar's action group; the back button stays (a tap must never take the way out away)
        builder: (context, imm, _) => Stack(children: [
              // beside the photo the top bar keeps to the photo's column
              ListenableBuilder(
                listenable: _geoRev,
                builder: (context, _) {
                  return Positioned(top: topBarTop, left: marginL, right: marginR,
                    child: EditorTopBar(app: app, ctl: ctl, photoId: () => id, onBack: _onBackButton,
                      onMore: _toggleMenu, moreAnchorKey: _moreAnchorKey, immersive: imm));
                },
              ),
              if (fp.mode == FoldMode.none || (fp.mode == FoldMode.half && !fp.hasHalves))
                AnimatedBuilder(
                animation: _t,
                builder: (context, _) => Positioned.fromRect(
                  rect: _geoNow().dock,
                  child: IgnorePointer(
                    ignoring: imm,
                    child: ListenableBuilder(
                      listenable: engine,
                      builder: (context, _) => IgnorePointer(
                        ignoring: engine.openFailure != null,
                        child: AnimatedOpacity(
                          opacity: imm || engine.openFailure != null ? 0 : 1,
                          duration: const Duration(milliseconds: 150),
                          child: Align(alignment: Alignment.center, child: PadDock(ctl: ctl)),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ]),
      ),
      // on the photo, just above its lower edge: never over the pad, the dock or the join of photo and panel
      AnimatedBuilder(
        animation: _t,
        builder: (context, _) => ToastLayer(app: app, bottom: size.height - _geoNow().region.bottom + 8, maxWidth: 480),
      ),
            HoldPopupLayer(ctl: ctl, dockTop: dockTop, screenW: size.width),
      if (menuOpen) _menu(size, const []),
      // first use: one line near the pad, gone at the first touch, never again (persisted)
      if (_padHintVisible())
        AnimatedBuilder(
          animation: _t,
          builder: (context, _) => Positioned(
            left: 16,
            right: 16,
            bottom: size.height - _geoNow().panel.top + 6,
            child: const IgnorePointer(child: Center(child: PadHintPill(key: ValueKey('pad-hint')))),
          ),
        ),
    ]),
    );
  }

  bool _padHintShown = false;

  /// The first-use hint shows while a pad is open (a pad category, not folded) and it has never been dismissed on this install.
  bool _padHintVisible() {
    final w = wm.focused;
    final show = !app.padHintSeen && w != null && !w.collapsed && PadCatX.ofGroup(w.group) != null && !ctl.itemised && !ctl.immersive.value;
    if (show) _padHintShown = true;
    return show;
  }

  void _dismissPadHint() {
    if (!_padHintShown || app.padHintSeen) return;
    app.markPadHintSeen();
    setState(() {});
  }

  /// The top bar's back: the immersive view is not a layer the button waits on, it leaves; other open layers close first as with system back.
  void _onBackButton() {
    ctl.immersive.value = false;
    Navigator.of(context).maybePop();
  }

  /// The cover-size window: the photo whole, back and 发布 on its corners, previous / next with the position and the one line under it.
  Widget _coverBody(BuildContext context, Size size, EdgeInsets pad, double textScale) {
    final c = context.c;
    final list = _viewerPhotos;
    final at = list.indexWhere((p) => p.id == id);
    if (list.isNotEmpty) _newestId ??= list.first.id;
    final canGo = list.length > 1;
    if (ctl.immersive.value) WidgetsBinding.instance.addPostFrameCallback((_) => ctl.immersive.value = false); // a tap here must not hide the bars of the larger window later
    final notNewest = list.isNotEmpty && list.first.id != id;
    Widget pill(Key k, String label, DI? icon, VoidCallback onTap) => Semantics(
          button: true,
          label: label,
          excludeSemantics: true,
          child: GestureDetector(
            key: k,
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: GlassCapsule(
              radius: 24,
              child: SizedBox(
                height: 48,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [if (icon != null) ...[DIcon(icon, size: 20, color: c.text), const SizedBox(width: 6)], Text(label, style: T.body(c.text, w: FontWeight.w500))]),
                ),
              ),
            ),
          ),
        );
    return Stack(children: [
      Positioned.fill(
        child: EditorGestureSurface(
          sink: ctl,
          child: ColoredBox(
            color: c.stage,
            child: Semantics(label: '照片。左右滑动换一张，双指缩放，按住查看原片', child: _photoStage()),
          ),
        ),
      ),
      Positioned(
        top: pad.top + 8,
        left: 12,
        right: 12,
        child: Row(children: [
          GlassCapsule(radius: 24, child: DIconButton(DI.back, key: const ValueKey('toolbar-back'), label: '返回', onPressed: () => Navigator.of(context).maybePop())),
          const Spacer(),
          if (notNewest) pill(const ValueKey('cover-latest'), '最新', null, () => _switchTo(list.first)),
          if (notNewest) const SizedBox(width: 8),
          pill(const ValueKey('cover-publish'), '发布', DI.publish, () => openPublish(context, app, [id])),
        ]),
      ),
      Positioned(
        left: 12,
        right: 12,
        bottom: math.max(pad.bottom, 8.0),
        height: kCoverBar,
        child: Row(children: [
          GlassCapsule(radius: 24, child: DIconButton(DI.back, key: const ValueKey('cover-prev'), label: '上一张', onPressed: canGo ? () => _go(-1) : null)),
          Expanded(
            child: Column(mainAxisAlignment: MainAxisAlignment.center, mainAxisSize: MainAxisSize.min, children: [
              Text('${at < 0 ? 1 : at + 1} / ${math.max(1, list.length)}', style: T.cap(c.text2, tabular: true)),
              Text('窗口太小，展开设备后再修图', key: const ValueKey('cover-line'), textAlign: TextAlign.center, style: T.cap(c.text)),
            ]),
          ),
          GlassCapsule(radius: 24, child: DIconButton(DI.forward, key: const ValueKey('cover-next'), label: '下一张', onPressed: canGo ? () => _go(1) : null)),
        ]),
      ),
      ToastLayer(app: app, bottom: math.max(pad.bottom, 8.0) + kCoverBar + 8, maxWidth: 320),
    ]);
  }

  /// The photo at fit zoom inside the animated photo region.
  Rect _photoRect() {
    final fit = _geoNow().fit;
    if (fit != null) return fit;
    var r = _geoNow().region;
    // the zoom view keeps the symmetric system insets of the stage (photoPad): where the region reaches into them the photo is fitted in
    // less (the side pane on the unfolded inner screen: ~24 dp less at the bottom); the tool strip and the preview pill follow the real photo
    final e = _env;
    if (e != null) {
      final b = e.photoPad;
      r = Rect.fromLTRB(math.max(r.left, b.left), math.max(r.top, b.top), math.min(r.right, e.size.width - b.right), math.min(r.bottom, e.size.height - b.bottom));
    }
    if (r.isEmpty) return Rect.zero;
    final a = _frameRatio(ph, false);
    final h = math.min(r.width / a, r.height);
    return Rect.fromCenter(center: r.center, width: h * a, height: h);
  }

  /// Progress hint while the placeholder is still on screen: only appears after [hintDelay] (a quick open
  /// never shows it), a spinner without words (guidelines 10.13), fixed in the photo's top leading corner.
  Widget _previewPill() => OpenTiming.legacy ? const DelayedBusy(key: ValueKey('preview-busy'), delay: Duration.zero) : const DelayedBusy(key: ValueKey('preview-busy'));

  /// Shown instead of the photo and the controls when no session can be opened (guidelines 10.13: what happened, then the one step that
  /// helps; the original gone or broken can only be removed). Back stays in the top bar above it.
  Widget _openFailed(SourceFailure why) {
    final c = context.c;
    final msg = why == SourceFailure.gone ? '原文件已不在这台设备上' : '这张照片无法打开';
    return ColoredBox(
      key: const ValueKey('open-failed'),
      color: c.stage,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Sp.xl),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(msg, key: const ValueKey('open-failed-text'), textAlign: TextAlign.center, style: T.body17(c.text, w: FontWeight.w500)),
            const SizedBox(height: Sp.l),
            SizedBox(
              width: 200,
              child: KeyedSubtree(
                key: const ValueKey('open-failed-remove'),
                child: SecondaryButton('从图库移除', height: 48, onPressed: _removeUnopenable),
              ),
            ),
          ]),
        ),
      ),
    );
  }

  /// 从图库移除: back to the library first, the entry goes once the page has left (the page reads its photo while it animates out).
  void _removeUnopenable() {
    final photo = app.photoById(id);
    if (photo == null) {
      Navigator.of(context).pop(); // already gone from the library
      return;
    }
    final route = ModalRoute.of(context);
    Navigator.of(context).pop();
    if (route == null) {
      app.removeUnopenable(photo);
    } else {
      unawaited(route.completed.then((_) => app.removeUnopenable(photo)));
    }
  }

  Widget _photoStage() {
    return ListenableBuilder(
      listenable: Listenable.merge([engine, ctl.compare, ctl.edits, wm, _geoRev]),
      builder: (context, _) {
        final p = ph;
        PerfProbe.count('photoStage');
        final original = ctl.compare.value;
        final focusGroup = _cover ? null : wm.focused?.group; // a cover-size window only looks: no grid, no area handles
        final showGrid = focusGroup == EGroup.crop && !original;
        final fine = showGrid && ctl.dragging.value;
        final aspect = _frameRatio(p, original);
        if ((aspect - _lastAspect).abs() > 1e-3) {
          _lastAspect = aspect;
          WidgetsBinding.instance.addPostFrameCallback((_) => _retarget());
        }
        final targetFrame = _to?.fit?.size ?? _photoRect().size;
        final rasterSize = applyBoxFit(BoxFit.contain, Size(aspect, 1), targetFrame).destination;
        final imageLayer = FittedBox(fit: BoxFit.contain, child: RepaintBoundary(child: SizedBox(key: const ValueKey('photo-source-raster'),
          width: rasterSize.width, height: rasterSize.height, child: ClipRect(child: _art(p, original)))));
        final localLayer = focusGroup == EGroup.local && !original ? LocalPhotoLayer(lc: ctl.local, zoom: zoom) : null;
        final pages = _viewerPhotos;
        final at = pages.indexWhere((photo) => photo.id == p.id);
        Widget? neighbor(int direction) {
          if (at < 0 || pages.length < 2) return null;
          final photo = pages[(at + direction + pages.length) % pages.length];
          return PagePhotoPreview(key: ValueKey('neighbor-$direction-${photo.id}'), app: app, photo: photo, aspect: _frameRatio(photo, false),
            onReady: (image) => _retainPagePreview(photo, image));
        }
        final previous = neighbor(-1), next = neighbor(1);
        return AnimatedBuilder(animation: _t, builder: (context, _) {
        return Padding(
          padding: _desktop ? EdgeInsets.zero : _regionInset(),
          // a finger on the photo pauses the undo toast (EDT-05: the user is still working where the action came from)
          child: ToastPauseRegion(app: app, child: ZoomView(
          key: const ValueKey('zoom-stage'),
          controller: zoom,
          aspect: aspect,
          frameOverride: _desktop ? null : _photoRect().size,
          layoutMotion: _t,
          viewportKey: (p.id, engine.image, engine.placeholder, engine.gpuTextureId, original),
          previous: previous,
          next: next,
          verticalReveal: _plan.mode == FoldMode.column && !_plan.low && _plan.split == null
            ? EdgeInsets.only(top: math.max(0, _geoNow().region.top - _env!.pad.top), bottom: math.max(0, _env!.size.height - _env!.pad.bottom - _geoNow().region.bottom)) : null,
          padding: _desktop ? const EdgeInsets.all(16) : _env?.photoPad ?? const EdgeInsets.all(12),
          onViewport: _onViewport,
          builder: (context, frame) {
            final showDetail = !original && engine.live && engine.detail != null && engine.detailRect != null;
            final r = engine.detailRect;
            // Morph the viewport while drawing every source at its true aspect ratio.
            final content = applyBoxFit(BoxFit.contain, Size(aspect, 1), frame).destination;
            return KeyedSubtree(key: const ValueKey('editor-photo-frame'), child: FittedBox(key: const ValueKey('photo-content-contain'), fit: BoxFit.contain, child: SizedBox(width: content.width, height: content.height, child: Stack(fit: StackFit.expand, children: [
              Positioned.fill(child: imageLayer),
              if (showDetail)
                Positioned(
                  left: r!.left * content.width,
                  top: r.top * content.height,
                  width: r.width * content.width,
                  height: r.height * content.height,
                  child: RawImage(image: engine.detail, fit: BoxFit.fill, filterQuality: FilterQuality.medium),
                ),
              if (showGrid) IgnorePointer(child: CustomPaint(painter: _ThirdsPainter(fine ? 6 : 3))),
              // 局部: the area's handles, painting and its red overlay, in the frame's own space (zoom / pan apply to it)
              if (localLayer != null) Positioned.fill(child: localLayer),
            ]))));
          },
        )),
        );
        });
      },
    );
  }

  // ------------------------------------------------------------ filmstrip (large, browse mode)

  final ScrollController _filmScroll = ScrollController();

  Widget _filmstrip({required double bottom, required double left, required double right}) {
    return ListenableBuilder(
      listenable: wm,
      builder: (context, _) {
        if (wm.adjustMode) return const SizedBox.shrink();
        final c = context.c;
        final list = _viewerPhotos;
        final idx = list.indexWhere((e) => e.id == id);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!_filmScroll.hasClients || idx < 0) return;
          final target = (idx * 62.0 - (_filmScroll.position.viewportDimension / 2 - 28)).clamp(0.0, _filmScroll.position.maxScrollExtent);
          _filmScroll.animateTo(target, duration: const Duration(milliseconds: 200), curve: Curves.ease);
        });
        return Positioned(
          left: left,
          right: right,
          bottom: bottom,
          height: 64,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: GlassCapsule(
                radius: 16,
                child: ListView.separated(
                  key: const ValueKey('filmstrip'),
                  controller: _filmScroll,
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.all(4),
                  itemCount: list.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 6),
                  itemBuilder: (context, i) {
                    final e = list[i];
                    final cur = e.id == id;
                    return Semantics(
                      button: true,
                      selected: cur,
                      label: e.title,
                      excludeSemantics: true,
                      child: GestureDetector(
                        key: ValueKey('film-${e.id}'),
                        onTap: () {
                          if (!cur) _switchTo(e);
                        },
                        child: Container(
                          width: 56,
                          height: 56,
                          padding: EdgeInsets.all(cur ? 2 : 0),
                          decoration: cur ? BoxDecoration(borderRadius: BorderRadius.circular(10), border: Border.all(color: c.accentBtn, width: 2)) : null,
                          child: ClipRRect(borderRadius: BorderRadius.circular(cur ? 6 : 8), child: PhotoArt(e, cacheWidth: 120)),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  // ------------------------------------------------------------ more menu / dialogs

  void _toggleMenu(Set<EditorToolbarAction> overflow) => setState(() {
    _toolbarOverflow = overflow;
    menuOpen = !menuOpen;
  });

  Widget _menu(Size size, List<EGroup> moreGroups) => AnimatedBuilder(animation: _t, builder: (context, _) => _anchoredMenu(size, moreGroups));

  Widget _anchoredMenu(Size size, List<EGroup> moreGroups) {
    final c = context.c;
    final safe = MediaQuery.paddingOf(context);
    final anchor = _moreAnchorKey.currentContext?.findRenderObject() as RenderBox?;
    final origin = context.findRenderObject() as RenderBox?;
    final point = anchor?.localToGlobal(Offset.zero, ancestor: origin) ?? Offset(size.width - 56, safe.top + 8);
    final anchorRect = point & (anchor?.size ?? const Size(48, 48));
    final top = (anchorRect.bottom + 8).clamp(safe.top + 8, math.max(safe.top + 8, size.height - safe.bottom - 56)).toDouble();
    final menuW = math.min(240.0, size.width - safe.horizontal - 16);
    final left = (anchorRect.right - menuW).clamp(safe.left + 8, size.width - safe.right - menuW - 8).toDouble();
    Widget item(
      String label,
      Key k,
      VoidCallback? onTap, {
      bool danger = false,
    }) => Semantics(
      button: true,
      enabled: onTap != null,
      label: label,
      excludeSemantics: true,
      child: GestureDetector(
        key: k,
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Opacity(
          opacity: onTap == null ? 0.4 : 1,
          child: Container(
            height: 48,
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(label, style: T.body(danger ? c.danger : c.text)),
          ),
        ),
      ),
    );
    void close() => setState(() => menuOpen = false);
    return Positioned.fill(
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              key: const ValueKey('menu-scrim'),
              behavior: HitTestBehavior.opaque,
              onTap: close,
            ),
          ),
          Positioned(
            top: top,
            left: left,
            width: menuW,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: math.max(48, size.height - top - safe.bottom - 8),
              ),
              child: Container(
                decoration: BoxDecoration(
                  color: c.surfaceHi,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: c.sep),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x38000000),
                      blurRadius: 24,
                      offset: Offset(0, 6),
                    ),
                  ],
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // categories that do not fit the phone dock
                        for (final g in moreGroups)
                          item(groupLabels[g]!, ValueKey('menu-${g.name}'), () {
                            close();
                            ctl.openCategory(g);
                          }),
                        if (moreGroups.isNotEmpty)
                          Divider(height: 9, thickness: 1, color: c.sep),
                        item('发布…', const ValueKey('menu-publish'), () {
                          close();
                          openPublish(context, app, [id]);
                        }),
                        if (_toolbarOverflow.contains(EditorToolbarAction.crop))
                          item('裁切', const ValueKey('menu-crop'), () {
                            close();
                            ctl.toggleCrop();
                          }),
                        if (_toolbarOverflow.contains(EditorToolbarAction.auto))
                          item(
                            '自动修正',
                            const ValueKey('menu-auto'),
                            () {
                                    close();
                                    ctl.setAuto(!ph.edit.auto);
                                  },
                          ),
                        if (_toolbarOverflow.contains(EditorToolbarAction.undo))
                          item(
                            '撤销',
                            const ValueKey('menu-undo'),
                            app.canUndo(id)
                                ? () {
                                    close();
                                    app.undo(id);
                                  }
                                : null,
                          ),
                        if (_toolbarOverflow.contains(EditorToolbarAction.redo))
                          item(
                            '重做',
                            const ValueKey('menu-redo'),
                            app.canRedo(id)
                                ? () {
                                    close();
                                    app.redo(id);
                                  }
                                : null,
                          ),
                        if (_toolbarOverflow.contains(EditorToolbarAction.save))
                          item(
                            '保存到相册',
                            const ValueKey('menu-save'),
                            app.isSaving(id)
                                ? null
                                : () {
                                    close();
                                    app.saveOneToAlbum(ph);
                                  },
                          ),
                        item('复制设置', const ValueKey('menu-copy'), () {
                          close();
                          app.copySettings(id);
                        }),
                        item(
                          '粘贴设置',
                          const ValueKey('menu-paste'),
                          app.hasClipboard
                              ? () {
                                  close();
                                  app.pasteSettings(id);
                                }
                              : null,
                        ),
                        item('同步设置…', const ValueKey('menu-sync'), () {
                          close();
                          showSyncDialog(context, app, ph);
                        }),
                        item(ph.favourite ? '取消收藏' : '收藏', const ValueKey('menu-favourite'), () {
                          close();
                          app.favouritePhotos([ph]);
                        }),
                        item('删除这张', const ValueKey('menu-trash'), () async {
                          close();
                          if (await confirmPhotoTrash(context, app, [ph]) && mounted && context.mounted) Navigator.of(context).pop();
                        }, danger: true),
                        item('还原为自动结果', const ValueKey('menu-restore'), () {
                          close();
                          _confirmRestore();
                        }, danger: true),
                item('彻底删除…', const ValueKey('menu-delete'), () {
                  close();
                  final route = ModalRoute.of(context);
                  final navigator = Navigator.of(context);
                  showPhotoDeleteDialog(context, app, [id], beforeRemove: () {
                    if (mounted && route != null) navigator.removeRoute(route);
                  });
                }, danger: true),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _confirmRestore() {
    final c = context.c;
    showDialog<void>(
      context: context,
      barrierColor: c.scrim,
      builder: (dctx) => Dialog(
        backgroundColor: c.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(Rd.dialog)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 320),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Semantics(
              explicitChildNodes: true,
              scopesRoute: true,
              namesRoute: true,
              label: '还原为自动结果？',
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('还原为自动结果？', style: T.h2(c.text)),
                const SizedBox(height: 24),
                Row(children: [
                  Expanded(child: DialogButton('取消', key: const ValueKey('restore-cancel'), onPressed: () => Navigator.pop(dctx))),
                  const SizedBox(width: 12),
                  Expanded(
                    child: DialogButton('还原', key: const ValueKey('restore-confirm'), danger: true, onPressed: () {
                      Navigator.pop(dctx);
                      app.restoreAuto(id);
                    }),
                  ),
                ]),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

/// Thirds grid over the photo (6x6 while straightening, as a level reference) and a white frame.
/// Placeholder -> real frame: a 160 ms cross-fade in the same box (no geometry change); none with reduced motion.
class ArtCrossFade extends StatefulWidget {
  const ArtCrossFade({super.key, required this.real, required this.child});
  final bool real;
  final Widget child;

  @override
  State<ArtCrossFade> createState() => _ArtCrossFadeState();
}

class _ArtLayer {
  _ArtLayer(this.child, this.opacity);
  final Key key = UniqueKey();
  Widget child;
  double opacity;
}

class _ArtCrossFadeState extends State<ArtCrossFade> with SingleTickerProviderStateMixin {
  final List<_ArtLayer> _layers = [];
  late final AnimationController _fade;

  @override
  void initState() {
    super.initState();
    _layers.add(_ArtLayer(widget.child, 1));
    _fade = AnimationController(vsync: this, duration: const Duration(milliseconds: 160), value: 1)
      ..addStatusListener(_onStatus);
  }

  void _onStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed || _layers.length == 1) return;
    setState(() {
      final newest = _layers.last..opacity = 1;
      _layers..clear()..add(newest);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if ((MediaQuery.maybeDisableAnimationsOf(context) ?? false) && _layers.length > 1) {
      _fade.stop();
      _fade.value = 1;
    }
  }

  @override
  void didUpdateWidget(ArtCrossFade oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.real == widget.real) {
      _layers.last.child = widget.child;
      return;
    }
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _fade.stop();
      _layers..clear()..add(_ArtLayer(widget.child, 1));
      _fade.value = 1;
      return;
    }
    // Preserve the visible composite on interruption. Its opaque bottom layer and any
    // partially revealed foreground remain mounted until the newest source fully covers them.
    _layers.last.opacity = _fade.value;
    _layers.add(_ArtLayer(widget.child, 0));
    _fade.forward(from: 0);
  }

  @override
  void dispose() { _fade.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) => Stack(fit: StackFit.expand, children: [
    for (final layer in _layers)
      AnimatedBuilder(key: layer.key, animation: _fade, child: layer.child,
        builder: (context, child) => Opacity(opacity: identical(layer, _layers.last) ? _fade.value : layer.opacity, child: child)),
  ]);
}

const Duration hintDelay = Duration(milliseconds: 400);

class DelayedBusy extends StatefulWidget {
  const DelayedBusy({super.key, this.delay = hintDelay});
  final Duration delay;
  @override
  State<DelayedBusy> createState() => _DelayedBusyState();
}

class _DelayedBusyState extends State<DelayedBusy> {
  bool _show = false;
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _t = Timer(widget.delay, () {
      if (mounted) setState(() => _show = true);
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedOpacity(
      opacity: _show ? 1 : 0,
      duration: const Duration(milliseconds: 150),
      child: Container(
        width: 28,
        height: 28,
        alignment: Alignment.center,
        decoration: const BoxDecoration(color: Fx.overlay55, shape: BoxShape.circle),
        child: const Spinner(size: 18),
      ),
    );
  }
}

class _ThirdsPainter extends CustomPainter {
  const _ThirdsPainter(this.n);
  final int n;
  @override
  void paint(Canvas canvas, Size s) {
    final p = Paint()
      ..color = const Color(0xCCFFFFFF)
      ..strokeWidth = 1;
    for (var i = 1; i < n; i++) {
      canvas.drawLine(Offset(s.width * i / n, 0), Offset(s.width * i / n, s.height), p);
      canvas.drawLine(Offset(0, s.height * i / n), Offset(s.width, s.height * i / n), p);
    }
    canvas.drawRect(
        Offset.zero & s,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(_ThirdsPainter o) => o.n != n;
}

/// The inputs the layout needs from the build context (refreshed on every page build).
class _Env {
  const _Env(this.size, this.pad, this.marginL, this.marginR, this.topBarBottom, this.dockBottom, this.keyboard, this.textScale, this.photoPad);
  final Size size;
  final EdgeInsets pad;
  final double marginL, marginR, topBarBottom, dockBottom, keyboard, textScale;
  final EdgeInsets photoPad;
}

/// Where the photo region, the panel and the dock are (and were); interpolated while the layout animates.
/// The bar under the photo in a cover-size window: previous, the position and the one line, next.
const double kCoverBar = 56;

class _PanelGeo {
  const _PanelGeo(
      {required this.region,
      required this.panel,
      required this.dock,
      required this.place,
      required this.open,
      required this.group,
      required this.collapsed, this.fit, this.surfaces});
  static const empty = _PanelGeo(region: Rect.zero, panel: Rect.zero, dock: Rect.zero, place: PanelPlace.bottom, open: false, group: null, collapsed: false);

  final Rect region, panel, dock;
  final Rect? fit;
  final FoldSurfaceRects? surfaces;
  _PanelGeo withFit(Rect frame, FoldSurfaceRects? controls) => _PanelGeo(region: region, panel: panel, dock: dock, place: place, open: open, group: group, collapsed: collapsed, fit: frame, surfaces: controls);
  final PanelPlace place;
  final bool open, collapsed;
  final EGroup? group;

  static _PanelGeo lerp(_PanelGeo a, _PanelGeo b, double t) => t >= 1
      ? b
      : _PanelGeo(
          region: Rect.lerp(a.region, b.region, t)!,
          fit: Rect.lerp(a.fit, b.fit, t),
          surfaces: a.surfaces != null && b.surfaces != null ? FoldSurfaceRects.lerp(a.surfaces!, b.surfaces!, t) : b.surfaces,
          panel: Rect.lerp(a.panel, b.panel, t)!,
          dock: Rect.lerp(a.dock, b.dock, t)!,
          place: b.place,
          open: b.open,
          group: b.group,
          collapsed: b.collapsed,
        );

  @override
  bool operator ==(Object o) => o is _PanelGeo && o.region == region && o.panel == panel && o.dock == dock && o.place == place && o.open == open && o.group == group && o.collapsed == collapsed && o.fit == fit && (o.surfaces == null ? surfaces == null : surfaces != null && o.surfaces!.same(surfaces!));

  @override
  int get hashCode => Object.hash(region, panel, dock, place, open, group, collapsed, fit, surfaces?.info, surfaces?.work);
}

/// Shared mobile controls use 15–17 point body labels. Keep desktop labels compact
/// while preserving the user's accessibility scaling.
class _PanelTextScaler extends TextScaler {
  const _PanelTextScaler(this.system);
  final TextScaler system;
  @override
  double scale(double fontSize) => system.scale(math.min(13.0, fontSize));
  @override
  double get textScaleFactor => system.scale(13) / 13;
}
