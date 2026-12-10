import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../model/catalog.dart';
import '../../models.dart';
import '../../services/export_error.dart';
import '../../services/share_service.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/export_size.dart';
import '../../widgets/icons.dart';
import '../../widgets/material/ceramic.dart';
import '../../widgets/material/ceramic_dialogs.dart';
import '../../widgets/material/paper.dart';
import '../../widgets/photo_art.dart';
import 'publish_done_page.dart';

/// Opens the publish sheet for [ids] (in order). Resolves when the whole flow closes; true when the
/// user finished via the done screen's "完成" (callers then leave selection mode).
Future<bool> openPublish(BuildContext context, AppState app, List<String> ids) async {
  final r = await Navigator.of(context).push<bool>(PageRouteBuilder<bool>(
    opaque: false,
    barrierColor: context.c.scrim,
    barrierDismissible: false,
    transitionDuration: const Duration(milliseconds: 250),
    pageBuilder: (_, _, _) => PublishPage(app: app, ids: List.of(ids)),
    transitionsBuilder: (_, anim, _, child) => SlideTransition(
        position: Tween(begin: const Offset(0, 1), end: Offset.zero)
            .animate(CurvedAnimation(parent: anim, curve: Curves.easeOut)),
        child: child),
  ));
  return r ?? false;
}

double _ratioOf(String r, Photo p) {
  if (r == 'orig') return p.ratio ?? 1.5;
  final s = r.split(':');
  return double.parse(s[0]) / double.parse(s[1]);
}

String ratioName(String r) => r == 'orig' ? '原比例' : r;

class PublishPage extends StatefulWidget {
  const PublishPage({super.key, required this.app, required this.ids});
  final AppState app;
  final List<String> ids;

  @override
  State<PublishPage> createState() => _PublishPageState();
}

class _PublishPageState extends State<PublishPage> {
  late List<String> _ids = widget.ids;
  Preset _preset = presets[0];
  late String _ratio = _preset.defRatio;
  late int _size = _preset.longEdge ?? widget.app.settings.exportLongEdge;
  late bool _strip = widget.app.settings.stripLocation; // "去除位置信息": reaches the export call; GPS is written only when kept and the original has a fix
  bool _split = false;
  int _batch = 0;
  // "HDR 照片" (Ultra HDR gain-map JPEG): offered only when at least one photo has highlights worth encoding; off by default.
  bool _hdr = false;
  bool _moreOpen = false;
  bool _hdrAvailable = false;
  String _hdrFor = '';
  // "色彩空间": sRGB (default) or 广色域 P3; offered only when at least one photo has colour outside sRGB worth keeping (AppState.wideGamutOf).
  bool _p3 = false;
  bool _p3Available = false;

  // What already came out of the export, so a retry only redoes what failed (publish.md, C14): photo id -> path ('' = saved to the
  // gallery). Valid only for the options in [_exportKey] and the hand-off kind in [_exportFallback]; any change of option clears it.
  final Map<String, String> _exported = {};
  // Photo id -> why it did not come out. Shown in the page (the failure card and a marked thumbnail), not only in a toast.
  final Map<String, ExportFailure> _failed = {};
  bool _failDetails = false;
  String _exportKey = '';
  bool _exportFallback = false;

  String get _optionsKey => '${_preset.id}|$_ratio|$_size|$_strip|${_hdr && _hdrAvailable}|${_p3 && _p3Available}';

  @override
  void initState() {
    super.initState();
    app.exportSheetOpened();
    _probeHdr();
  }

  @override
  void dispose() {
    app.exportSheetClosed();
    super.dispose();
  }

  void _probeHdrSoon() => Future.microtask(_probeHdr);

  Future<void> _probeHdr() async {
    final ids = List<String>.of(_ids);
    final key = ids.join(',');
    if (key == _hdrFor) return;
    _hdrFor = key;
    var any = false, wide = false;
    for (final id in ids) {
      final ph = app.photoById(id);
      if (ph == null) continue;
      if (!any && await app.hdrHeadroomOf(ph) > 0) any = true;
      if (!wide && await app.wideGamutOf(ph) >= AppState.wideGamutMinShare) wide = true;
      if (any && wide) break;
    }
    if (!mounted || _hdrFor != key) return;
    setState(() {
      _hdrAvailable = any;
      if (!any) _hdr = false;
      _p3Available = wide;
      if (!wide) _p3 = false;
    });
  }

