import 'dart:async';

import 'package:flutter/material.dart';

import '../../models.dart';
import '../../services/detection.dart';
import '../../services/tool_models.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../editor/fold_layout.dart' show isCoverSize;
import '../../widgets/controls.dart';
import '../../widgets/float_bar.dart';
import '../../widgets/icons.dart';
import '../../widgets/material/ceramic.dart';
import '../../widgets/material/glaze.dart';
import '../../widgets/material/paper.dart';
import '../../widgets/material/press.dart';
import '../../widgets/photo_art.dart';
import 'capture_flow.dart';
import 'desktop_library.dart';
import 'conn_card.dart';
import 'camera_flow.dart';
import 'import_flow.dart';
import '../tools/launcher.dart';
import 'photo_tile.dart';
import 'capture_collection_page.dart';
import 'library_controls.dart';

/// 照片 tab: top bar, connection card, day groups, "新到 N 张" pill, empty state.
class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.app, required this.wide});
  final AppState app;
  final bool wide;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final ScrollController _scroll = ScrollController();
  final GlobalKey _firstHeader = GlobalKey();

  /// Where the first group starts in the scroll (measured while its header is built), for the position arithmetic of [_reveal].
  double _topExtent = 0;
  String? _marked;
  Timer? _markTimer;

  AppState get app => widget.app;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    app.revealPhoto.addListener(_onReveal);
  }

  @override
  void dispose() {
    app.revealPhoto.removeListener(_onReveal);
    _markTimer?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  // C5: back from the editor, the photo last looked at is brought into view when it is not, and marked for a moment. A photo already
  // in view does not move the grid. Positions are worked out from the grid's own geometry (the grid is lazy: a row far away has no
  // render object to ask).
  void _onReveal() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _reveal();
      });

  static const double _groupHeaderH = 60; // 24 above + 28 (select mode: 12 above + 48), + 8 below: 60 either way

  void _measureTop() {
    final header = _firstHeader.currentContext?.findRenderObject();
    final scroller = _scroll.hasClients ? _scroll.position.context.storageContext.findRenderObject() : null;
    if (header is RenderBox && scroller is RenderBox && header.attached && scroller.attached) {
      _topExtent = header.localToGlobal(Offset.zero, ancestor: scroller).dy + _scroll.offset;
    }
  }

  void _reveal() {
    final r = app.revealPhoto.value;
    if (r == null || !_scroll.hasClients || app.usesDesktopFiles) return;
    final id = r.$1;
    final groups = [for (final g in app.groups) if (_rowsOf(g).isNotEmpty) g];
    var gi = -1, index = -1;
    for (var i = 0; i < groups.length && gi < 0; i++) {
      final at = _rowsOf(groups[i]).indexWhere((ph) => ph.id == id);
      if (at >= 0) {
        gi = i;
        index = at;
      }
    }
    if (gi < 0) return;
    _measureTop();
    final box = context.findRenderObject();
    final width = (box is RenderBox ? box.size.width : MediaQuery.sizeOf(context).width) - (widget.wide ? 2 * Sp.l : 0);
    final cols = widget.wide ? (width / 126).ceil() : 3;
    final cell = (width - (cols - 1) * Sp.grid) / cols;
    var y = _topExtent;
    for (var i = 0; i < gi; i++) {
      final n = _rowsOf(groups[i]).length;
      final rowsN = (n / cols).ceil();
      y += _groupHeaderH + rowsN * cell + (rowsN - 1) * Sp.grid;
    }
    y += _groupHeaderH + (index ~/ cols) * (cell + Sp.grid);
    final pos = _scroll.position;
    final bottomPad = widget.wide && !app.selectMode ? 24.0 : floatBarClearance(context);
    final visible = y >= pos.pixels && y + cell <= pos.pixels + pos.viewportDimension - bottomPad;
    if (!visible) {
      final to = (y - pos.viewportDimension * 0.3).clamp(0.0, pos.maxScrollExtent).toDouble();
      _scroll.animateTo(to, duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
    }
    setState(() => _marked = id);
    _markTimer?.cancel();
    _markTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _marked = null);
    });
  }

  /// The tiles a group shows: a capture collection is one cover tile (same rule as the grid's build).
  List<Photo> _rowsOf(PhotoGroup g) {
    final members = <String>{};
    final covers = <String>{};
    if (!app.selectMode) {
      final visible = {for (final gg in app.groups) for (final ph in gg.photos) ph.id};
      for (final collection in app.captureCollections) {
        if (!collection.photoIds.every(visible.contains)) continue;
        covers.add(app.photos.firstWhere((ph) => collection.photoIds.contains(ph.id)).id);
        members.addAll(collection.photoIds);
      }
    }
    return g.photos.where((ph) => !members.contains(ph.id) || covers.contains(ph.id)).toList();
  }

  void _onScroll() {
    final off = _scroll.hasClients ? _scroll.offset : 0;
    if (off > 48) {
      app.setFrozen(true); // freeze the list while the user is away from the top
    } else if (!app.selectMode) {
      app.setFrozen(false);
    }
  }

  void _toTop() {
    app.releaseNew();
    if (_scroll.hasClients) {
      _scroll.animateTo(0, duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (app.usesDesktopFiles) return DesktopLibrary(app: app);
    final c = context.c;
    final top = MediaQuery.paddingOf(context).top;
    return ColoredBox(
      color: c.bg,
      child: Column(children: [
        _TopBar(app: app, wide: widget.wide || isCoverSize(MediaQuery.sizeOf(context)), top: top),
        Expanded(
          child: Stack(children: [
            _body(context),
            if (app.newCount > 0 && !app.selectMode)
              Positioned(
                top: 8,
                left: 0,
                right: 0,
                child: Center(child: _NewPill(count: app.newCount, onTap: _toTop)),
              ),
          ]),
        ),
      ]),
    );
  }

  Widget _body(BuildContext context) {
    final groups = app.groups;
    final byMember = <String, DetectedGroup>{};
    final coverIds = <String>{};
    if (!app.selectMode) {
      final visible = {for (final g in groups) for (final ph in g.photos) ph.id};
      for (final collection in app.captureCollections) {
        // A filtered view exposes originals rather than hiding partial groups.
        if (!collection.photoIds.every(visible.contains)) continue;
        final cover = app.photos.firstWhere((ph) => collection.photoIds.contains(ph.id)).id;
        coverIds.add(cover);
        for (final id in collection.photoIds) { byMember[id] = collection; }
      }
    }
    final rows = {for (final g in groups) g: g.photos.where((ph) => !byMember.containsKey(ph.id) || coverIds.contains(ph.id)).toList()};
    // the floating capsule (tabs, or the selection actions) covers the bottom edge: the last row ends above it
    final bottomPad = widget.wide && !app.selectMode ? 24.0 : floatBarClearance(context);
    final cover = isCoverSize(MediaQuery.sizeOf(context));
    return CustomScrollView(
      key: const ValueKey('home-scroll'),
      controller: _scroll,
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: Sp.s)),
        // Camera actions remain reachable on wide mobile layouts as well. The cover window (COL-05, adaptive.md) only browses, selects, deletes
        // and publishes: no connection or task cards there, the title row carries the compact status; the work behind them keeps running.
        if (!cover && (!widget.wide || app.connState != ConnState.connected || app.usbCardActive || cameraActionsAvailable(app))) SliverToBoxAdapter(child: ConnCard(app: app, compact: app.selectMode)),
        if (!cover && app.hasBackgroundJob) SliverToBoxAdapter(child: _TaskBar(job: app.job!)),
        if (!cover && app.importing) const SliverToBoxAdapter(child: _ImportBar()),
        if (!cover && !app.isEmpty && !app.selectMode && !app.filtered) SliverToBoxAdapter(child: _EntryCards(app: app)),
        if (!app.isEmpty || app.filtered) SliverToBoxAdapter(child: LibraryFilters(app)),
        if (app.recentlyDeleted.isNotEmpty) SliverToBoxAdapter(child: _TrashEntry(app: app)),
        if (groups.isEmpty && app.filtered)
          SliverToBoxAdapter(child: _NoResults(app: app))
        else if (app.isEmpty)
          SliverFillRemaining(hasScrollBody: false, child: _Empty(app: app))
        else
          for (final g in groups.where((g) => rows[g]!.isNotEmpty)) ...[
            SliverToBoxAdapter(child: _GroupHeader(key: g == groups.where((x) => rows[x]!.isNotEmpty).first ? _firstHeader : null, app: app, group: g)),
            // wide windows: the grid keeps the page margins (the title, the cards and the group headers sit on them), both sides
            SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: widget.wide ? Sp.l : 0),
              sliver: SliverGrid(
                delegate: SliverChildBuilderDelegate(
                  (context, i) {
                    final photo = rows[g]![i], collection = byMember[rows[g]![i].id];
                    return collection == null ? PhotoTile(app: app, photo: photo, marked: photo.id == _marked) : CollectionCover(app: app, group: collection);
                  },
                  childCount: rows[g]!.length,
                ),
                gridDelegate: widget.wide
                    ? const SliverGridDelegateWithMaxCrossAxisExtent(
                        maxCrossAxisExtent: 126, mainAxisSpacing: Sp.grid, crossAxisSpacing: Sp.grid)
                    : const SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 3, mainAxisSpacing: Sp.grid, crossAxisSpacing: Sp.grid),
              ),
            ),
          ],
        SliverToBoxAdapter(child: SizedBox(height: bottomPad)),
      ],
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({required this.app, required this.wide, required this.top});
  final AppState app;
  final bool wide;
  final double top;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    if (app.selectMode) {
      final n = app.selectedIds.length;
      // the selection state is a ceramic capsule on the stage: the way out, and the count (always visible, COL-03)
      return Container(
        height: top + 64,
        padding: EdgeInsets.only(top: top + 8, left: 8, right: 8, bottom: 8),
        alignment: Alignment.centerLeft,
        child: CeramicSurface(
          key: const ValueKey('select-bar-top'),
          radius: 24,
          child: SizedBox(
            height: 48,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              DIconButton(DI.close, label: '退出选择', onPressed: app.exitSelect),
              Padding(padding: const EdgeInsets.only(right: Sp.l, left: 2), child: Text(n == 0 ? '选择照片' : '已选 $n 张', style: T.title(c.text))),
            ]),
          ),
        ),
      );
    }
    return Container(
      padding: EdgeInsets.only(top: top, left: Sp.l, right: 4),
      height: top + 64,
      child: Row(children: [
        Text('照片', style: T.title(c.text)),
        const SizedBox(width: Sp.m),
        Expanded(
          child: wide && !app.isEmpty
              ? Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                  Dot(app.processingCount > 0 ? c.accent : c.okIcon),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                        app.processingCount > 0
                            ? '${app.sourceLabel} · 处理中 ${app.processingCount} 张'
                            : '${app.sourceLabel} · 已处理 ${app.processedCount} 张',
                        key: const ValueKey('home-status'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: T.body(c.text2, tabular: true)),
                  ),
                  const SizedBox(width: 8),
                ])
              : const SizedBox.shrink(),
        ),
        if (app.isDemo || app.captureBackend.available)
          KeyedSubtree(
            key: const ValueKey('capture-button'),
            child: DIconButton(DI.camera, label: '拍照', ceramic: true, onPressed: () => captureAndEdit(context, app)),
          ),
        KeyedSubtree(
          key: const ValueKey('import-button'),
          child: DIconButton(DI.plus, label: '导入照片…', ceramic: true, onPressed: () => importMenu(context, app)),
        ),
        if (!app.isEmpty)
          KeyedSubtree(
            key: const ValueKey('select-toggle'),
            child: DIconButton(DI.select, label: '选择照片', ceramic: true, onPressed: () => app.enterSelect()),
          ),
      ]),
    );
  }
}

