import 'package:flutter/material.dart';

import '../../models.dart';
import '../../services/usb_ingest.dart';
import '../../state/app_state.dart';
import '../../state/sony_connection.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import 'usb_picker_page.dart';
import 'wireless_import_sheet.dart';
import 'camera_flow.dart';

/// Connection card (requirements 4.2.2): dot, title, status line, optional action, progress bar.
class ConnCard extends StatelessWidget {
  const ConnCard({super.key, required this.app, this.compact = false});
  final AppState app;

  /// Selection mode: one quiet line (dot and status), no progress bar, no action: the user is choosing photos, not managing the camera.
  final bool compact;

  /// A camera on the cable: the ready card opens the list of the card's photos; the other wired states ask again.
  void _act(BuildContext context) {
    if (app.usbCardActive &&
        app.usb.phase == UsbPhase.ready &&
        app.usb.importing) {
      app.usb.cancelImport();
    } else if (app.usbCardActive && app.usb.phase == UsbPhase.ready) {
      openUsbPicker(context, app);
    } else if (!app.usbCardActive && app.settings.ftpEnabled) {
      openWirelessImport(context, app);
    } else {
      app.connectAction();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final st = app.connState;
    final dot = switch (st) {
      ConnState.connected => c.okIcon,
      ConnState.interrupted => Fx.amber,
      ConnState.disconnected => Fx.disconnected,
      ConnState.idle => c.track,
    };
    final wired = app.usbCardActive;
    final prog = wired
        ? app.usb.cardProgress
        : (st == ConnState.connected ? app.arrivingProgress : null);
    final action = !wired && app.settings.ftpEnabled ? '接收照片' : app.connAction;
    if (compact) {
      return Padding(
        key: const ValueKey('conn-card-compact'),
        padding: const EdgeInsets.symmetric(horizontal: Sp.l, vertical: Sp.xs),
        child: Row(
          children: [
            Dot(dot, size: 8),
            const SizedBox(width: Sp.s),
            Expanded(
              child: Text(
                [
                  app.connTitle,
                  if (app.connLine.isNotEmpty) app.connLine,
                ].join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: T.small(c.text2, tabular: true),
              ),
            ),
          ],
        ),
      );
    }
    if (!wired && cameraActionsAvailable(app)) {
      final sony = app.sonyOrNull;
      if (sony != null) {
        return ListenableBuilder(
          listenable: sony,
          builder: (context, _) => _cameraCard(context, sony),
        );
      }
      return _cameraCard(context, null);
    }
    return Semantics(
      container: true,
      label: [
        app.connTitle,
        if (app.connLine.isNotEmpty) app.connLine,
      ].join('，'),
      child: Container(
        key: const ValueKey('conn-card'),
        margin: const EdgeInsets.symmetric(horizontal: Sp.l),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(Rd.card),
        ),
        clipBehavior: Clip.antiAlias,
        // the whole card does what its action chip does (the chip alone is a small target)
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            key: const ValueKey('conn-card-tap'),
            // stopping a transfer is the chip's alone: a tap anywhere on the card must not end it by accident
            onTap: action == null || (wired && app.usb.importing)
                ? null
                : () => _act(context),
            child: Container(
              constraints: const BoxConstraints(minHeight: 64),
              padding: const EdgeInsets.fromLTRB(Sp.l, Sp.m, Sp.s, Sp.m),
              child: Row(
                children: [
                  Padding(
                    padding: const EdgeInsets.only(right: Sp.m),
                    child: Dot(dot),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(app.connTitle, style: T.body17(c.text)),
                        if (app.connLine.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            app.connLine,
                            style: T.bodyL(
                              st == ConnState.interrupted ? c.warn : c.text2,
                              tabular: true,
                            ),
                          ),
                        ],
                        if (prog != null) ...[
                          const SizedBox(height: 8),
                          Padding(
                            padding: const EdgeInsets.only(right: Sp.s),
                            child: DProgress(prog),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (action != null)
                    KeyedSubtree(
                      key: const ValueKey('conn-action'),
                      child: ActionChip32(
                        action,
                        onPressed: () => _act(context),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _cameraCard(BuildContext context, SonyConnection? sony) {
    final c = context.c;
    final remembered = sony?.selectedDevice != null;
    final paired = sony?.paired == true;
    final authenticated =
        sony?.ftpAuthenticated == true || app.ftpAuthenticated > 0;
    final busy = sony?.busy == true;
    final failed = sony?.error != null;
    final paused = sony?.receiverPausedForViewfinder == true;
    final title = remembered ? sony!.selectedDevice!.name : '相机连接';
    final status = [
      if (busy)
        sony!.status
      else if (failed)
        '连接未完成，请打开连接设置重试'
      else if (paired)
        '已配对'
      else if (remembered)
        '相机待连接'
      else
        '添加相机后可无线接收与取景',
      if (!busy && !failed)
        if (paused)
          '照片接收已暂停'
        else if (authenticated)
          '照片接收已连接'
        else if (paired || app.ftpRunning)
          '待连接照片接收',
      sony?.cameraWifiInUse == true ? '相机直连网络正在使用' : '取景未运行',
    ].join(' · ');
    return Container(
      key: const ValueKey('conn-card'),
      margin: const EdgeInsets.symmetric(horizontal: Sp.l),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(Rd.card),
      ),
      clipBehavior: Clip.antiAlias,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: const ValueKey('conn-card-tap'),
          onTap: () => openCameraSetup(context, app),
          child: Padding(
            padding: const EdgeInsets.all(Sp.l),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 6, right: Sp.m),
                      child: Dot(
                        busy
                            ? c.accent
                            : failed
                            ? c.warn
                            : paired || authenticated
                            ? c.okIcon
                            : Fx.disconnected,
                      ),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(title, style: T.body17(c.text)),
                          const SizedBox(height: 4),
                          Text(status, style: T.bodyL(c.text2)),
                        ],
                      ),
                    ),
                    PopupMenuButton<String>(
                      key: const ValueKey('camera-more'),
                      tooltip: '其他连接方式',
                      icon: Icon(Icons.more_horiz, color: c.text2),
                      onSelected: (_) => openWirelessImport(context, app),
                      itemBuilder: (_) => [
                        const PopupMenuItem(
                          value: 'ftp',
                          child: Text('手动 FTP 接收设置'),
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: Sp.s),
                Wrap(
                  spacing: Sp.s,
                  runSpacing: Sp.xs,
                  children: [
                    FilledButton(
                      key: const ValueKey('camera-connect'),
                      style: FilledButton.styleFrom(
                        backgroundColor: c.accentSoft,
                        foregroundColor: c.accent,
                        minimumSize: const Size(0, 48),
                        textStyle: T.body(c.accent),
                      ),
                      onPressed: () => openCameraSetup(context, app),
                      child: Text(remembered ? '连接设置' : '连接相机'),
                    ),
                    OutlinedButton(
                      key: const ValueKey('camera-liveview'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: c.accent,
                        minimumSize: const Size(0, 48),
                        textStyle: T.body(c.accent),
                      ),
                      onPressed: busy
                          ? null
                          : () => openCameraViewfinder(context, app),
                      child: const Text('实时取景'),
                    ),
                  ],
                ),
                if (app.needsMediaPermission) ...[
                  Divider(color: c.sep),
                  Wrap(
                    spacing: Sp.s,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text('还不能读取照片', style: T.small(c.text2)),
                      TextButton(
                        key: const ValueKey('conn-action'),
                        onPressed: app.connectAction,
                        child: Text(app.connAction!),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
