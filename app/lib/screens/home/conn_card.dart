import 'package:flutter/material.dart';

import '../../models.dart';
import '../../services/usb_ingest.dart';
import '../../state/app_state.dart';
import '../../camera/camera_session.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/icons.dart';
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
    if (!wired && !app.needsMediaPermission && cameraActionsAvailable(app)) {
      final sony = app.cameraOrNull;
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

  Widget _cameraCard(BuildContext context, CameraSession? sony) {
    final c = context.c;
    final network = sony?.networkConnected == true;
    final busy = sony?.connectionBusy == true;
    final failed = sony?.error != null;
    final title = sony?.selectedDevice?.name ?? '相机连接';
    final receive = !app.settings.ftpEnabled
        ? '自动收图已关闭'
        : app.ftpAuthenticated > 0 || sony?.ftpAuthenticated == true
        ? '照片接收已连接'
        : app.ftpRunning
        ? '等待相机传图'
        : '接收尚未启动';
    final view = switch (sony?.viewfinderPhase) {
      SonyViewfinderPhase.connecting => '正在连接取景',
      SonyViewfinderPhase.waitingForFrame => '等待画面',
      SonyViewfinderPhase.streaming => '取景中',
      SonyViewfinderPhase.failed => '取景未完成',
      _ => null,
    };
    final status = busy
        ? sony!.status
        : failed
        ? '连接未完成，请打开连接设置重试'
        : [
            network
                ? '相机已连接'
                : sony?.selectedDevice != null
                ? '相机待连接'
                : '连接后自动收图',
            if (sony?.selectedDevice != null || app.ftpRunning) receive,
            ?view,
          ].join(' · ');
    void act() {
      if (busy) return;
      if (network) {
        openCameraViewfinder(context, app);
      } else {
        connectCameraAndReceive(context, app);
      }
    }

    return Semantics(
      container: true,
      label: '$title，$status',
      child: Container(
        key: const ValueKey('conn-card'),
        margin: const EdgeInsets.symmetric(horizontal: Sp.l),
        constraints: const BoxConstraints(minHeight: 64),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: BorderRadius.circular(Rd.card),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            key: const ValueKey('conn-card-tap'),
            onTap: busy ? null : act,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(Sp.l, Sp.s, 0, Sp.s),
              child: Row(
                children: [
                  Padding(
                    padding: const EdgeInsets.only(right: Sp.m),
                    child: Dot(
                      busy
                          ? c.accent
                          : failed
                          ? c.warn
                          : network
                          ? c.okIcon
                          : Fx.disconnected,
                    ),
                  ),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: T.body17(c.text),
                        ),
                        Text(
                          status,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: T.small(
                            failed ? c.warn : c.text2,
                            tabular: true,
                          ),
                        ),
                        if (app.arrivingProgress != null && app.ftpRunning) ...[
                          const SizedBox(height: Sp.xs),
                          DProgress(app.arrivingProgress!),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: Sp.xs),
                  if (MediaQuery.textScalerOf(context).scale(1) > 1.4)
                    DIconButton(
                      network ? DI.viewfinder : DI.camera,
                      key: ValueKey(
                        network ? 'camera-liveview' : 'camera-connect',
                      ),
                      label: network ? '取景' : '连接相机',
                      onPressed: busy ? null : act,
                    )
                  else
                    ActionChip32(
                      network ? '取景' : '连接相机',
                      key: ValueKey(
                        network ? 'camera-liveview' : 'camera-connect',
                      ),
                      onPressed: busy ? null : act,
                    ),
                  DIconButton(
                    DI.more,
                    key: const ValueKey('camera-more'),
                    label: '管理相机',
                    onPressed: () => openCameraSetup(context, app),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