class _NewPill extends StatelessWidget {
  const _NewPill({required this.count, required this.onTap});
  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(
      button: true,
      label: '新到 $count 张',
      excludeSemantics: true,
      child: GestureDetector(
        key: const ValueKey('new-pill'),
        onTap: onTap,
        // the one striking element of the page, and only while the list is frozen: the primary glaze
        child: SizedBox(
          height: 44,
          child: GlazeFill(
            tones: c.glaze.action,
            radius: 22,
            button: true,
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Center(widthFactor: 1, child: Text('新到 $count 张', style: T.body(c.onAccent, w: FontWeight.w500, tabular: true))),
          ),
        ),
      ),
    );
  }
}

class _GroupHeader extends StatelessWidget {
  const _GroupHeader({super.key, required this.app, required this.group});
  final AppState app;
  final PhotoGroup group;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final sel = group.photos.where(app.selectable).toList();
    final all = sel.isNotEmpty && sel.every((p) => app.isSelected(p.id));
    return Padding(
      padding: EdgeInsets.fromLTRB(Sp.l, app.selectMode ? Sp.m : Sp.xl, Sp.l, app.selectMode ? 0 : Sp.s),
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: app.selectMode ? 48 : 28),
        // the count takes at most 60% of the row; at large text the title and the count take a line each (nothing is clipped)
        child: MediaQuery.textScalerOf(context).scale(1) > 1.3 && !app.selectMode
            ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(group.title, style: T.body17(c.text, w: FontWeight.w500)),
                Text(group.countText, style: T.small(c.text2, tabular: true)),
              ])
            : LayoutBuilder(
          builder: (context, box) => Row(children: [
            Expanded(child: Text(group.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: T.body17(c.text, w: FontWeight.w500))),
            if (app.selectMode)
              TextAction(all ? '取消全选' : '全选', onPressed: () => all ? app.deselectAll(sel) : app.selectAll(sel))
            else
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: box.maxWidth * 0.6),
                child: Text(group.countText, maxLines: 1, overflow: TextOverflow.ellipsis, style: T.small(c.text2, tabular: true)),
              ),
          ]),
        ),
      ),
    );
  }
}

