import 'package:flutter/material.dart';

import '../../models.dart';
import '../../model/bases.dart';
import '../../platform/mac_services.dart';
import '../../platform/platform_services.dart';
import '../../state/app_state.dart';
import '../../camera/session/camera_state.dart';

class DesktopFtpCard extends StatelessWidget {
  const DesktopFtpCard(this.app, {super.key});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final s = app.settings;
    final addresses = app.ftpAddresses.map((a) => a.ip).join(' / ');
    final transfers = app.ftpTransfers.values;
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.wifi_tethering, size: 18),
                const SizedBox(width: 8),
                Expanded(child: Text('相机无线接收 · ${app.ftpRunning ? "${app.ftpClients} 台连接" : "已关闭"}')),
                TextButton(onPressed: () => showFtpQueue(context, app), child: const Text('直出队列')),
                Switch(value: app.ftpRunning, onChanged: app.ftpBusy ? null : app.setFtpEnabled),
              ],
            ),
            SelectableText('${addresses.isEmpty ? "暂无局域网地址" : addresses}  ·  端口 ${s.ftpPort}  ·  用户 ${s.ftpUser}  ·  密码 ${s.ftpPass}'),
            if (!app.ftpRunning) Text('局域网明文 FTP · 首次启动时，请允许 macOS 防火墙的传入连接。', style: Theme.of(context).textTheme.bodySmall),
            if (transfers.isNotEmpty) ...[
              const SizedBox(height: 6),
              for (final t in transfers.take(2))
                Builder(
                  builder: (_) {
                    final n = t.bytes ?? 0, fraction = t.fraction;
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${t.filename} · ${(n / 1048576).toStringAsFixed(1)} MB${fraction == null ? "" : " · ${(fraction * 100).round()}%"}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (t.folder case final folder?) Text(folder, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.bodySmall),
                        LinearProgressIndicator(value: fraction),
                      ],
                    );
                  },
                ),
            ],
            if (app.ftpError != null)
              Row(children: [
                Expanded(child: Text('最近错误 · ${FtpIssue.display(app.ftpError, fallback: FtpIssue.receive)}')),
                IconButton(tooltip: '忽略此错误', onPressed: app.dismissFtpError, icon: const Icon(Icons.close, size: 16)),
              ]),
          ],
        ),
      ),
    );
  }
}

Future<void> showFtpQueue(BuildContext context, AppState app) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    title: const Text('直出队列'),
    content: SizedBox(
      width: 520,
      height: 320,
      child: ListenableBuilder(
        listenable: app,
        builder: (_, _) {
          final jobs = app.ftpExportJobs;
          if (jobs.isEmpty) return const Center(child: Text('开启「收到即导出」后，新照片会出现在这里'));
          return ListView.builder(
            itemCount: jobs.length,
            itemBuilder: (_, i) {
              final ph = jobs[i];
              final status = switch (ph.ftpExport) {
                'saving' => '正在导出 JPEG',
                'done' => '已导出 · ${((ph.ftpExportMs ?? 0) / 1000).toStringAsFixed(1)} 秒',
                'failed' => '失败 · ${FtpIssue.display(ph.ftpExportError, fallback: FtpIssue.exportPhoto)}',
                'skipped' => '相机 JPEG · 仅导出 RAW',
                _ => ph.status == PhotoStatus.developing ? '正在生成预览' : '等待处理',
              };
              return ListTile(
                title: Text(ph.name),
                subtitle: Text(status),
                leading: ph.ftpExport == 'saving'
                    ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(ph.ftpExport == 'done' ? Icons.check_circle_outline : Icons.photo_outlined),
                trailing: ph.ftpExport == 'failed'
                    ? TextButton(onPressed: app.settings.ftpAutoExport ? () => app.retryFtpExport(ph) : null, child: const Text('重试'))
                    : null,
              );
            },
          );
        },
      ),
    ),
    actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭'))],
  ),
);

class DesktopFtpSettings extends StatelessWidget {
  const DesktopFtpSettings(this.app, {super.key});
  final AppState app;

  Future<void> _credentials(BuildContext context) async {
    final s = app.settings;
    var port = s.ftpPort.toString(), user = s.ftpUser, pass = s.ftpPass;
    final key = GlobalKey<FormState>();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('连接设置'),
        content: Form(
          key: key,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                initialValue: port,
                decoration: const InputDecoration(labelText: '端口'),
                onChanged: (v) => port = v,
                validator: (v) {
                  final n = int.tryParse(v ?? '');
                  return n == null || n < 1 || n > 65535 ? '请输入 1–65535' : null;
                },
              ),
              TextFormField(
                initialValue: user,
                decoration: const InputDecoration(labelText: '用户名'),
                onChanged: (v) => user = v,
                validator: (v) => v == null || v.trim().isEmpty ? '请输入用户名' : null,
              ),
              TextFormField(
                initialValue: pass,
                decoration: const InputDecoration(labelText: '密码'),
                onChanged: (v) => pass = v,
                validator: (v) => v == null || v.isEmpty ? '请输入密码' : null,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () {
              if (key.currentState!.validate()) Navigator.pop(ctx, true);
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await app.updateSettings((s) {
      s.ftpPort = int.parse(port);
      s.ftpUser = user.trim();
      s.ftpPass = pass;
    });
    if (app.ftpRunning) await app.setFtpEnabled(true, persist: false);
  }

  @override
  Widget build(BuildContext context) {
    final s = app.settings;
    final files = PlatformServices.current.media as MacFiles;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DesktopFtpCard(app),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text('仅在可信局域网使用明文 FTP。首次开启时，请在 macOS 防火墙提示中允许 Dapple 接受传入连接。', style: Theme.of(context).textTheme.bodySmall),
        ),
        ListTile(
          dense: true,
          title: const Text('端口与登录信息'),
          trailing: const Icon(Icons.edit_outlined, size: 18),
          onTap: () => _credentials(context),
        ),
        ListTile(
          dense: true,
          title: const Text('接收原片文件夹'),
          subtitle: Text(app.ftpRoot ?? 'Pictures/Dapple Inbox', maxLines: 2, overflow: TextOverflow.ellipsis),
          onTap: app.chooseFtpInbox,
        ),
        SwitchListTile(
          dense: true,
          title: const Text('收到即导出'),
          subtitle: const Text('按发布设置的尺寸和质量保存 JPEG'),
          value: s.ftpAutoExport,
          onChanged: app.autoExportFtp,
        ),
        ListTile(
          dense: true,
          title: const Text('直出风格'),
          trailing: DropdownButton<String>(
            value: allBaseIds(app.film).contains(s.ftpStyle) ? s.ftpStyle ?? '' : '',
            items: [
              const DropdownMenuItem(value: '', child: Text('当前默认风格')),
              for (final base in allBaseIds(app.film).whereType<String>())
                DropdownMenuItem(value: base, child: Text(baseNameOf(app.film, base))),
            ],
            onChanged: (v) => app.updateSettings((s) => s.ftpStyle = v == '' ? null : v),
          ),
        ),
        SwitchListTile(
          dense: true,
          title: const Text('RAW + JPEG 拍摄 · 只导出 RAW'),
          subtitle: const Text('保留相机 JPEG；仅拍 JPEG 时请关闭此项'),
          value: s.ftpRawOnly,
          onChanged: (v) => app.updateSettings((s) => s.ftpRawOnly = v),
        ),
        ListTile(
          dense: true,
          title: const Text('选择 JPEG 导出文件夹'),
          trailing: const Icon(Icons.folder_outlined, size: 18),
          onTap: files.chooseExport,
        ),
      ],
    );
  }
}
