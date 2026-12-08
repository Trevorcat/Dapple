import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../camera/session/camera_state.dart';
import '../../models.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../library/ftp_password_dialog.dart';
import 'camera_flow.dart';
import '../../widgets/controls.dart';
import '../../widgets/material/ceramic_dialogs.dart';
import '../../widgets/material/paper.dart';

/// Receives camera-initiated FTP uploads; it does not browse or pull a camera card.
Future<void> openWirelessImport(BuildContext context, AppState app) =>
    showCeramicSheet<void>(
      context: context,
      builder: (_) => _WirelessImportSheet(app: app),
    );

class _WirelessImportSheet extends StatefulWidget {
  const _WirelessImportSheet({required this.app});
  final AppState app;
  @override
  State<_WirelessImportSheet> createState() => _WirelessImportSheetState();
}

class _WirelessImportSheetState extends State<_WirelessImportSheet>
    with WidgetsBindingObserver {
  late final int receivedAtOpen = widget.app.ftpReceived;
  Timer? timer;
  bool starting = false;
  bool refreshing = false;
  AppState get app => widget.app;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (!app.isDemo) {
      unawaited(app.initFtp());
      timer = Timer.periodic(const Duration(seconds: 3), (_) => refresh());
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(refresh());
  }

  Future<void> refresh() async {
    if (refreshing || app.isDemo) return;
    refreshing = true;
    try {
      await app.refreshFtpStatus();
    } finally {
      refreshing = false;
    }
  }

  Future<void> start() async {
    if (starting) return;
    setState(() => starting = true);
    try {
      await app.setFtpEnabled(true);
    } catch (_) {
      app.showToast('无线接收未能启动，请重试');
    } finally {
      if (mounted) setState(() => starting = false);
    }
  }

  Future<void> copy(String value) async {
    try {
      await Clipboard.setData(ClipboardData(text: value));
      app.showToast('已复制');
    } catch (_) {
      app.showToast('复制未完成，请重试');
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: app,
    builder: (context, _) {
      final c = context.c;
      final received = (app.ftpReceived - receivedAtOpen).clamp(
        0,
        app.ftpReceived,
      );
      final incoming = app.photos
          .where(
            (p) => p.id.startsWith('ftp:') && p.status == PhotoStatus.arriving,
          )
          .length;
      final addresses = app.ftpAddresses.where((a) => a.isUsable).toList();
      final preferred = preferredAddress(addresses);
      final status = !app.ftpRunning
          ? '尚未开始接收'
          : incoming > 0
          ? '正在接收 $incoming 张'
          : app.ftpAuthenticated > 0
          ? '相机已连接，等待发送'
          : '接收已开启，等待相机连接';
      // The paired camera's driver provides its own menu steps; without one
      // the wording stays brand-free.
      final guide = app.cameraOrNull?.state.details.importGuide;
      final steps = guide?.steps ??
          const ['在相机的 FTP 传输菜单中填写上面的地址和账号，并开启 FTP 功能。', '在相机上选择要发送的照片并开始传输；菜单选项随机型和固件变化。'];
      Widget field(String label, String value, {Widget? action}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: T.small(c.text2)),
            SelectableText(
              value.isEmpty ? '（空）' : value,
              style: T.body17(c.text),
            ),
            Wrap(
              spacing: 8,
              children: [
                TextAction('复制$label', onPressed: () => copy(value)),
                ?action,
              ],
            ),
          ],
        ),
      );
      return Padding(
        key: const ValueKey('wireless-import-sheet'),
        padding: EdgeInsets.fromLTRB(
          20,
          4,
          20,
          20 + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Semantics(header: true, child: Text('从相机无线导入', style: T.title(c.text))),
              const SizedBox(height: 8),
              SecondaryButton(
                '管理相机连接',
                key: const ValueKey('wireless-camera-setup'),
                onPressed: () => openCameraSetup(context, app),
              ),
              const SizedBox(height: 8),
              Text(
                status,
                key: const ValueKey('wireless-status'),
                style: T.bodyL(c.text),
              ),
              Text(
                '本次已接收 $received 张',
                key: const ValueKey('wireless-received'),
                style: T.bodyL(c.text2),
              ),
              if (!app.ftpRunning)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: PrimaryButton(starting ? '正在开启…' : '开始接收', key: const ValueKey('wireless-start'), onPressed: starting ? null : start),
                ),
              if (app.ftpError != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: PaperSurface(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    child: Text('无线接收出现问题，请检查网络和端口后重试。', style: T.bodyL(c.paperText)),
                  ),
                ),
              Container(height: 1, margin: const EdgeInsets.symmetric(vertical: 12), color: c.sep),
              Text(
                '相机的 FTP 服务器设置',
                style: T.body17(c.text, w: FontWeight.w600),
              ),
              Text(
                '手机和相机连接同一 Wi-Fi，或让相机连接手机热点。保持 Dapple 接收开启。',
                style: T.bodyL(c.text2),
              ),
              if (preferred == null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    '还没有可用地址，请先连接 Wi-Fi 或开启手机热点，再刷新。',
                    style: T.bodyL(c.text2),
                  ),
                )
              else ...[
                field('地址', preferred.ip),
                for (final address in addresses.where(
                  (a) => a.ip != preferred.ip,
                ))
                  field(
                    address.isHotspot ? '其他热点地址' : '其他 Wi-Fi 地址',
                    address.ip,
                  ),
              ],
              Align(alignment: Alignment.centerLeft, child: TextAction('刷新地址与状态', key: const ValueKey('wireless-refresh'), onPressed: refresh)),
              field('端口', '${app.settings.ftpPort}'),
              field('用户名', app.settings.ftpUser),
              field(
                '密码',
                app.settings.ftpPass,
                action: TextAction('修改密码', key: const ValueKey('wireless-password'), onPressed: () => editFtpPassword(context, app)),
              ),
              Container(height: 1, margin: const EdgeInsets.symmetric(vertical: 12), color: c.sep),
              Text(
                guide?.title ?? '批量补传未传照片',
                style: T.body17(c.text, w: FontWeight.w600),
              ),
              Column(
                key: const ValueKey('wireless-camera-steps'),
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < steps.length; i++) ...[
                    if (i > 0) const SizedBox(height: 8),
                    Text('${i + 1}. ${steps[i]}', style: T.bodyL(c.text)),
                  ],
                  if (guide?.note != null) ...[
                    const SizedBox(height: 8),
                    Text(guide!.note!, style: T.bodyL(c.text2)),
                  ],
                ],
              ),
              const SizedBox(height: 12),
              Text(
                'Dapple 不支持远程浏览或拉取相机列表。请在相机端选择并发送；相机存储卡中的照片不会被删除。',
                style: T.bodyL(c.text2),
              ),
              Align(alignment: Alignment.centerRight, child: TextAction('完成', bold: true, onPressed: () => Navigator.of(context).pop())),
            ],
        ),
      );
    },
  );
}
