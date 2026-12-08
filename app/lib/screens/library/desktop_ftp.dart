import 'package:flutter/material.dart';

import '../../models.dart';
import '../../model/bases.dart';
import '../../platform/mac_services.dart';
import '../../platform/platform_services.dart';
import '../../state/app_state.dart';
import '../../camera/session/camera_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/icons.dart';
import '../../widgets/material/ceramic.dart';
import '../../widgets/material/ceramic_dialogs.dart';
import '../../widgets/material/ceramic_field.dart';
import '../../widgets/material/paper.dart';
import '../../widgets/settings_row.dart';

/// The macOS receiver's state: the switch, the address, what is arriving, the last error. [embedded] is the settings page's own card (no
/// second card inside it); otherwise it is a ceramic card of its own on the library page.
class DesktopFtpCard extends StatelessWidget {
  const DesktopFtpCard(this.app, {super.key, this.embedded = false});
  final AppState app;
  final bool embedded;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final s = app.settings;
    final addresses = app.ftpAddresses.map((a) => a.ip).join(' / ');
    final transfers = app.ftpTransfers.values;
    final content = Padding(
      padding: EdgeInsets.symmetric(horizontal: embedded ? 10 : 14, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              DIcon(DI.camera, size: 20, color: c.text2),
              const SizedBox(width: 10),
              Expanded(child: Text('相机无线接收 · ${app.ftpRunning ? "${app.ftpClients} 台连接" : "已关闭"}', style: T.body(c.text))),
              ActionChip32('直出队列', onPressed: () => showFtpQueue(context, app)),
              const SizedBox(width: 4),
              DSwitch(label: '相机无线接收', value: app.ftpRunning, onChanged: (v) { if (!app.ftpBusy) app.setFtpEnabled(v); }),
            ],
          ),
          const SizedBox(height: 4),
          SelectableText('${addresses.isEmpty ? "暂无局域网地址" : addresses}  ·  端口 ${s.ftpPort}  ·  用户 ${s.ftpUser}  ·  密码 ${s.ftpPass}', style: T.small(c.text, tabular: true)),
          if (!app.ftpRunning) Padding(padding: const EdgeInsets.only(top: 4), child: Text('局域网明文 FTP · 首次启动时，请允许 macOS 防火墙的传入连接。', style: T.smallL(c.text2))),
          if (transfers.isNotEmpty) ...[
            const SizedBox(height: 6),
            for (final t in transfers.take(2))
              Builder(
                builder: (_) {
                  final n = t.bytes ?? 0, fraction = t.fraction;
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${t.filename} · ${(n / 1048576).toStringAsFixed(1)} MB${fraction == null ? "" : " · ${(fraction * 100).round()}%"}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: T.small(c.text, tabular: true),
                        ),
                        if (t.folder case final folder?) Text(folder, maxLines: 1, overflow: TextOverflow.ellipsis, style: T.smallL(c.text2)),
                        const SizedBox(height: 4),
                        DProgress(fraction ?? 0, height: 4),
                      ],
                    ),
                  );
                },
              ),
          ],
          if (app.ftpError != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: PaperSurface(
                padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
                child: Row(children: [
                  DIcon(DI.warn, size: 18, color: c.warn),
                  const SizedBox(width: 8),
                  Expanded(child: Text('最近错误 · ${FtpIssue.display(app.ftpError, fallback: FtpIssue.receive)}', style: T.smallL(c.paperText))),
                  Tooltip(message: '忽略此错误', child: DIconButton(DI.close, label: '忽略此错误', size: 18, onPressed: app.dismissFtpError)),
                ]),
              ),
            ),
        ],
      ),
    );
    if (embedded) return content;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: CeramicSurface(radius: MatRadii.card, child: content),
    );
  }
}

Future<void> showFtpQueue(BuildContext context, AppState app) => showCeramicDialog<void>(
  context: context,
  title: '直出队列',
  content: SizedBox(
    width: 520,
    height: 320,
    child: ListenableBuilder(
      listenable: app,
      builder: (ctx, _) {
        final c = ctx.c;
        final jobs = app.ftpExportJobs;
        if (jobs.isEmpty) return Center(child: Text('开启「收到即导出」后，新照片会出现在这里', style: T.body(c.text2)));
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
            return SettingsRow(
              ph.name,
              sub: status,
              leading: ph.ftpExport == 'saving'
                  ? const Spinner(size: 20)
                  : DIcon(ph.ftpExport == 'done' ? DI.check : DI.photos, size: 20, color: ph.ftpExport == 'failed' ? c.danger : c.text2),
              trailing: ph.ftpExport == 'failed'
                  ? ActionChip32('重试', onPressed: app.settings.ftpAutoExport ? () => app.retryFtpExport(ph) : null)
                  : null,
            );
          },
        );
      },
    ),
  ),
  actions: (ctx) => [TextAction('关闭', onPressed: () => Navigator.pop(ctx))],
);

class DesktopFtpSettings extends StatelessWidget {
  const DesktopFtpSettings(this.app, {super.key});
  final AppState app;

