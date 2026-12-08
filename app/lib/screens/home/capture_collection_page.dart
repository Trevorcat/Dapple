import 'package:flutter/material.dart';
import '../../services/detection.dart';
import '../../services/tool_models.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/material/ceramic.dart';
import '../../widgets/material/ceramic_dialogs.dart';
import '../../widgets/material/paper.dart';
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
    return Semantics(label: '${group.title}，打开集合', button: true, child: GestureDetector(
      key: ValueKey('collection-cover-${group.key}'),
      behavior: HitTestBehavior.opaque,
      onTap: () => openCaptureCollection(context, app, group),
      onLongPress: () { app.enterSelect(); app.selectAll(group.photoIds.map(app.photoById).nonNulls.toList()); },
      child: ClipRRect(borderRadius: BorderRadius.circular(MatRadii.thumb), child: Stack(fit: StackFit.expand, children: [
        PhotoArt(photo, cacheWidth: 400),
        // what the group is: a line of information on the photo, so paper (no controls on it)
        Positioned(left: 4, right: 4, bottom: 4, child: PaperSurface(
          radius: MatRadii.paperToast,
          texture: false,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          // the name may ellipsize; the count is a unit on its own line, never split between the number and 张
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(group.collectionLabel, maxLines: 1, overflow: TextOverflow.ellipsis, style: T.small(context.c.paperText)),
            Text(group.countLabel.replaceAll(' ', ' '), maxLines: 1, overflow: TextOverflow.ellipsis, style: T.small(context.c.paperText)),
          ]),
        )),
      ])),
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
      body: Column(children: [
        StagePageBar('${current.collectionLabel} · ${current.countLabel}'),
        Expanded(child: GridView.builder(
        padding: const EdgeInsets.all(16),
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 180, crossAxisSpacing: 4, mainAxisSpacing: 4),
        itemCount: photos.length,
        itemBuilder: (context, i) => PhotoTile(app: app, photo: photos[i], viewerIds: ids),
      )),
      ]),
      // the actions of the group on a ceramic bar, inset from the screen edges
      bottomNavigationBar: SafeArea(child: Padding(padding: const EdgeInsets.fromLTRB(8, 0, 8, 8), child: CeramicSurface(radius: MatRadii.card, padding: const EdgeInsets.all(Sp.xs), child: Wrap(
        alignment: WrapAlignment.spaceEvenly,
        children: [
          if (current.isFocus) TextAction('景深合成', key: const ValueKey('collection-focus'), onPressed: photos.length < 2 || !app.engine.available ? null : () {
            openMergeTool(context, app, app.draftForGroup(current));
          }),
          TextAction('选择整组', key: const ValueKey('collection-select'), onPressed: photos.isEmpty ? null : () {
            app.enterSelect(); app.selectAll(photos); Navigator.of(context).pop();
          }),
          TextAction('整组合成…', key: const ValueKey('collection-compose'), onPressed: photos.length < 2 || !app.engine.available ? null : () {
            showCeramicSheet<void>(context: context,
              builder: (sheet) => ComposeSheet(count: photos.length, onPick: (kind) {
                Navigator.of(sheet).pop();
                final tool = kind == 'hdr' ? ToolKind.hdr : kind == 'focus' ? ToolKind.focus : ToolKind.pano;
                openMergeTool(context, app, app.draftForPhotos(tool, photos));
              }));
          }),
          TextAction('取消集合', key: const ValueKey('collection-ungroup'), onPressed: () async {
            await app.ungroupCollection(group);
            if (context.mounted) Navigator.of(context).pop();
          }),
        ],
      )))),
    );
  });
}