/// Background task bar (requirements 4.2.1 item 3): spinner, what is running, percent. `role=status`.
class _TaskBar extends StatelessWidget {
  const _TaskBar({required this.job});
  final ToolJob job;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return ListenableBuilder(
      listenable: job,
      builder: (context, _) => Semantics(
        liveRegion: true,
        container: true,
        label: '${job.kind.runningTitle}，${job.percent}%',
        // information, so paper (no controls on it)
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Sp.l, Sp.s, Sp.l, 0),
          child: PaperSurface(
            key: const ValueKey('task-bar'),
            padding: const EdgeInsets.symmetric(horizontal: Sp.l, vertical: Sp.m),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 24),
              child: Row(children: [
                Spinner(size: 18, color: c.paperText),
                const SizedBox(width: Sp.m),
                Expanded(child: Text(job.kind.runningTitle, style: T.body(c.paperText, w: FontWeight.w500))),
                Text('${job.percent}%', style: T.body(c.paperText, tabular: true)),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

/// Shown while picked originals are copied into the app (a large RAW takes a few seconds).
class _ImportBar extends StatelessWidget {
  const _ImportBar();

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(
      liveRegion: true,
      container: true,
      label: '正在导入',
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Sp.l, Sp.s, Sp.l, 0),
        child: PaperSurface(
          key: const ValueKey('import-bar'),
          padding: const EdgeInsets.symmetric(horizontal: Sp.l, vertical: Sp.m),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 24),
            child: Row(children: [
              Spinner(size: 18, color: c.paperText),
              const SizedBox(width: Sp.m),
              Expanded(child: Text('正在导入', style: T.body(c.paperText, w: FontWeight.w500))),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Composite entry cards: detected HDR sets / panorama sequences and the latest video (requirements 4.2.4). Every card can be closed (and
/// stays closed for the same photos); one shows at a time and the rest fold into one line, "还有 N 个可合成", so the grid is not pushed down.
class _EntryCards extends StatefulWidget {
  const _EntryCards({required this.app});
  final AppState app;

  @override
  State<_EntryCards> createState() => _EntryCardsState();
}

class _EntryCardsState extends State<_EntryCards> {
  bool _more = false;

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final c = context.c;
    // Merge cards need the engine's merge build; the video card needs the platform's video layer (iOS has neither today).
    final cards = app.engine.available ? app.detectedCards : const <DetectedGroup>[];
    final v = app.videoCard;
    final rows = <Widget>[
      for (final g in cards)
        _EntryRow(
          key: ValueKey('entry-${g.kind}-${g.photoIds.first}'),
          title: g.title,
          subtitle: g.subtitle,
          photos: [for (final id in g.photoIds) ?app.photoById(id)],
          onTap: () => openMergeTool(context, app, app.draftForGroup(g)),
          // a wrong detection is corrected here (not a group: gone, remembered for this group) or inside the tool (从全部照片中选…)
          onDismiss: () => app.dismissDetected(g),
        ),
      if (v != null)
        _EntryRow(
          key: const ValueKey('entry-video'),
          title: '视频 → 动态照片',
          subtitle: '${LiveDraft.clock(v.seconds)} · 截取 3 秒',
          photos: const [],
          onTap: () => openLiveTool(context, app, video: v),
          onDismiss: () => app.dismissVideo(v),
        ),
    ];
    if (rows.isEmpty) return const SizedBox.shrink();
    final shown = _more ? rows : rows.take(1).toList();
    final rest = rows.length - shown.length;
    return Column(key: const ValueKey('entry-cards'), children: [
      ...shown,
      if (rest > 0)
        Semantics(
          button: true,
          label: '还有 $rest 个可合成',
          excludeSemantics: true,
          child: GestureDetector(
            key: const ValueKey('entry-more'),
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _more = true),
            child: Container(
              constraints: const BoxConstraints(minHeight: kHit),
              padding: const EdgeInsets.symmetric(horizontal: Sp.l),
              alignment: Alignment.centerLeft,
              child: Text('还有 $rest 个可合成', style: T.small(c.accent, w: FontWeight.w500)),
            ),
          ),
        ),
    ]);
  }
}

class _EntryRow extends StatelessWidget {
  const _EntryRow({super.key, required this.title, required this.subtitle, required this.photos, required this.onTap, this.onDismiss});
  final String title;
  final String subtitle;
  final List<Photo> photos;
  final VoidCallback onTap;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final main = Semantics(
      button: true,
      label: '$title，$subtitle',
      excludeSemantics: true,
      child: Pressable(
        onTap: onTap,
        focusRadius: MatRadii.menuItem,
        builder: (context, p) => pressTransform(
          p,
          1,
          0.985,
          DecoratedBox(
            decoration: BoxDecoration(color: c.ceramic.wellTop.withValues(alpha: p), borderRadius: BorderRadius.circular(MatRadii.menuItem)),
            child: Container(
              constraints: const BoxConstraints(minHeight: 64),
              padding: const EdgeInsets.symmetric(horizontal: Sp.m, vertical: Sp.s),
              child: Row(children: [
                SizedBox(
                  width: 64,
                  height: 48,
                  child: photos.isEmpty
                      ? Center(child: SizedBox(width: 40, height: 40, child: CeramicWell(radius: 14, child: Center(child: DIcon(DI.play, size: 18, color: c.text2)))))
                      : Stack(children: [
                          for (var i = 0; i < photos.length.clamp(1, 3); i++)
                            Positioned(
                              left: i * 8.0,
                              top: (2 - i) * 2.0,
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(Rd.thumb),
                                child: Container(
                                    width: 40,
                                    height: 40,
                                    decoration: BoxDecoration(border: Border.all(color: c.ceramic.glaze[1], width: 1.5), borderRadius: BorderRadius.circular(Rd.thumb)),
                                    child: PhotoArt(photos[i], cacheWidth: 120)),
                              ),
                            ),
                        ]),
                ),
                const SizedBox(width: Sp.m),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                    Text(title, style: T.body17(c.text)),
                    Text(subtitle, style: T.small(c.text2, tabular: true)),
                  ]),
                ),
                if (onDismiss == null) DIcon(DI.forward, size: 18, color: c.text2),
              ]),
            ),
          ),
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(Sp.l, Sp.xs, Sp.l, Sp.xs),
      child: CeramicSurface(
        radius: MatRadii.panelInner,
        padding: const EdgeInsets.all(MatRadii.panelInner - MatRadii.menuItem),
        child: Row(children: [
          Expanded(child: main),
          if (onDismiss != null) KeyedSubtree(key: const ValueKey('entry-dismiss'), child: DIconButton(DI.close, label: '不是一组', color: c.text2, onPressed: onDismiss)),
        ]),
      ),
    );
  }
}

/// The way into 最近删除: a ceramic row with the count, only while something is in there.
class _TrashEntry extends StatelessWidget {
  const _TrashEntry({required this.app});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final n = app.recentlyDeleted.length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Sp.l, Sp.xs, Sp.l, Sp.xs),
      child: Semantics(
        button: true,
        label: '最近删除，$n 张',
        excludeSemantics: true,
        child: Pressable(
          key: const ValueKey('trash-entry'),
          onTap: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => RecentlyDeletedPage(app))),
          focusRadius: MatRadii.panelInner,
          builder: (context, p) => CeramicSurface(
            radius: MatRadii.panelInner,
            press: p,
            padding: const EdgeInsets.symmetric(horizontal: Sp.l),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: kHit),
              child: Row(children: [
                DIcon(DI.trash, size: 20, color: c.text2),
                const SizedBox(width: Sp.m),
                Expanded(child: Text('最近删除 · $n', style: T.body(c.text, tabular: true))),
                DIcon(DI.forward, size: 18, color: c.text2),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

/// A filter that matches nothing: said once, with the way back; the filters stay visible on the row above (EXP-05).
class _NoResults extends StatelessWidget {
  const _NoResults({required this.app});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Sp.xl, Sp.xl * 2, Sp.xl, Sp.xl),
      child: Column(key: const ValueKey('no-results'), children: [
        Text('没有符合筛选条件的照片', textAlign: TextAlign.center, style: T.body17(c.text, w: FontWeight.w500)),
        const SizedBox(height: Sp.xs),
        Text('换一个筛选，或者清除。', textAlign: TextAlign.center, style: T.small(c.text2)),
        const SizedBox(height: Sp.l),
        SizedBox(width: 200, child: SecondaryButton('清除筛选', height: 48, onPressed: () => app.selectFilter(null))),
      ]),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty({required this.app});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    // access allowed and the first scan (last 7 days only) came back empty: say so instead of "no photos"
    final recent = !app.isDemo && app.mediaPermitted && app.scanDone;
    return Center(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        // a groove with the camera in it: the place photos will be
        SizedBox(width: 88, height: 88, child: CeramicWell(radius: 30, child: Center(child: DIcon(DI.camera, size: 40, color: c.text2, stroke: 1.6)))),
        const SizedBox(height: Sp.l),
        Text(recent ? '最近 7 天没有新照片' : '还没有照片', style: T.body17(c.text, w: FontWeight.w500)),
        const SizedBox(height: Sp.l),
        SizedBox(
          width: 200,
          child: KeyedSubtree(
              key: const ValueKey('empty-import'),
              child: PrimaryButton(app.usesDesktopFiles ? '打开文件夹…' : '从相册选…', height: 48,
                  onPressed: () => importAndEdit(context, app, source: app.usesDesktopFiles ? 'folder' : 'photos'))),
        ),
        // one main action: connecting the camera lives on the connection card and the top bar's camera icon, not a third time here
        if (app.mediaLimited)
          KeyedSubtree(
              key: const ValueKey('empty-more'),
              child: TextAction('选择更多照片…', onPressed: () => app.chooseMorePhotos())),
        if (canPickFiles || app.usesDesktopFiles)
          KeyedSubtree(
              key: const ValueKey('empty-import-files'),
              child: TextAction('从文件选…', onPressed: () => importAndEdit(context, app, source: 'files'))),
        const SizedBox(height: 96),
      ]),
    );
  }
}