  AppState get app => widget.app;

  int get _limit => _preset.maxCount ?? 1 << 30;
  bool get _overLimit => !_split && _ids.length > _limit;
  int get _batches => _split ? (_ids.length / _limit).ceil() : 1;
  List<String> get _cur {
    if (!_split) return _ids;
    final a = _batch * _limit;
    return _ids.sublist(a, math.min(_ids.length, a + _limit));
  }

  List<Photo> get _photos => [for (final id in _cur) if (app.photoById(id) != null) app.photoById(id)!];

  @visibleForTesting
  void debugSetPresetForTest(Preset p) => _pick(p);

  /// The user tapped a preset (the default one is not a choice of a platform).
  bool _presetChosen = false;

  void _pick(Preset p) => setState(() {
        _presetChosen = true;
        _preset = p;
        _ratio = p.defRatio;
        _size = p.longEdge ?? app.settings.exportLongEdge;
        _split = false;
        _batch = 0;
      });

  void _remove(int i) {
    final id = _cur[i];
    if (_cur.length == 1 && _ids.length == 1) {
      Navigator.of(context).pop(false);
      return;
    }
    _probeHdrSoon();
    setState(() {
      _failed.remove(id);
      _exported.remove(id);
      _ids = List.of(_ids)..remove(id);
      if (_split && _batch >= _batches) _batch = _batches - 1;
      if (_split && _ids.length <= _limit) _split = false;
    });
  }

  void _move(int i, int d) {
    final id = _cur[i];
    final g = _ids.indexOf(id);
    final h = g + d;
    if (h < 0 || h >= _ids.length) return;
    setState(() {
      final l = List.of(_ids);
      l[g] = l[h];
      l[h] = id;
      _ids = l;
    });
  }

  String get _title => _split ? '第 ${_batch + 1}/$_batches 篇 · ${_cur.length} 张' : '发布 ${_ids.length} 张';

  // ------------------------------------------------------------ share
  bool _handoffOpen = false;

  Future<void> _chooseHandoff() async {
    // one tap = one sheet: a second tap while the sheet is opening or open, or while the export runs, does nothing
    if (_handoffOpen) return;
    _handoffOpen = true;
    try {
      await _chooseHandoffSheet();
    } finally {
      _handoffOpen = false;
    }
  }

