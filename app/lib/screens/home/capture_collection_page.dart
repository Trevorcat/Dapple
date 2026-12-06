import 'package:flutter/material.dart';
import '../../services/detection.dart';
import '../../services/tool_models.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/photo_art.dart';
import '../tools/launcher.dart';
import 'photo_tile.dart';

Future<void> openCaptureCollection(BuildContext context, AppState app, DetectedGroup group) =>
    Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => CaptureCollectionPage(app: app, group: group)));

class CollectionCover extends StatelessWidget {
  const CollectionCover({super.key, required this.app, required this.group});
  final AppState app;
  final DetectedGroup group;
  @override
  Widget build(BuildContext context) {
    final photo = app.photoById(group.photoIds.first)!;
    return Semantics(label: '${group.title}，打开集合', button: true, child: InkWell(
      key: ValueKey('collection-cover-${group.key}'),
      onTap: () => openCaptureCollection(context, app, group),
      onLongPress: () { app.enterSelect(); app.selectAll(group.photoIds.map(app.photoById).nonNulls.toList()); },
      child: Stack(fit: StackFit.expand, children: [
        PhotoArt(photo, cacheWidth: 400),
        Positioned(left: 4, right: 4, bottom: 4, child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(color: context.c.surface, borderRadius: BorderRadius.circular(8)),
          child: Text('${group.collectionLabel} · ${group.countLabel}', maxLines: 2, overflow: TextOverflow.ellipsis, style: T.small(context.c.text)),
        )),
      ]),
    ));
  }
}

class CaptureCollectionPage extends StatelessWidget {
  const CaptureCollectionPage({super.key, required this.app, required this.group});
  final AppState app;
  final DetectedGroup group;
  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: app, builder: (context, _) {
    // Detection replaces growing collections; keep an already open page current.
    final current = app.captureCollections.where((candidate) => candidate.photoIds.any(group.photoIds.contains)).firstOrNull ?? group;
    final photos = current.photoIds.map(app.photoById).nonNulls.toList();
    final ids = photos.map((p) => p.id).toList();
    return Scaffold(
      backgroundColor: context.c.bg,
      appBar: AppBar(title: Text('${current.collectionLabel} · ${current.countLabel}')),
      body: GridView.builder(
        padding: const EdgeInsets.all(16),
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 180, crossAxisSpacing: 4, mainAxisSpacing: 4),
        itemCount: photos.length,
        itemBuilder: (context, i) => PhotoTile(app: app, photo: photos[i], viewerIds: ids),
      ),
      bottomNavigationBar: SafeArea(child: Padding(padding: const EdgeInsets.all(8), child: Wrap(
        alignment: WrapAlignment.spaceEvenly,
        children: [
          if (current.isFocus) TextButton(key: const ValueKey('collection-focus'), onPressed: photos.length < 2 || !app.engine.available ? null : () {
            openMergeTool(context, app, app.draftForGroup(current));
          }, child: const Text('景深合成')),
          TextButton(key: const ValueKey('collection-select'), onPressed: photos.isEmpty ? null : () {
            app.enterSelect(); app.selectAll(photos); Navigator.of(context).pop();
          }, child: const Text('选择整组')),
          TextButton(key: const ValueKey('collection-compose'), onPressed: photos.length < 2 || !app.engine.available ? null : () {
            showModalBottomSheet<void>(context: context, showDragHandle: true, isScrollControlled: true,
              builder: (sheet) => ComposeSheet(count: photos.length, onPick: (kind) {
                Navigator.of(sheet).pop();
                final tool = kind == 'hdr' ? ToolKind.hdr : kind == 'focus' ? ToolKind.focus : ToolKind.pano;
                openMergeTool(context, app, app.draftForPhotos(tool, photos));
              }));
          }, child: const Text('整组合成…')),
          TextButton(key: const ValueKey('collection-ungroup'), onPressed: () async {
            await app.ungroupCollection(group);
            if (context.mounted) Navigator.of(context).pop();
          }, child: const Text('取消集合')),
        ],
      ))),
    );
  });
}
