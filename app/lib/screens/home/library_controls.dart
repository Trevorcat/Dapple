import 'package:flutter/material.dart';

import '../../models.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/icons.dart';
import '../../widgets/material/ceramic.dart';
import '../../widgets/material/ceramic_dialogs.dart';
import '../../widgets/material/paper.dart';

// Delete is "move to 最近删除 + undo toast", with no confirmation (C2): the selection bar and the editor call `AppState.trashPhotos`
// directly. Only the permanent deletion below asks, because it cannot be undone.

/// The filter row (C6): the five resident chips (全部, 收藏, 已编辑, RAW, 相机), then the other filters that are on, then "更多筛选", which
/// opens the sheet with all the rest. A filter that is on is always visible on the row.
class LibraryFilters extends StatelessWidget {
  const LibraryFilters(this.app, {super.key});
  final AppState app;

  Map<LibraryFilter, int> _counts() {
    final counts = <LibraryFilter, int>{};
    for (final ph in app.photos) {
      if (app.cameraFilter != null && ph.camera != app.cameraFilter) continue;
      for (final f in LibraryFilter.values) {
        if (f.matches(ph)) counts[f] = (counts[f] ?? 0) + 1;
      }
    }
    return counts;
  }

  List<String> _cameras() => app.allPhotos.map((ph) => ph.camera).whereType<String>().where((s) => s.isNotEmpty).toSet().toList()..sort();

  Future<void> _camera(BuildContext context) async {
    final cameras = _cameras();
    final chosen = await showCeramicSheet<String>(
      context: context,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.only(bottom: Sp.s),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Padding(padding: const EdgeInsets.fromLTRB(Sp.l, Sp.s, Sp.l, Sp.s), child: Text('相机', style: T.title(ctx.c.text))),
          for (final c in ['', ...cameras])
            CeramicSheetRow(title: c.isEmpty ? '全部相机' : c, selected: (app.cameraFilter ?? '') == c, onTap: () => Navigator.pop(ctx, c)),
        ]),
      ),
    );
    if (chosen != null) app.selectCamera(chosen.isEmpty ? null : chosen);
  }

  Future<void> _more(BuildContext context, List<_RowChip> hidden) => showCeramicSheet<void>(
        context: context,
        builder: (ctx) => _MoreFilters(
          app: app,
          hidden: hidden,
          onCamera: () {
            Navigator.of(ctx).pop();
            _camera(context);
          },
        ),
      );

  /// The width a chip takes (padding 14 + 14, the check 16 + 6 when on, the label at the system text size); measured, so the row can
  /// show whole chips only.
  static double _chipW(BuildContext context, String label, bool on) {
    final tp = TextPainter(
      text: TextSpan(text: label, style: T.small(Colors.black, w: FontWeight.w500)),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    return tp.width + 28 + (on ? 22 : 0) + 2;
  }

  @override
  Widget build(BuildContext context) {
    final counts = _counts();
    // the candidates in order; as many as fit WHOLE stand on the row, the rest move to the head of the 更多筛选 sheet
    final all = <_RowChip>[
      _RowChip('filter-all', '全部 ${app.photos.length}', !app.filtered, () => app.selectFilter(null), null),
      for (final f in LibraryFilter.values)
        if (f.resident) _RowChip('filter-${f.name}', '${f.label} ${counts[f] ?? 0}', app.filters.contains(f), () => app.selectFilter(f), f),
      _RowChip('filter-camera', app.cameraFilter ?? '相机', app.cameraFilter != null, () => _camera(context), null, camera: true),
      for (final f in LibraryFilter.values)
        if (!f.resident && app.filters.contains(f)) _RowChip('filter-${f.name}', '${f.label} ${counts[f] ?? 0}', true, () => app.selectFilter(f), f),
    ];
    final big = MediaQuery.textScalerOf(context).scale(1) > 1.3;
    return LayoutBuilder(builder: (context, cons) {
      // 更多筛选 is pinned at the right end. Lay the chips out with its plain width reserved; if a hidden filter is on it turns on
      // (wider: the check and a count), so lay out again with that width
      int fit(double moreW) {
        var room = cons.maxWidth - 2 * Sp.l - moreW - Sp.s;
        var n = 0;
        for (final ch in all) {
          final w = _chipW(context, ch.label, ch.on) + (n == 0 ? 0 : Sp.s);
          if (w > room && n > 0) break;
          room -= w;
          n++;
        }
        return n;
      }

      var shown = fit(_chipW(context, big ? '更多' : '更多筛选', false));
      if (all.skip(shown).any((h) => h.on)) shown = fit(_chipW(context, big ? '更多 9' : '更多筛选 9', true));
      final hidden = all.sublist(shown);
      final hiddenOn = hidden.where((h) => h.on).length;
      final moreLabel = (big ? '更多' : '更多筛选') + (hiddenOn > 0 ? ' $hiddenOn' : '');
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: Sp.l),
        child: Row(key: const ValueKey('filter-row'), children: [
          for (var i = 0; i < shown; i++) ...[
            if (i > 0) const SizedBox(width: Sp.s),
            FilterChip32(all[i].label, key: ValueKey(all[i].key), selected: all[i].on, onTap: all[i].onTap),
          ],
          const Spacer(),
          // at large text the word shrinks to 更多 (the screen reader still says 更多筛选); a hidden filter that is on shows here
          Semantics(
            label: hiddenOn > 0 ? '更多筛选，已开 $hiddenOn 项' : '更多筛选',
            button: true,
            excludeSemantics: true,
            onTap: () => _more(context, hidden),
            child: FilterChip32(moreLabel, key: const ValueKey('filter-more'), selected: hiddenOn > 0, onTap: () => _more(context, hidden)),
          ),
        ]),
      );
    });
  }
}