  Future<void> _chooseHandoffSheet() async {
    final choice = await showCeramicSheet<String>(
      context: context,
      builder: (ctx) {
        final c = ctx.c;
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(Sp.l, 8, Sp.l, 4),
              child: Semantics(header: true, child: Text('分享 ${_cur.length} 张', style: T.title(c.text))),
            ),
            CeramicSheetRow(
              key: const ValueKey('handoff-system'),
              title: app.usesDesktopFiles ? '导出到文件夹…' : '系统分享…',
              sub: app.usesDesktopFiles ? '导出 JPEG 并交给系统，Dapple 不会替你发布' : '导出后打开系统分享面板，由你选择发到哪里；Dapple 不会替你发布',
              onTap: () => Navigator.pop(ctx, 'system'),
            ),
            if (_preset.app != null && !app.usesDesktopFiles)
              CeramicSheetRow(
                key: const ValueKey('handoff-gallery'),
                title: '存入相册，再打开${_preset.app}',
                sub: '照片先存入相册「Dapple」，之后在${_preset.app}里自己选；这是存到本机，不是发布',
                onTap: () => Navigator.pop(ctx, 'gallery'),
              ),
          ]),
        );
      },
    );
    if (choice != null && mounted) await _run(choice == 'gallery');
  }

  /// Exports what has not come out yet. Photos that fail are named in the page (a card and a mark on the thumbnail) and the rest
  /// keep their result, so a retry redoes only the failed ones and "skip" hands over the others (publish.md, C14).
  Future<void> _run(bool fallback) async {
    final photos = _photos;
    if (_exportKey != _optionsKey || _exportFallback != fallback) {
      _exported.clear();
      _exportKey = _optionsKey;
      _exportFallback = fallback;
    }
    setState(_failed.clear);
    final todo = [for (final p in photos) if (!_exported.containsKey(p.id)) p];
    final progress = ValueNotifier<double>(0);
    var cancelled = false;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ExportDialog(progress: progress, total: todo.length, onCancel: () => cancelled = true),
    );
    await _export(todo, fallback, progress, () => cancelled);
    if (!mounted) return;
    Navigator.of(context).pop(); // dialog
    if (cancelled) return;
    if (_failed.isNotEmpty) {
      setState(() {}); // the failure card and the marked thumbnails
      return;
    }
    await _handOff(photos, fallback);
  }

  /// "跳过没成功的，继续发其余的": hands over what came out, and says on the done page how many were left out.
  Future<void> _skipFailed() async {
    final ok = [for (final p in _photos) if (_exported.containsKey(p.id)) p];
    final skipped = _photos.length - ok.length;
    if (ok.isEmpty) return;
    await _handOff(ok, _exportFallback, skipped: skipped);
  }

  Future<void> _handOff(List<Photo> photos, bool fallback, {int skipped = 0}) async {
    var handed = true;
    if (!fallback) handed = await ShareService.instance.shareFiles([for (final p in photos) _exported[p.id]!]);
    if (!mounted || !handed) return;
    // one photo and no platform picked: nothing to walk through, back to where the user came from with the short toast
    if (photos.length == 1 && !_presetChosen && !_split && skipped == 0) {
      app.showToast(fallback ? '已存入相册「Dapple」' : '已交给系统分享');
      Navigator.of(context).pop(true);
      return;
    }
    final hasNext = _split && _batch + 1 < _batches;
    final r = await Navigator.of(context).push<DoneResult>(MaterialPageRoute(
      builder: (_) => PublishDonePage(
        app: app,
        preset: _preset,
        count: photos.length,
        skipped: skipped,
        ratio: _ratio,
        size: _size,
        fallback: fallback,
        nextBatch: hasNext ? _batch + 2 : null,
      ),
    ));
    if (!mounted) return;
    switch (r) {
      case DoneResult.finish:
        Navigator.of(context).pop(true);
      case DoneResult.next:
        setState(() {
          _batch++;
          _failed.clear();
        });
      case DoneResult.again:
      case null:
        break;
    }
  }

  /// Exports [todo] one by one into [_exported]; a photo that throws is recorded in [_failed] and the loop goes on.
  Future<void> _export(List<Photo> todo, bool fallback, ValueNotifier<double> progress, bool Function() cancelled) async {
    for (var i = 0; i < todo.length; i++) {
      if (cancelled()) return;
      final ph = todo[i];
      try {
        if (fallback) {
          // saveToGallery reports how many actually reached the album; 0 is a failure of this photo, not a success
          final saved = await app.saveToGallery([ph],
              longEdge: _size, cropOverride: _ratio, hdr: _hdr && _hdrAvailable, stripLocation: _strip, wideGamut: _p3 && _p3Available);
          if (saved == 0) {
            _failed[ph.id] = galleryNotSaved;
          } else {
            _exported[ph.id] = '';
          }
        } else {
          _exported[ph.id] = await app.exportJpeg(ph,
              longEdge: _size, cropOverride: _ratio, hdr: _hdr && _hdrAvailable, stripLocation: _strip, wideGamut: _p3 && _p3Available);
        }
      } catch (e) {
        _failed[ph.id] = classifyExportError(e);
      }
      progress.value = (i + 1) / todo.length;
    }
  }

  // ------------------------------------------------------------ build
  List<_Warn> _warnings() {
    final w = <_Warn>[];
    final ps = _photos;
    for (var i = 0; i < ps.length; i++) {
      if (ps[i].processing) w.add(_Warn('第 ${i + 1} 张还在处理，现在发出的是预览图'));
      if (ps[i].flag) w.add(_Warn('第 ${i + 1} 张暗部噪点较多'));
    }
    if (_overLimit) {
      final k = (_ids.length / _limit).ceil();
      w.add(_Warn('${_preset.name}一次最多 $_limit 张', actionLabel: '拆成 $k 篇', onAction: () => setState(() {
            _split = true;
            _batch = 0;
          })));
    }
    return w;
  }

  /// Height of the thumbnail strip: 104, or 72 on a short window (landscape phone) so the presets and the options stay in view.
  double _stripH = 104;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final mq = MediaQuery.of(context);
    final size = mq.size;
    final wide = size.width >= 600;
    // landscape phone / unfolded inner screen: two columns (photos and presets | options and the button), audit F45
    final twoCol = size.width >= 720 && size.width >= size.height;
    _stripH = size.height < 480 ? 72 : 104;
    // the system gesture / navigation zone counts as well as the reported inset: the button stays clear of where the system takes touches
    final footer = math.max(math.max(mq.padding.bottom, mq.systemGestureInsets.bottom), 16.0);
    final top = wide ? 48.0 : mq.padding.top;
    final header = SizedBox(
      height: 64,
      child: Row(children: [
        const SizedBox(width: 8),
        DIconButton(DI.close, key: const ValueKey('publish-close'), label: '关闭', ceramic: true, onPressed: () => Navigator.of(context).pop(false)),
        const SizedBox(width: Sp.m),
        Expanded(child: Semantics(header: true, child: Text(_title, key: const ValueKey('publish-title'), maxLines: 1, overflow: TextOverflow.ellipsis, style: T.title(c.text)))),
        const SizedBox(width: 16),
      ]),
    );
    final where = <Widget>[
      _strip_(),
      // the failure sits right under the photos it is about, where the marked thumbnail is (not below the fold)
      if (_failed.isNotEmpty) ...[const SizedBox(height: 12), _failureCard()],
      const SizedBox(height: Sp.xl),
      Semantics(header: true, child: Text('发到哪里', style: T.small(c.text2, w: FontWeight.w600))),
      const SizedBox(height: 8),
      _presetGrid(),
    ];
    final how = <Widget>[
      // warnings first: they are what changes the decision (over the limit, a preview-only photo), so they must not sit below the fold
      for (final w in _warnings()) ...[_WarnCard(w), const SizedBox(height: 12)],
      _infoCard(),
      const SizedBox(height: 12),
      _summaryPaper(),
    ];
    Widget button() => Padding(
          padding: EdgeInsets.fromLTRB(16, 8, 16, twoCol ? 16 : footer),
          child: PrimaryButton('分享…', onPressed: _overLimit ? null : _chooseHandoff, key: const ValueKey('publish-share')),
        );
    final Widget body;
    if (twoCol) {
      body = Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Expanded(child: ListView(padding: const EdgeInsets.fromLTRB(16, 4, 8, 16), children: where)),
        Expanded(
          child: Column(children: [
            Expanded(child: ListView(padding: const EdgeInsets.fromLTRB(8, 4, 16, 8), children: how)),
            button(),
          ]),
        ),
      ]);
    } else {
      body = Column(children: [
        Expanded(child: ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 16), children: [...where, const SizedBox(height: 16), ...how])),
        button(),
      ]);
    }
    final shape = RoundedSuperellipseBorder(borderRadius: BorderRadius.vertical(top: const Radius.circular(MatRadii.panel), bottom: Radius.circular(wide ? MatRadii.panel : 0)));
    Widget sheet = Material(
      color: c.bg,
      shape: shape,
      clipBehavior: Clip.antiAlias,
      child: Stack(children: [
        Column(children: [header, Expanded(child: body)]),
        ToastLayer(app: app, bottom: 8 + 52 + footer + 12),
      ]),
    );
    if (twoCol) {
      final pad = mq.padding;
      sheet = Padding(
        padding: EdgeInsets.fromLTRB(math.max(pad.left, 16), math.max(pad.top, 8), math.max(pad.right, 16), math.max(pad.bottom, 8)),
        child: Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 880), child: sheet)),
      );
    } else if (wide) {
      sheet = Center(child: ConstrainedBox(constraints: BoxConstraints(maxWidth: 440, maxHeight: mq.size.height - 96), child: sheet));
    } else {
      sheet = Padding(padding: EdgeInsets.only(top: top), child: sheet);
    }
    return Semantics(scopesRoute: true, explicitChildNodes: true, label: '发布', child: sheet);
  }

  /// A small ceramic disc over a photo: no glaze, no outline (MAT-03); the number and the move / remove buttons of the strip.
  Widget _disc(Widget child, {double d = 26}) => SizedBox(width: d, height: d, child: CeramicSurface(radius: d / 2, smooth: false, child: Center(child: child)));

  Widget _strip_() {
    final ps = _photos;
    final c = context.c;
    return SizedBox(
      height: _stripH,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        clipBehavior: Clip.none,
        itemCount: ps.length,
        separatorBuilder: (_, _) => const SizedBox(width: 12),
        itemBuilder: (_, i) {
          final ph = ps[i];
          final w = math.max(56.0, _stripH * _ratioOf(_ratio, ph));
          final failed = _failed.containsKey(ph.id);
          return SizedBox(
            width: w,
            height: _stripH,
            child: Stack(clipBehavior: Clip.none, children: [
              Positioned.fill(
                  child: DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: failed ? BoxDecoration(border: Border.all(color: c.danger, width: 2), borderRadius: BorderRadius.circular(Rd.thumb)) : const BoxDecoration(),
                child: ClipRRect(borderRadius: BorderRadius.circular(Rd.thumb), child: PhotoArt(ph, cacheWidth: 400)),
              )),
              Positioned(left: 6, top: 6, child: _disc(Text('${i + 1}', textScaler: TextScaler.noScaling, style: T.cap(c.text, w: FontWeight.w600)), d: 24)),
              if (failed) Positioned(left: 6, right: 6, top: 34, child: Center(child: _disc(DIcon(DI.warn, size: 16, color: c.danger), d: 24))),
              Positioned(
                  right: -4,
                  top: -4,
                  child: _MiniBtn(
                      key: ValueKey('thumb-remove-$i'),
                      icon: DI.close,
                      label: '移除第 ${i + 1} 张',
                      onTap: () => _remove(i))),
              if (i > 0)
                Positioned(
                    left: -4,
                    bottom: -4,
                    child: _MiniBtn(key: ValueKey('thumb-left-$i'), icon: DI.back, label: '第 ${i + 1} 张前移', onTap: () => _move(i, -1))),
              if (_ids.indexOf(_cur[i]) < _ids.length - 1 && i < ps.length - 1)
                Positioned(
                    right: -4,
                    bottom: -4,
                    child: _MiniBtn(key: ValueKey('thumb-right-$i'), icon: DI.forward, label: '第 ${i + 1} 张后移', onTap: () => _move(i, 1))),
            ]),
          );
        },
      ),
    );
  }

  /// A single choice (selection.md): the options sit flat in one well and the chosen one is the raised white-ceramic block with a bold label.
  Widget _presetGrid() {
    final c = context.c;
    final big = MediaQuery.textScalerOf(context).scale(15) / 15 >= 1.25; // two columns once the text is large (1.3x already cut "Instagram" in three)
    final cols = big ? 2 : 3;
    final th = (60 * math.max(1.0, MediaQuery.textScalerOf(context).scale(15) / 15 * 0.92)).toDouble();
    Widget cell(Preset p) {
      final on = p == _preset;
      return Semantics(
        button: true,
        selected: on,
        label: '${p.name}，${p.spec}',
        excludeSemantics: true,
        child: GestureDetector(
          key: ValueKey('preset-${p.id}'),
          behavior: HitTestBehavior.opaque,
          onTap: () => _pick(p),
          child: SizedBox(
            height: th,
            child: Stack(children: [
              if (on) const Positioned.fill(child: CeramicRaised(radius: MatRadii.tile - 2)),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: T.body(c.text, w: on ? FontWeight.w600 : FontWeight.w400)),
                  Text(p.spec.split(' · ').first, maxLines: 1, overflow: TextOverflow.ellipsis, style: T.small(c.text2)),
                ]),
              ),
            ]),
          ),
        ),
      );
    }
    final rows = <Widget>[];
    for (var i = 0; i < presets.length; i += cols) {
      rows.add(Row(children: [
        for (var j = i; j < i + cols; j++) Expanded(child: j < presets.length ? cell(presets[j]) : const SizedBox.shrink()),
      ]));
    }
    return Semantics(
      label: '平台预设',
      container: true,
      child: CeramicWell(radius: MatRadii.card - 2, moves: false, padding: const EdgeInsets.all(4), child: Column(children: rows)),
    );
  }

  /// "6336 × 4224 · 2680 万像素" for a single photo whose size is known.
  String? _sizeDims() {
    if (_photos.length != 1 || _ratio != 'orig') return null;
    final d = exportDims(_photos.first, _size);
    return d == null ? null : exportDimsText(d);
  }

  Future<String?> _showRatioSheet() {
    return showCeramicSheet<String>(
      context: context,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (final r in _preset.ratios)
            CeramicSheetRow(key: ValueKey('ratio-$r'), title: ratioName(r), selected: r == _ratio, onTap: () => Navigator.pop(ctx, r)),
        ]),
      ),
    );
  }

  /// What will be exported, said once, on paper (information, no controls): count, ratio, size, format, location, and who publishes.
  Widget _summaryPaper() {
    final c = context.c;
    final n = _photos.length;
    final dims = _sizeDims();
    final lines = <String>[
      '$n 张 JPEG · ${ratioName(_ratio)} · ${exportSizeName(_size)}${dims == null ? '' : '（$dims）'}',
      _strip ? '位置信息：导出的文件里去掉；原片不改' : '位置信息：保留原片里有的',
      '导出的是本机文件。要不要发出去、发到哪里，在下一步由系统分享面板${_preset.app != null ? '或${_preset.app}' : ''}决定；Dapple 看不到你是否发出',
    ];
    return PaperSurface(
      key: const ValueKey('publish-summary'),
      padding: const EdgeInsets.fromLTRB(Sp.l, 12, Sp.l, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('将要导出', style: T.small(c.paperText, w: FontWeight.w600)),
        const SizedBox(height: 4),
        for (final l in lines) Padding(padding: const EdgeInsets.only(top: 2), child: Text(l, style: T.smallL(c.paperText))),
      ]),
    );
  }

  /// Which photos did not come out and why; the two ways on stay here, where the failure happened (publish.md, C14).
  Widget _failureCard() {
    final c = context.c;
    final ps = _photos;
    final rows = <Widget>[];
    for (var i = 0; i < ps.length; i++) {
      final f = _failed[ps[i].id];
      if (f == null) continue;
      rows.add(Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text('第 ${i + 1} 张：${f.reason}。${f.hint}', key: ValueKey('failed-row-$i'), style: T.smallL(c.paperText))));
      if (_failDetails) {
        rows.add(Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Text('详情：${f.detail}', maxLines: 3, overflow: TextOverflow.ellipsis, style: T.cap(c.paperText.withValues(alpha: .7)))));
      }
    }
    final ok = ps.length - _failed.length;
    return Semantics(
      liveRegion: true,
      container: true,
      child: Column(key: const ValueKey('publish-failed'), crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        PaperSurface(
          padding: const EdgeInsets.fromLTRB(Sp.l, 12, Sp.l, 12),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(padding: const EdgeInsets.only(top: 2), child: DIcon(DI.warn, size: 20, color: c.danger)),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${_failed.length} 张没导出成功，其余 $ok 张已导出', style: T.small(c.paperText, w: FontWeight.w600)),
                ...rows,
              ]),
            ),
          ]),
        ),
        const SizedBox(height: 8),
        Wrap(spacing: 8, children: [
          IntrinsicWidth(child: ActionChip32('重试这 ${_failed.length} 张', key: const ValueKey('failed-retry'), onPressed: () => _run(_exportFallback))),
          IntrinsicWidth(child: ActionChip32(_failDetails ? '收起详情' : '详情', key: const ValueKey('failed-details'), onPressed: () => setState(() => _failDetails = !_failDetails))),
          if (ok > 0) IntrinsicWidth(child: ActionChip32('跳过，只发其余 $ok 张', key: const ValueKey('failed-skip'), onPressed: _skipFailed)),
        ]),
      ]),
    );
  }

  Widget _infoCard() {
    final c = context.c;
    // Rows after the first get a top hairline; every row is at least 56 dp tall.
    var n = 0;
    Widget shell(String key, Widget child, {VoidCallback? onTap}) {
      final first = n++ == 0;
      return GestureDetector(
        key: ValueKey(key),
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 56),
          padding: const EdgeInsets.symmetric(vertical: Sp.s),
          decoration: BoxDecoration(border: first ? null : Border(top: BorderSide(color: c.sep))),
          child: child,
        ),
      );
    }

    // "opens a sheet" row: value and a chevron (the chevron only ever means a sheet opens)
    Widget sheetRow(String key, String label, String value, VoidCallback onTap, {String? sub}) => shell(
        key,
        Row(children: [
          Expanded(
              child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(label, style: T.body17(c.text)),
            if (sub != null) Text(sub, key: ValueKey('$key-sub'), maxLines: 2, overflow: TextOverflow.ellipsis, style: T.small(c.text2)),
          ])),
          Text(value, key: ValueKey('$key-value'), style: T.body17(c.text2, w: FontWeight.w400)),
          const SizedBox(width: 4),
          DIcon(DI.forward, size: 18, color: c.text2),
        ]),
        onTap: onTap);

    // two values: a switch, the whole row toggles it
    Widget switchRow(String key, String swKey, String label, bool value, ValueChanged<bool> set) => shell(
        key,
        Row(children: [
          Expanded(child: Text(label, style: T.body17(c.text))),
          const SizedBox(width: Sp.m),
          DSwitch(key: ValueKey(swKey), value: value, label: label, onChanged: set),
        ]),
        onTap: () => set(!value));

    final ratios = _preset.ratios;
    return CeramicSurface(
      radius: MatRadii.card,
      padding: const EdgeInsets.symmetric(horizontal: Sp.l, vertical: 6),
      child: Column(children: [
        if (ratios.length == 1)
          shell(
              'row-ratio',
              Row(children: [
                Expanded(child: Text('比例', style: T.body17(c.text))),
                Text(ratioName(ratios.first), key: const ValueKey('row-ratio-value'), style: T.body17(c.text2, w: FontWeight.w400)),
              ]))
        else if (ratios.length <= 3)
          () {
            final seg = DSegmented(
              key: const ValueKey('seg-ratio'),
              semanticsLabel: '比例',
              labels: [for (final r in ratios) ratioName(r)],
              index: math.max(0, ratios.indexOf(_ratio)),
              onChanged: (i) => setState(() => _ratio = ratios[i]),
            );
            // large text: the segments get their own line under the label instead of being squeezed beside it
            final stacked = MediaQuery.textScalerOf(context).scale(15) / 15 > 1.3;
            return shell(
                'row-ratio',
                stacked
                    ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [Text('比例', style: T.body17(c.text)), const SizedBox(height: Sp.s), seg])
                    : Row(children: [
                        Expanded(child: Text('比例', style: T.body17(c.text))),
                        const SizedBox(width: Sp.m),
                        SizedBox(width: 64.0 * ratios.length + 40, child: seg),
                      ]));
          }()
        else
          sheetRow('row-ratio', '比例', ratioName(_ratio), () async {
            final v = await _showRatioSheet();
            if (v != null && mounted) setState(() => _ratio = v);
          }),
        sheetRow('row-size', '尺寸', exportSizeName(_size), () async {
          final v = await showExportSizeSheet(context, current: _size, photo: _photos.length == 1 ? _photos.first : null);
          if (v != null && mounted) setState(() => _size = v);
        }, sub: _sizeDims()),
        switchRow('row-loc', 'switch-loc', '去除位置信息', _strip, (v) => setState(() => _strip = v)),
        // the two output options are for people who know what they want: behind one 更多 row (it says which are on)
        if (_p3Available || _hdrAvailable)
          shell(
              'row-more',
              Row(children: [
                Expanded(child: Text('更多', style: T.body17(c.text))),
                if (!_moreOpen && (_p3 && _p3Available || _hdr && _hdrAvailable))
                  Text([if (_p3 && _p3Available) '广色域', if (_hdr && _hdrAvailable) 'HDR'].join(' · '),
                      key: const ValueKey('row-more-value'), style: T.body17(c.text2, w: FontWeight.w400)),
                const SizedBox(width: 4),
                DIcon(_moreOpen ? DI.up : DI.down, size: 18, color: c.text2),
              ]),
              onTap: () => setState(() => _moreOpen = !_moreOpen)),
        if (_moreOpen && _p3Available) switchRow('row-cs', 'switch-cs', '广色域（P3）', _p3, (v) => setState(() => _p3 = v)),
        if (_moreOpen && _hdrAvailable) switchRow('row-hdr', 'switch-hdr', 'HDR 输出', _hdr, (v) => setState(() => _hdr = v)),
      ]),
    );
  }
}

