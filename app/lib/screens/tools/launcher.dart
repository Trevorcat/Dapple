import 'package:flutter/material.dart';

import '../../services/live_bridge.dart';
import '../../theme/tokens.dart';
import '../../widgets/icons.dart';
import '../../services/tool_models.dart';
import '../../state/app_state.dart';
import 'live_tool_page.dart';
import 'merge_tool_page.dart';

/// Opens the HDR / panorama tool with a prepared draft (detected set, multi-select, or a failed job's draft).
Future<void> openMergeTool(BuildContext context, AppState app, MergeDraft draft) {
  return Navigator.of(context).push<void>(MaterialPageRoute(
    fullscreenDialog: true,
    builder: (_) => MergeToolPage(app: app, draft: draft),
  ));
}

/// Opens the video -> Motion Photo tool ([video] preselected, else the picker is offered).
Future<void> openLiveTool(BuildContext context, AppState app, {VideoItem? video}) {
  return Navigator.of(context).push<void>(MaterialPageRoute(
    fullscreenDialog: true,
    builder: (_) => LiveToolPage(app: app, video: video),
  ));
}

/// Multi-select -> 合成 (requirements 4.10): HDR or panorama with the selected photos, oldest first.
Future<void> openComposeFromSelection(BuildContext context, AppState app, ToolKind kind) {
  final draft = app.draftForPhotos(kind, app.selectedPhotos);
  return openMergeTool(context, app, draft);
}

/// "查看" on a failed background job: reopen the tool with the same selection and parameters.
void reopenToolForJob(AppState app, ToolJob job) {
  final nav = app.navigatorKey.currentState;
  if (nav == null) return;
  if (job.draft != null) {
    nav.push<void>(MaterialPageRoute(fullscreenDialog: true, builder: (_) => MergeToolPage(app: app, draft: job.draft!)));
  } else if (job.live != null) {
    nav.push<void>(MaterialPageRoute(fullscreenDialog: true, builder: (_) => LiveToolPage(app: app, video: job.live!.video)));
  }
}

class ComposeSheet extends StatelessWidget {
  const ComposeSheet({super.key, required this.count, required this.onPick});
  final int count;
  final ValueChanged<String> onPick;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final bottom = MediaQuery.paddingOf(context).bottom;
    Widget row(String t, String sub, String id) => InkWell(
          onTap: () => onPick(id),
          child: Container(
            constraints: const BoxConstraints(minHeight: 56),
            padding: const EdgeInsets.symmetric(horizontal: Sp.l, vertical: 8),
            child: Row(children: [
              Expanded(
                child: Column(mainAxisSize: MainAxisSize.min, mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(t, style: T.body17(c.text)),
                  Text(sub, style: T.smallL(c.text2)),
                ]),
              ),
              DIcon(DI.forward, size: 18, color: c.text2),
            ]),
          ),
        );
    return SingleChildScrollView(child: Padding(
      padding: EdgeInsets.fromLTRB(0, 0, 0, bottom + Sp.s),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
            padding: const EdgeInsets.symmetric(horizontal: Sp.l),
            child: Text('合成 $count 张', style: T.body17(c.text, w: FontWeight.w500))),
        const SizedBox(height: Sp.s),
        row('HDR 合成', '包围曝光', 'hdr'),
        row('全景拼接', '连续拍摄', 'pano'),
        row('景深合成', '同一场景，不同对焦位置', 'focus'),
      ]),
    ));
  }
}
