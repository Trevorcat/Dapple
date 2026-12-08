import 'package:flutter/material.dart';

import '../../models.dart';
import '../../services/usb_ingest.dart';
import '../../state/app_state.dart';
import '../../camera/core/copy.dart';
import '../../camera/session/camera_session.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/icons.dart';
import '../../widgets/material/ceramic.dart';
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
      final session = app.cameraOrNull;
      if (session != null) {
        return ListenableBuilder(
          listenable: session,
          builder: (context, _) => _cameraCard(context, session),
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
      // a ceramic card (re-skin only; what the card does is unchanged)
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Sp.l),
        child: CeramicSurface(
        key: const ValueKey('conn-card'),
        radius: MatRadii.panelInner,
        child: ClipRRect(
        borderRadius: BorderRadius.circular(MatRadii.panelInner),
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
        ),
      ),
    );
  }

  /// One row: dot, name and state, one action, and the receive switch.
  Widget _cameraCard(BuildContext context, CameraSession? session) {
    final c = context.c;
    final state = session?.state;
    final d = state?.details ?? CameraDetails.empty;
    final brand = d.brand.isEmpty ? '相机' : d.brand;
    final title = d.cameraName ?? brand;
    final ready = state is CameraReady ? state : null;
    final busy = state is CameraPairing || state is CameraConnecting;
    final failed = state is CameraFailed ? state : null;
    final online = ready?.online == true;
    final big = MediaQuery.textScalerOf(context).scale(1) > 1.4;
    final status = busy
        ? '正在连接'
        : failed != null
        ? failed.message
        : ready != null
        ? (online ? (ready.receiving && big ? '已连接 · 自动收图' : '已连接') : '已配对 · 待连接')
        : '连接后自动收图';
    final liveView = d.capabilities.liveView;
    final action = busy
        ? null
        : failed != null
        ? '重试'
        : online && liveView
        ? '取景'
        : '连接';
    final actionKey = online && liveView && failed == null ? 'camera-liveview' : 'camera-connect';
    void act() {
      if (busy) return;
      if (online && liveView && failed == null) {
        openCameraViewfinder(context, app);
      } else {
        connectCameraAndReceive(context, app);
      }
    }

    return Semantics(
      container: true,
      label: '$title，$status',
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Sp.l),
        child: CeramicSurface(
        key: const ValueKey('conn-card'),
        radius: MatRadii.panelInner,
        padding: const EdgeInsets.fromLTRB(Sp.l, Sp.s, Sp.s, Sp.s),
        child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 64),
        child: Row(
          children: [
            Padding(
              padding: const EdgeInsets.only(right: Sp.m),
              child: Dot(busy ? c.accent : failed != null ? c.warn : online ? c.okIcon : Fx.disconnected),
            ),
            Expanded(
              child: GestureDetector(
                key: const ValueKey('conn-card-tap'),
                behavior: HitTestBehavior.opaque,
                onTap: () => openCameraSetup(context, app),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(spaced(title), maxLines: 1, overflow: TextOverflow.ellipsis, style: T.body17(c.text)),
                    Text(spaced(status), maxLines: 2, overflow: TextOverflow.ellipsis, style: T.small(failed != null ? c.warn : c.text2, tabular: true)),
                    if (online && app.arrivingProgress != null) ...[
                      const SizedBox(height: Sp.xs),
                      DProgress(app.arrivingProgress!),
                    ],
                  ],
                ),
              ),
            ),
            if (action != null)
              big
                  ? DIconButton(online && liveView ? DI.viewfinder : DI.camera, key: ValueKey(actionKey), label: action, onPressed: act)
                  : ActionChip32(action, key: ValueKey(actionKey), onPressed: act),
            // A state button, labelled (guidelines 10.5: switches live in settings rows). The sheet holds the same choice.
            if (ready != null && !big) ...[
              const SizedBox(width: Sp.s),
              FilterChip32(
                '自动收图',
                key: const ValueKey('camera-auto-receive-card'),
                selected: ready.receiving || d.automaticReceive,
                onTap: () => session!.setAutomaticReceive(!(ready.receiving || d.automaticReceive)),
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
