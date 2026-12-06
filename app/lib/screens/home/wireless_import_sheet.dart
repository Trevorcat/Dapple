import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models.dart';
import '../../services/ftp_ingest.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../library/ftp_password_dialog.dart';
import 'sony_setup_page.dart';

/// Receives camera-initiated FTP uploads; it does not browse or pull a camera card.
Future<void> openWirelessImport(BuildContext context, AppState app) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      backgroundColor: context.c.surface,
      constraints: const BoxConstraints(maxWidth: 640),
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
                TextButton(
                  onPressed: () => copy(value),
                  child: Text('复制$label'),
                ),
                ?action,
              ],
            ),
          ],
        ),
      );
      return ConstrainedBox(
        key: const ValueKey('wireless-import-sheet'),
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * .86,
        ),
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            20,
            0,
            20,
            24 + MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('从相机无线导入', style: T.body17(c.text, w: FontWeight.w600)),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const ValueKey('wireless-sony-setup'),
                icon: const Icon(Icons.camera_alt_outlined),
                label: const Text('Sony α7R V 自动连接与取景'),
                onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                  builder: (_) => SonySetupPage(connection: app.sony))),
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
                FilledButton(
                  key: const ValueKey('wireless-start'),
                  onPressed: starting ? null : start,
                  child: Text(starting ? '正在开启…' : '开始接收'),
                ),
              if (app.ftpError != null)
                Text('无线接收出现问题，请检查网络和端口后重试。', style: T.bodyL(c.danger)),
              const Divider(height: 24),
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
              TextButton(
                key: const ValueKey('wireless-refresh'),
                onPressed: refresh,
                child: const Text('刷新地址与状态'),
              ),
              field('端口', '${app.settings.ftpPort}'),
              field('用户名', app.settings.ftpUser),
              field(
                '密码',
                app.settings.ftpPass,
                action: TextButton(
                  key: const ValueKey('wireless-password'),
                  onPressed: () => editFtpPassword(context, app),
                  child: const Text('修改密码'),
                ),
              ),
              const Divider(height: 24),
              Text(
                'Sony：批量补传未传照片',
                style: T.body17(c.text, w: FontWeight.w600),
              ),
              Column(
                key: const ValueKey('wireless-sony-steps'),
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '1. 在相机中配置上面的 FTP 地址和账号，并将“网络 → FTP传输 → FTP传输功能 → FTP功能”设为“开”。',
                    style: T.bodyL(c.text),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '2. 打开“网络 → FTP传输 → FTP传输功能 → FTP传输”。双卡时，可先在“播放 → 播放目标 → 多个媒体卡播放设置”选择插槽。',
                    style: T.bodyL(c.text),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '3. “目标组”选所需日期、文件夹或媒体；“静态影像/动态影像”选“仅静态影像”；“传输状态”选“仅未传输”，再按“确定”确认传输。菜单选项随机型和固件变化。',
                    style: T.bodyL(c.text),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '“仅未传输”使用相机自己的传输标记，也包括传输失败的照片；它不是 Dapple 中尚未导入的照片列表。',
                    style: T.bodyL(c.text2),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                'Dapple 不支持远程浏览或拉取相机列表。请在相机端选择并发送；相机存储卡中的照片不会被删除。',
                style: T.bodyL(c.text2),
              ),
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('完成'),
              ),
            ],
          ),
        ),
      );
    },
  );
}