  Future<void> _credentials(BuildContext context) async {
    final s = app.settings;
    final port = TextEditingController(text: s.ftpPort.toString()), user = TextEditingController(text: s.ftpUser), pass = TextEditingController(text: s.ftpPass);
    final ok = await showDialog<bool>(context: context, builder: (ctx) => _CredentialsDialog(port: port, user: user, pass: pass));
    final p = port.text, u = user.text, w = pass.text;
    port.dispose();
    user.dispose();
    pass.dispose();
    if (ok != true) return;
    await app.updateSettings((s) {
      s.ftpPort = int.parse(p);
      s.ftpUser = u.trim();
      s.ftpPass = w;
    });
    if (app.ftpRunning) await app.setFtpEnabled(true, persist: false);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final s = app.settings;
    final files = PlatformServices.current.media as MacFiles;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DesktopFtpCard(app, embedded: true),
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
          child: Text('仅在可信局域网使用明文 FTP。首次开启时，请在 macOS 防火墙提示中允许 Dapple 接受传入连接。', style: T.smallL(c.text2)),
        ),
        const SettingsDivider(),
        SettingsRow('端口与登录信息', trailing: DIcon(DI.forward, size: 16, color: c.text2), onTap: () => _credentials(context)),
        const SettingsDivider(),
        SettingsRow('接收原片文件夹', sub: app.ftpRoot ?? 'Pictures/Dapple Inbox', onTap: app.chooseFtpInbox),
        const SettingsDivider(),
        SettingsRow('收到即导出',
            sub: '之后收到的照片，按发布设置的尺寸和质量保存 JPEG',
            onTap: () => app.autoExportFtp(!s.ftpAutoExport),
            trailing: DSwitch(label: '收到即导出', value: s.ftpAutoExport, onChanged: app.autoExportFtp)),
        const SettingsDivider(),
        SettingsRow('直出风格',
            trailing: _StylePicker(app: app),
            onTap: () => _pickStyle(context)),
        const SettingsDivider(),
        SettingsRow('RAW + JPEG 拍摄 · 只导出 RAW',
            sub: '保留相机 JPEG；仅拍 JPEG 时请关闭此项',
            onTap: () => app.updateSettings((s) => s.ftpRawOnly = !s.ftpRawOnly),
            trailing: DSwitch(label: 'RAW + JPEG 拍摄 · 只导出 RAW', value: s.ftpRawOnly, onChanged: (v) => app.updateSettings((s) => s.ftpRawOnly = v))),
        const SettingsDivider(),
        SettingsRow('选择 JPEG 导出文件夹', trailing: DIcon(DI.forward, size: 16, color: c.text2), onTap: files.chooseExport),
      ],
    );
  }

  Future<void> _pickStyle(BuildContext context) async {
    final ids = ['', ...allBaseIds(app.film).whereType<String>()];
    final v = await showCeramicSheet<String>(
      context: context,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (final id in ids)
            CeramicSheetRow(
              title: id == '' ? '当前默认风格' : baseNameOf(app.film, id),
              selected: (app.settings.ftpStyle ?? '') == id,
              onTap: () => Navigator.pop(ctx, id),
            ),
        ]),
      ),
    );
    if (v != null) await app.updateSettings((s) => s.ftpStyle = v == '' ? null : v);
  }
}

/// The value of the 直出风格 row: the chosen style's name and a chevron (the row opens a sheet).
class _StylePicker extends StatelessWidget {
  const _StylePicker({required this.app});
  final AppState app;
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final id = app.settings.ftpStyle;
    final known = id != null && allBaseIds(app.film).contains(id);
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Text(known ? baseNameOf(app.film, id) : '当前默认风格', style: T.body(c.text2)),
      const SizedBox(width: 4),
      DIcon(DI.forward, size: 16, color: c.text2),
    ]);
  }
}

class _CredentialsDialog extends StatefulWidget {
  const _CredentialsDialog({required this.port, required this.user, required this.pass});
  final TextEditingController port, user, pass;
  @override
  State<_CredentialsDialog> createState() => _CredentialsDialogState();
}

class _CredentialsDialogState extends State<_CredentialsDialog> {
  String? _port, _user, _pass;

  void _save() {
    final n = int.tryParse(widget.port.text);
    setState(() {
      _port = n == null || n < 1 || n > 65535 ? '请输入 1–65535' : null;
      _user = widget.user.text.trim().isEmpty ? '请输入用户名' : null;
      _pass = widget.pass.text.isEmpty ? '请输入密码' : null;
    });
    if (_port == null && _user == null && _pass == null) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) => CeramicDialog(
        title: '连接设置',
        message: '改完后相机的 FTP 设置要同步修改。',
        content: SizedBox(
          width: 340,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            CeramicField(label: '端口', controller: widget.port, error: _port, keyboardType: TextInputType.number),
            const SizedBox(height: Sp.m),
            CeramicField(label: '用户名', controller: widget.user, error: _user),
            const SizedBox(height: Sp.m),
            CeramicField(label: '密码', controller: widget.pass, error: _pass),
          ]),
        ),
        actions: [
          TextAction('取消', onPressed: () => Navigator.pop(context)),
          TextAction('保存', bold: true, onPressed: _save),
        ],
      );
}
