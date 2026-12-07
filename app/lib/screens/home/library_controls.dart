import 'package:flutter/material.dart';

import '../../models.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../photo_actions.dart';

Future<bool> confirmPhotoTrash(
  BuildContext context,
  AppState app,
  List<Photo> photos, {
  bool allowPermanent = false,
}) async {
  final rows = List<Photo>.of(photos);
  if (rows.isEmpty) return false;
  final notice = [
    if (rows.any((ph) => ph.uri != null)) '相册原片移到系统相册的「最近删除」，保留 30 天。',
    if (rows.any((ph) => ph.uri == null)) '导入的照片移到 Dapple 的「最近删除」，保留 30 天。',
    if (rows.any((ph) => ph.pairedJpeg != null)) 'RAW 和同名 JPEG 会一起移动。',
  ].join('\n');
  var permanent = false;
  final ok = await showModalBottomSheet<bool>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('删除 ${rows.length} 张照片？', style: T.title(ctx.c.text)),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(notice),
            ),
            FilledButton(
              key: const ValueKey('confirm-trash'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除'),
            ),
            if (allowPermanent)
              TextButton(
                key: const ValueKey('trash-permanent'),
                onPressed: () {
                  permanent = true;
                  Navigator.pop(ctx, false);
                },
                child: const Text('彻底删除…（不进入最近删除）'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
          ],
        ),
      ),
    ),
  );
  if (permanent && context.mounted) {
    await showPhotoDeleteDialog(context, app, [for (final ph in rows) ph.id]);
    return false;
  }
  return ok == true && await app.trashPhotos(rows);
}

class LibraryFilters extends StatelessWidget {
  const LibraryFilters(this.app, {super.key});
  final AppState app;

  Future<void> _camera(BuildContext context) async {
    final cameras =
        app.allPhotos
            .map((ph) => ph.camera)
            .whereType<String>()
            .where((s) => s.isNotEmpty)
            .toSet()
            .toList()
          ..sort();
    final chosen = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final c in ['', ...cameras])
              ListTile(
                title: Text(c.isEmpty ? '全部相机' : c),
                selected: (app.cameraFilter ?? '') == c,
                onTap: () => Navigator.pop(ctx, c),
              ),
          ],
        ),
      ),
    );
    if (chosen != null) app.selectCamera(chosen.isEmpty ? null : chosen);
  }

  @override
  Widget build(BuildContext context) {
    final photos = app.photos;
    final counts = <LibraryFilter, int>{};
    for (final ph in photos) {
      if (app.cameraFilter != null && ph.camera != app.cameraFilter) continue;
      for (final f in LibraryFilter.values) {
        if (f.matches(ph)) counts[f] = (counts[f] ?? 0) + 1;
      }
    }
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: Sp.l),
      child: Row(
        spacing: Sp.s,
        children: [
          FilterChip32(
            '全部 ${photos.length}',
            selected: !app.filtered,
            onTap: () => app.selectFilter(null),
          ),
          for (final f in LibraryFilter.values)
            FilterChip32(
              '${f.label} ${counts[f] ?? 0}',
              key: ValueKey('filter-${f.name}'),
              selected: app.filters.contains(f),
              onTap: () => app.selectFilter(f),
            ),
          FilterChip32(
            app.cameraFilter ?? '相机',
            selected: app.cameraFilter != null,
            onTap: () => _camera(context),
          ),
        ],
      ),
    );
  }
}

class RecentlyDeletedPage extends StatelessWidget {
  const RecentlyDeletedPage(this.app, {super.key});
  final AppState app;
  Future<void> _permanent(BuildContext context, Photo ph) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('永久删除这张照片？'),
        content: Text('「${ph.name}」删除后无法恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('永久删除'),
          ),
        ],
      ),
    );
    if (ok == true) app.permanentlyDelete(ph);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('最近删除')),
    body: ListenableBuilder(
      listenable: app,
      builder: (ctx, _) {
        final photos = app.recentlyDeleted;
        if (photos.isEmpty) return const Center(child: Text('最近删除为空'));
        return ListView.builder(
          itemCount: photos.length,
          itemBuilder: (context, i) {
            final ph = photos[i];
            return ListTile(
              title: Text(ph.name),
              subtitle: Text(
                ph.pairedJpeg == null ? '保留 30 天' : 'RAW 和同名 JPEG · 保留 30 天',
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton(
                    onPressed: () => app.restorePhotos([ph]),
                    child: const Text('恢复'),
                  ),
                  IconButton(
                    tooltip: '永久删除',
                    onPressed: () => _permanent(context, ph),
                    icon: const Icon(Icons.delete_outline),
                  ),
                ],
              ),
            );
          },
        );
      },
    ),
  );
}