class _Warn {
  _Warn(this.text, {this.actionLabel, this.onAction});
  final String text;
  final String? actionLabel;
  final VoidCallback? onAction;
}

/// A warning is information, so it is on paper; the one action (拆成 k 篇) is a ceramic chip under it, not a control on the paper.
class _WarnCard extends StatelessWidget {
  const _WarnCard(this.w);
  final _Warn w;
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      PaperSurface(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Row(children: [
          DIcon(DI.warn, size: 20, color: c.warn),
          const SizedBox(width: 12),
          Expanded(child: Text(w.text, style: T.smallL(c.paperText))),
        ]),
      ),
      if (w.actionLabel != null) Align(alignment: Alignment.centerRight, child: ActionChip32(w.actionLabel!, key: const ValueKey('warn-split'), onPressed: w.onAction)),
    ]);
  }
}

class _MiniBtn extends StatelessWidget {
  const _MiniBtn({super.key, required this.icon, required this.label, required this.onTap});
  final DI icon;
  final String label;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: SizedBox(
          width: 44,
          height: 44,
          child: Center(
            child: SizedBox(width: 28, height: 28, child: CeramicSurface(radius: 14, smooth: false, child: Center(child: DIcon(icon, size: 14, color: c.text, stroke: 2.4)))),
          ),
        ),
      ),
    );
  }
}

class _ExportDialog extends StatelessWidget {
  const _ExportDialog({required this.progress, required this.total, required this.onCancel});
  final ValueNotifier<double> progress;
  final int total;
  final VoidCallback onCancel;
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return PopScope(
      canPop: false,
      child: Dialog(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: CeramicSurface(
            radius: MatRadii.dialog,
            padding: const EdgeInsets.fromLTRB(Sp.xl, Sp.xl, Sp.xl, Sp.s),
            child: Semantics(
              namesRoute: true,
              label: '正在导出',
              child: ValueListenableBuilder<double>(
                  valueListenable: progress,
                  builder: (_, v, _) => Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text('正在导出', style: T.title(c.text)),
                        const SizedBox(height: 16),
                        DProgress(v, height: 6),
                        const SizedBox(height: 8),
                        Semantics(liveRegion: true, child: Text('已导出 ${(v * total).round()} / $total 张', style: T.small(c.text2, tabular: true))),
                        const SizedBox(height: 4),
                        Align(alignment: Alignment.centerRight, child: TextAction('取消', onPressed: onCancel)),
                      ])),
            ),
          ),
        ),
      ),
    );
  }
}