/// One candidate chip of the row: what it says, whether it is on, what a tap does, the filter behind it (null for 全部 and 相机).
class _RowChip {
  const _RowChip(this.key, this.label, this.on, this.onTap, this.filter, {this.camera = false});
  final String key, label;
  final bool on, camera;
  final VoidCallback onTap;
  final LibraryFilter? filter;
}

/// The body of the "更多筛选" sheet: the filters that have no chip of their own, with their counts. Toggling applies at once (the grid
/// behind shows it); "完成" closes, "清除筛选" clears every filter.
class _MoreFilters extends StatelessWidget {
  const _MoreFilters({required this.app, required this.hidden, required this.onCamera});
  final AppState app;

  /// The row chips that did not fit whole: they head the sheet, in the row's order.
  final List<_RowChip> hidden;
  final VoidCallback onCamera;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final counts = <LibraryFilter, int>{};
        for (final ph in app.photos) {
          if (app.cameraFilter != null && ph.camera != app.cameraFilter) continue;
          for (final f in LibraryFilter.values) {
            if (f.matches(ph)) counts[f] = (counts[f] ?? 0) + 1;
          }
        }
        return Padding(
          padding: const EdgeInsets.fromLTRB(Sp.l, Sp.s, Sp.l, Sp.l),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              Expanded(child: Text('更多筛选', style: T.title(c.text))),
              if (app.filtered) TextAction('清除筛选', key: const ValueKey('filter-clear'), onPressed: () => app.selectFilter(null)),
            ]),
            const SizedBox(height: Sp.s),
            Wrap(spacing: Sp.s, runSpacing: 0, children: [
              for (final h in hidden)
                if (h.filter != null || h.camera)
                  IntrinsicWidth(child: FilterChip32(h.label, key: ValueKey('more-${h.camera ? 'camera' : h.filter!.name}'), selected: h.on, onTap: h.camera ? onCamera : h.onTap)),
              for (final f in LibraryFilter.values)
                if (!f.resident && !hidden.any((h) => h.filter == f))
                  IntrinsicWidth(child: FilterChip32('${f.label} ${counts[f] ?? 0}', key: ValueKey('more-${f.name}'), selected: app.filters.contains(f), onTap: () => app.selectFilter(f))),
            ]),
            if (app.selectMode)
              Padding(padding: const EdgeInsets.only(top: Sp.s), child: Text('改变筛选时，被筛掉的已选照片会从选择里去掉。', style: T.small(c.text2))),
            const SizedBox(height: Sp.m),
            PrimaryButton('完成', onPressed: () => Navigator.of(context).pop()),
          ]),
        );
      },
    );
  }
}

