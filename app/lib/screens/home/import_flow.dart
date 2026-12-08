import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/icons.dart';
import '../../widgets/material/ceramic_dialogs.dart';
import '../../services/tool_models.dart';
import '../editor/editor_page.dart';
import '../tools/launcher.dart';
import 'wireless_import_sheet.dart';

export 'wireless_import_sheet.dart' show openWirelessImport;

bool _busy = false;

/// "从相册选…" / "从文件选…": system picker -> originals copied in -> developing in the list; exactly one pick opens the editor on it.
Future<void> importAndEdit(BuildContext context, AppState app, {String source = 'photos'}) async {
  if (_busy) return;
  _busy = true;
  try {
    final id = await app.importFromPicker(source: source);
    if (id != null && context.mounted) openEditor(context, app, id);
  } finally {
    _busy = false;
  }
}

/// Only Android has a second route (the document picker, for RAW types the photo picker does not list).
bool get canPickFiles => Platform.isAndroid;

/// Top-bar "+": the sources (album, files on Android) and, as the manual way in that does not depend on detection, the three tools
/// (HDR 合成 / 全景拼接 / 视频 → 动态照片; each offers the picker of all photos / videos inside). With nothing to choose from
/// (iOS today: one source, no tools) it goes straight to the album.
Future<void> importMenu(BuildContext context, AppState app) async {
  final merge = app.engine.available, live = app.videoLayer;
  final desktop = app.usesDesktopFiles;
  final wireless = Platform.isAndroid || Platform.isIOS || app.isDemo;
  if (!desktop && !canPickFiles && !merge && !live && !wireless) return importAndEdit(context, app);
  final source = await showCeramicSheet<String>(
    context: context,
    builder: (ctx) {
      final c = ctx.c;
      // one line per source, no explanation (audit F24): the system picker opens next, hence the "…"
      Widget row(String key, DI icon, String title, String v) => CeramicSheetRow(
            key: ValueKey(key),
            title: title,
            leading: DIcon(icon, size: 24, color: c.text2),
            onTap: () => Navigator.of(ctx).pop(v),
          );
      return Padding(
        padding: const EdgeInsets.only(top: Sp.xs),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (desktop) row('import-folder', DI.folder, '打开文件夹…', 'folder'),
          if (!desktop) row('import-photos', DI.photos, '从相册选…', 'photos'),
          if (desktop || canPickFiles) row('import-files', DI.folder, '从文件选…', 'files'),
          if (wireless) row('import-wireless', DI.camera, '从相机无线导入…', 'camera:wireless'),
          if (merge || live) Divider(height: Sp.l, indent: Sp.l, endIndent: Sp.l, color: c.sep),
          if (merge) row('tool-hdr', DI.hdr, 'HDR 合成…', 'tool:hdr'),
          if (merge) row('tool-pano', DI.pano, '全景拼接…', 'tool:pano'),
          if (merge) row('tool-focus', DI.auto, '景深合成…', 'tool:focus'),
          if (live) row('tool-live', DI.play, '视频 → 动态照片…', 'tool:live'),
          const SizedBox(height: Sp.s),
        ]),
      );
    },
  );
  if (source == null || !context.mounted) return;
  switch (source) {
    case 'camera:wireless':
      return openWirelessImport(context, app);
    case 'tool:hdr':
      return openMergeTool(context, app, MergeDraft(kind: ToolKind.hdr, sources: []));
    case 'tool:pano':
      return openMergeTool(context, app, MergeDraft(kind: ToolKind.pano, sources: []));
    case 'tool:focus':
      return openMergeTool(context, app, MergeDraft(kind: ToolKind.focus, sources: []));
    case 'tool:live':
      return openLiveTool(context, app);
    default:
      await importAndEdit(context, app, source: source);
  }
}
