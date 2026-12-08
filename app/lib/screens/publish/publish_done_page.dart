import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../model/catalog.dart';
import '../../services/share_service.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/export_size.dart';
import '../../widgets/icons.dart';
import '../../widgets/material/paper.dart';

enum DoneResult { finish, next, again }

/// Honest result screen (requirements 4.11.4): every step appears only once it is done.
class PublishDonePage extends StatefulWidget {
  const PublishDonePage({
    super.key,
    required this.app,
    required this.preset,
    required this.count,
    this.skipped = 0,
    required this.ratio,
    required this.size,
    required this.fallback,
    this.nextBatch,
  });
  final AppState app;
  final Preset preset;
  final int count;

  /// Photos left out because they did not export (the user chose to go on without them).
  final int skipped;
  final String ratio;
  final int size;

  /// true = saved to the gallery (the target app has not been opened yet).
  final bool fallback;

  /// 1-based number of the next post when the selection was split.
  final int? nextBatch;

  @override
  State<PublishDonePage> createState() => _PublishDonePageState();
}

class _PublishDonePageState extends State<PublishDonePage> {
  bool _opened = false;

  String get _appName => widget.preset.app ?? '其他 App';

  Future<void> _open() async {
    final pkg = widget.preset.package;
    if (pkg == null) return;
    final ok = await ShareService.instance.openApp(pkg);
    if (!mounted) return;
    if (ok) {
      setState(() => _opened = true);
      widget.app.showToast('已打开$_appName');
    } else {
      widget.app.showToast('没能打开$_appName');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final mq = MediaQuery.of(context);
    final footer = math.max(math.max(mq.padding.bottom, mq.systemGestureInsets.bottom), 16.0);
    final title = widget.fallback ? '已存入相册' : '已交给$_appName';
    final ratio = widget.ratio == 'orig' ? '原比例' : widget.ratio;
    final steps = <String>[
      '已导出 ${widget.count} 张 · $ratio · ${exportSizeName(widget.size)}',
      if (widget.fallback) '已存入相册「Dapple」' else '已交给$_appName',
      if (_opened) '已打开$_appName',
    ];
    final showOpen = widget.fallback && !_opened && widget.preset.package != null;
    final buttons = <Widget>[
      if (showOpen) SecondaryButton('打开$_appName', soft: true, onPressed: _open, key: const ValueKey('done-open')),
      if (widget.nextBatch != null)
        PrimaryButton('继续第 ${widget.nextBatch} 篇', key: const ValueKey('done-next'), onPressed: () => Navigator.of(context).pop(DoneResult.next)),
      SecondaryButton('再发到其他平台', key: const ValueKey('done-again'), onPressed: () => Navigator.of(context).pop(DoneResult.again)),
      widget.nextBatch == null
          ? PrimaryButton('完成', key: const ValueKey('done-finish'), onPressed: () => Navigator.of(context).pop(DoneResult.finish))
          : SecondaryButton('完成', key: const ValueKey('done-finish'), onPressed: () => Navigator.of(context).pop(DoneResult.finish)),
    ];
    // What 完成 means, said where it is pressed: it closes this flow, nothing is deleted, and "交给" is not "发布".
    final meaning = widget.fallback
        ? '完成只是回到照片页。存入相册的照片不会被删除；要不要发出去，在$_appName里决定，Dapple 看不到。'
        : '完成只是回到照片页。导出的文件不会被删除；“已交给”指已交给系统分享面板，Dapple 看不到你在里面是否真的发出。';
    return Scaffold(
      backgroundColor: c.bg,
      body: Stack(children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              // small windows: the page scrolls instead of overflowing; with room the spacers still centre the content
              child: LayoutBuilder(builder: (context, box) => SingleChildScrollView(
                  padding: EdgeInsets.only(top: mq.padding.top + 24, bottom: footer),
                  child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: math.max(0.0, box.maxHeight - (mq.padding.top + 24) - footer)),
                child: IntrinsicHeight(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                const Spacer(),
                Semantics(header: true, child: Text(title, key: const ValueKey('done-title'), style: T.h1(c.text))),
                const SizedBox(height: 20),
                PaperSurface(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    for (final s in steps)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          DIcon(DI.check, size: 18, color: c.paperText, stroke: 2.4),
                          const SizedBox(width: 12),
                          Expanded(child: Text(s, style: T.bodyL(c.paperText))),
                        ]),
                      ),
                    if (widget.skipped > 0)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Row(key: const ValueKey('done-skipped'), crossAxisAlignment: CrossAxisAlignment.start, children: [
                          DIcon(DI.warn, size: 18, color: c.warn),
                          const SizedBox(width: 12),
                          Expanded(child: Text('有 ${widget.skipped} 张没导出成功，这次没有发出', style: T.bodyL(c.paperText))),
                        ]),
                      ),
                    Text(meaning, key: const ValueKey('done-meaning'), style: T.smallL(c.paperText)),
                  ]),
                ),
                const Spacer(),
                for (var i = 0; i < buttons.length; i++) ...[if (i > 0) const SizedBox(height: 12), buttons[i]],
              ]))))),
            ),
          ),
        ),
        ToastLayer(app: widget.app, bottom: footer + buttons.length * 52 + buttons.length * 12 + 12),
      ]),
    );
  }
}