/// The permanent-deletion question, the only deletion that asks (C2). Used by 最近删除; the editor menu has its own dialog that also
/// offers the original files.
Future<bool> confirmPermanentDelete(BuildContext context, Photo ph) async {
  final ok = await showCeramicDialog<bool>(
    context: context,
    title: '永久删除这张照片？',
    message: '「${ph.name}」删除后无法恢复。',
    actions: (ctx) => [
      TextAction('取消', onPressed: () => Navigator.pop(ctx, false)),
      TextAction('永久删除', key: const ValueKey('confirm-permanent'), color: ctx.c.danger, onPressed: () => Navigator.pop(ctx, true)),
    ],
  );
  return ok == true;
}

/// 最近删除: what was deleted through Dapple, newest first. Copies Dapple holds are restored here; an original in the system album is
/// listed too (C4), labelled so, and its 恢复 asks the system (which shows its own confirmation); permanent deletion of those is left to the
/// system album.
class RecentlyDeletedPage extends StatelessWidget {
  const RecentlyDeletedPage(this.app, {super.key});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Scaffold(
      backgroundColor: c.bg,
      body: ListenableBuilder(
        listenable: app,
        builder: (ctx, _) {
          final photos = app.recentlyDeleted;
          return Column(children: [
            const StagePageBar('最近删除'),
            Expanded(
              child: photos.isEmpty
                  ? Center(child: Text('最近删除为空', key: const ValueKey('trash-empty'), style: T.body17(c.text2)))
                  : ListView.builder(
                      padding: EdgeInsets.fromLTRB(Sp.l, 0, Sp.l, Sp.xl + MediaQuery.paddingOf(context).bottom),
                      itemCount: photos.length + 1,
                      itemBuilder: (context, i) {
                        if (i == 0) {
                          return const Padding(padding: EdgeInsets.only(bottom: Sp.m), child: _TrashNote());
                        }
                        return Padding(padding: const EdgeInsets.only(bottom: Sp.s), child: _TrashRow(app: app, photo: photos[i - 1]));
                      },
                    ),
            ),
          ]);
        },
      ),
    );
  }
}

class _TrashNote extends StatelessWidget {
  const _TrashNote();

  @override
  Widget build(BuildContext context) => PaperSurface(
        padding: const EdgeInsets.symmetric(horizontal: Sp.l, vertical: Sp.m),
        child: Text('删除的照片保留 30 天。相册里的原片在系统相册的「最近删除」里，恢复要经过系统确认。', style: T.small(context.c.paperText)),
      );
}

class _TrashRow extends StatelessWidget {
  const _TrashRow({required this.app, required this.photo});
  final AppState app;
  final Photo photo;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final album = app.isAlbumOriginal(photo);
    final sub = album ? '相册原片，在系统相册恢复' : (photo.pairedJpeg == null ? '保留 30 天' : 'RAW 和同名 JPEG · 保留 30 天');
    return CeramicSurface(
      key: ValueKey('trash-${photo.id}'),
      radius: MatRadii.panelInner,
      padding: const EdgeInsets.fromLTRB(Sp.l, Sp.s, Sp.s, Sp.s),
      child: Row(children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: Sp.xs),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(photo.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: T.body17(c.text)),
              Text(sub, key: ValueKey('trash-sub-${photo.id}'), style: T.small(c.text2)),
            ]),
          ),
        ),
        ActionChip32('恢复', key: ValueKey('restore-${photo.id}'), onPressed: () => app.restorePhotos([photo])),
        if (!album)
          DIconButton(DI.trash, key: ValueKey('purge-${photo.id}'), label: '永久删除', color: c.danger, onPressed: () async {
            if (await confirmPermanentDelete(context, photo)) app.permanentlyDelete(photo);
          }),
      ]),
    );
  }
}
