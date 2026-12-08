import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../camera/session/camera_state.dart';
import '../../editor/panel_layout.dart';

import '../../model/catalog.dart';
import '../../model/params.dart';
import '../../models.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/float_bar.dart';
import '../../widgets/export_size.dart';
import '../../widgets/icons.dart';
import '../../widgets/material/ceramic.dart';
import '../../widgets/material/paper.dart';
import '../../widgets/settings_row.dart';
import 'codec_diagnostics_page.dart';
import 'licenses_page.dart';
import 'page_bar.dart';
import 'ftp_password_dialog.dart';
import 'desktop_ftp.dart';

/// 设置 tab (ux/settings.md): one page for every platform, ceramic cards with whole-row taps, section titles outside the cards. Wide: categories + detail.
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.app, required this.wide});
  final AppState app;
  final bool wide;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

/// Shown on 关于 (keep in step with pubspec.yaml).
const kAppVersion = '1.0.0';

const _cats = ['相机与相册', '接收设置', '自动处理', '发布', '编辑', '关于'];

class _SettingsPageState extends State<SettingsPage> {
  late int _cat = app.usesDesktopFiles ? 1 : 0;
  AppState get app => widget.app;

  /// The default 明暗强度 before the current drag / key press began; one toast with 撤销 per change, not one per step (C9).
  double? _toneBefore;
  Timer? _toneTimer;

  @override
  void dispose() {
    _toneTimer?.cancel();
    super.dispose();
  }

  /// Photos that follow the default (no strength of their own): every one of them changes with the slider, processed or not.
  int get _followDefault => app.photos.where((p) => p.kind == PhotoKind.photo && p.edit.toneStrength == null).length;

  void _toneChanged(double v) {
    _toneBefore ??= app.settings.toneStrength;
    app.updateSettings((x) => x.toneStrength = v);
    _toneTimer?.cancel();
    _toneTimer = Timer(const Duration(milliseconds: 900), _toneCommit); // a screen-reader step has no "end" event
  }

  void _toneCommit() {
    _toneTimer?.cancel();
    final before = _toneBefore;
    _toneBefore = null;
    if (before == null) return;
    final now = app.settings.toneStrength;
    if (before == now) return;
    final n = _followDefault;
    app.showToast('默认明暗强度 ${fmtValue(Fmt.pct, before)} → ${fmtValue(Fmt.pct, now)}，影响 $n 张照片',
        actionLabel: '撤销', onAction: () => app.updateSettings((x) => x.toneStrength = before));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) => ColoredBox(
        color: c.bg,
        child: Column(children: [
          const PageBar('设置'),
          Expanded(child: widget.wide ? _wide(context) : _phone(context)),
        ]),
      ),
    );
  }

  void _openCodecDiagnostics() {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => CodecDiagnosticsPage(cableDiagnostics: app.isDemo ? null : app.usb.diagnostics)));
  }

  Widget _phone(BuildContext context) => ListView(padding: EdgeInsets.only(bottom: floatBarClearance(context)), children: [
        for (var i = 0; i < _cats.length; i++) ...[SectionTitle(_cats[i]), _card(context, _section(context, i))],
      ]);

  /// A ceramic card of rows (lists-settings.md): radius 26, 6 dp inside, a hairline between rows, at most 600 dp wide and centred.
  Widget _card(BuildContext context, List<Widget> rows) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 600),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Sp.m),
          child: CeramicSurface(
            radius: MatRadii.card,
            padding: const EdgeInsets.all(6),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              for (var i = 0; i < rows.length; i++) ...[
                if (i > 0) const SettingsDivider(),
                rows[i],
              ],
            ]),
          ),
        ),
      ),
    );
  }

  Widget _wide(BuildContext context) {
    final c = context.c;
    return Row(children: [
      SizedBox(
        width: 240,
        // scrolls: on short (landscape) screens the six categories do not fit
        child: ListView(key: const ValueKey('cat-list'), children: [
          for (var i = 0; i < _cats.length; i++)
            Semantics(
              button: true,
              selected: _cat == i,
              label: _cats[i],
              excludeSemantics: true,
              child: GestureDetector(
                key: ValueKey('cat-$i'),
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _cat = i),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Sp.m, vertical: 2),
                  child: SizedBox(
                    height: 52,
                    child: _cat == i
                        ? CeramicRaised(
                            radius: MatRadii.menu,
                            padding: const EdgeInsets.symmetric(horizontal: Sp.l),
                            child: Align(alignment: Alignment.centerLeft, child: Text(_cats[i], style: T.body17(c.text, w: FontWeight.w600))))
                        : Padding(
                            padding: const EdgeInsets.symmetric(horizontal: Sp.l),
                            child: Align(alignment: Alignment.centerLeft, child: Text(_cats[i], style: T.body17(c.text2)))),
                  ),
                ),
              ),
            ),
        ]),
      ),
      Expanded(child: ListView(padding: const EdgeInsets.only(bottom: Sp.xl), children: [const SizedBox(height: Sp.s), _card(context, _section(context, _cat))])),
    ]);
  }

  /// A reset is quiet but never silent: the toast says what happened and 撤销 puts the learned values back.
  void _resetHand() {
    final hand = app.settings.handSide, layout = app.settings.editorLayout;
    app.updateSettings((x) {
      x.handSide = 1;
      x.editorLayout = '';
    });
    app.showToast('已重置自动判断', actionLabel: '撤销', onAction: () {
      app.updateSettings((x) {
        x.handSide = hand;
        x.editorLayout = layout;
      });
    });
  }

  Widget _row(BuildContext context, String title, {String? sub, Widget? trailing, VoidCallback? onTap, VoidCallback? onLongPress, Widget? leading, String? key}) =>
      SettingsRow(title, key: key == null ? null : ValueKey(key), sub: sub, trailing: trailing, leading: leading, onTap: onTap, onLongPress: onLongPress);

  List<Widget> _ftpSection(BuildContext context) {
    if (app.usesDesktopFiles) return [DesktopFtpSettings(app)];
    final c = context.c;
    final s = app.settings;
    final addr = app.ftpAddresses;
    final main = preferredAddress(addr);
    final host = main?.ip ?? '手机 IP';
    // The paired camera's driver names the brand and its menu path; unpaired, the copy stays generic.
    final cam = app.cameraOrNull?.state.details;
    final ftpSetupTitle = cam != null && cam.paired ? '${cam.brand} 的 FTP 设置' : '相机的 FTP 设置';
    final ftpMenuPath = cam != null && cam.paired ? cam.importGuide?.serverMenuPath : null;
    final status = !app.ftpRunning
        ? (app.ftpError != null ? '无法启动 · ${app.ftpError}' : '已关闭')
        : app.ftpClients > 0
            ? '相机已连接'
            : main == null
                ? '已开启 · 未连接 Wi-Fi 或热点'
                : '已开启 · 等待相机';
    Widget kv(String k, String v, {String? key, Widget? trailing}) => _row(context, k,
        key: key,
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(v, style: T.body(c.text2, tabular: true)),
          ?trailing,
        ]));
    return [
      _row(context, '相机无线接收',
          key: 'ftp-row',
          sub: status,
          leading: Dot(app.ftpRunning ? (app.ftpClients > 0 ? c.okIcon : c.accent) : c.track),
          onTap: () => app.setFtpEnabled(!app.ftpRunning),
          trailing: DSwitch(
              key: const ValueKey('sw-ftp'),
              label: '相机无线接收',
              value: s.ftpEnabled,
              onChanged: (v) => app.setFtpEnabled(v))),
      if (s.ftpEnabled) ...[
        _row(context, '原片位置', sub: Platform.isIOS
            ? '文件 → 我的 iPhone 或 iPad → Dapple → Originals（接收时保持 Dapple 在前台）'
            : '内部共享存储空间 → DCIM → Dapple → Originals'),
        kv('地址', main == null ? '—' : main.ip, key: 'ftp-address'),
        if (addr.length > 1)
          Padding(
            padding: const EdgeInsets.fromLTRB(Sp.l, 0, Sp.l, Sp.s),
            child: Text([for (final a in addr) '${a.ip}（${a.isHotspot ? '热点' : a.iface}）'].join('  '),
                style: T.small(c.text2, tabular: true)),
          ),
        kv('端口', '${s.ftpPort}', key: 'ftp-port'),
        kv('用户名', s.ftpUser, key: 'ftp-user'),
        _row(context, '密码',
            key: 'ftp-pass',
            onTap: () => editFtpPassword(context, app),
            trailing: SizedBox(width: 180, child: Row(children: [
              Expanded(child: Text(s.ftpPass.isEmpty ? '空密码' : s.ftpPass, maxLines: 1, overflow: TextOverflow.ellipsis, style: T.body(c.text2, tabular: true))),
              const SizedBox(width: Sp.s),
              ActionChip32('修改', onPressed: () => editFtpPassword(context, app)),
            ]))),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 6, 4, 4),
          child: PaperSurface(
          key: const ValueKey('ftp-setup'),
          padding: const EdgeInsets.all(Sp.l),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(ftpSetupTitle, style: T.body17(c.paperText, w: FontWeight.w500)),
            const SizedBox(height: Sp.s),
            Text(ftpMenuPath ?? '相机的 FTP 传输功能 › 服务器设置', style: T.smallL(c.paperText)),
            const SizedBox(height: 4),
            Text('主机名 $host　端口 ${s.ftpPort}', style: T.body(c.paperText, tabular: true)),
            Text('用户 ${s.ftpUser}　密码 ${s.ftpPass}', style: T.body(c.paperText, tabular: true)),
            Text('被动模式 开　安全协议 关', style: T.body(c.paperText)),
            const SizedBox(height: Sp.s),
            Text('相机与手机连同一 Wi-Fi，或连手机热点', style: T.smallL(c.paperText)),
            const SizedBox(height: 4),
            Text('热点重启后地址可能变化。拍摄期间保持热点开启，相机主机名填写当前地址。', style: T.smallL(c.paperText)),
          ]),
        )),
      ],
    ];
  }

  List<Widget> _section(BuildContext context, int i) {
    final c = context.c;
    final s = app.settings;
    switch (i) {
      case 0:
        final st = app.connState;
        final dot = switch (st) {
          ConnState.connected => c.okIcon,
          ConnState.interrupted => Fx.amber,
          ConnState.disconnected => Fx.disconnected,
          ConnState.idle => c.track,
        };
        final line = switch (st) {
          ConnState.connected => '已连接 · 无线接收 RAW',
          ConnState.interrupted => '${app.interruptedCount} 张传输中断',
          ConnState.disconnected => '已断开',
          ConnState.idle => '未连接',
        };
        final act = app.connAction;
        if (app.usesDesktopFiles) return [_row(context, '本地文件', sub: '通过文件菜单或拖放导入照片')];
        if (!app.isDemo) {
          return [
            _row(context, '手机相册',
                key: 'photo-access',
                sub: app.mediaLimited ? '只能读取你选的照片' : (app.mediaPermitted ? '当前照片来源' : (app.mediaAddOnly ? '只能存入照片，读不到相册' : '未允许访问照片')),
                leading: Dot(app.mediaPermitted ? c.okIcon : c.track),
                trailing: app.mediaLimited
                    ? ActionChip32('选择更多', onPressed: () => app.chooseMorePhotos())
                    : (app.mediaPermitted ? null : ActionChip32(app.connAction ?? '允许访问', onPressed: () => app.connectAction()))),
            _row(context, '相机无线接收',
                key: 'add-camera',
                sub: app.ftpRunning ? (app.ftpClients > 0 ? '相机已连接' : '已开启 · 等待相机') : '未开启',
                leading: Dot(app.ftpRunning ? (app.ftpClients > 0 ? c.okIcon : c.accent) : c.track),
                trailing: null),
          ];
        }
        return [
          _row(context, app.cameraName,
              sub: line,
              leading: Dot(dot),
              trailing: act == null ? null : ActionChip32(act, onPressed: () => app.connectAction())),
        ];
            case 1:
        return _ftpSection(context);
      case 2:
        return [
          _row(context, '照片到达后自动处理',
              sub: '只管之后到达的照片：自动增强并套用默认成像',
              onTap: () => app.updateSettings((x) => x.autoProcess = !x.autoProcess),
              trailing: DSwitch(
                  key: const ValueKey('sw-auto'),
                  label: '照片到达后自动处理',
                  value: s.autoProcess,
                  onChanged: (v) => app.updateSettings((x) => x.autoProcess = v))),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: Sp.s),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              DSlider(
                keyPrefix: 'tone',
                label: '默认明暗强度',
                value: s.toneStrength,
                min: 0,
                max: 100,
                def: 60,
                step: 5,
                display: fmtValue(Fmt.pct, s.toneStrength),
                onChanged: _toneChanged,
                onChangeEnd: (_) => _toneCommit(),
              ),
              const SizedBox(height: 4),
              // the scope is stated where the control is (C9): this one reaches back to photos already edited
              Text('影响所有没有单独调过明暗强度的照片，包括已处理的（现在 $_followDefault 张）。改完可撤销。',
                  key: const ValueKey('tone-scope'), style: T.smallL(c.text2)),
            ]),
          ),
        ];
      case 4:
        return [
          if (handSideMatters(MediaQuery.sizeOf(context)))
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: Sp.s),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('惯用手', style: T.body17(c.text)),
              const SizedBox(height: Sp.s),
              DSegmented(
                key: const ValueKey('seg-handedness'),
                semanticsLabel: '惯用手',
                labels: const ['自动', '左手', '右手'],
                index: s.handedness,
                onChanged: (i) => app.updateSettings((x) => x.handedness = i),
              ),
            ]),
          ),
          _row(context, '触感反馈',
              onTap: () => app.updateSettings((x) => x.haptics = !x.haptics),
              trailing: DSwitch(
                  key: const ValueKey('sw-haptics'),
                  label: '触感反馈',
                  value: s.haptics,
                  onChanged: (v) => app.updateSettings((x) => x.haptics = v))),
          if (s.handedness == 0 && handSideMatters(MediaQuery.sizeOf(context)))
            _row(context, '重置自动判断',
                key: 'reset-hand',
                sub: '清除已学到的左右手习惯，重新判断',
                onTap: _resetHand,
                trailing: ActionChip32('重置', onPressed: _resetHand)),
        ];
      case 5:
        return [
          _row(context, '开源许可',
              key: 'licenses',
              onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => LicensesPage(app: app))),
              trailing: DIcon(DI.forward, size: 16, color: c.text2)),
          // the diagnostics (codecs, the camera cable) are a support tool: only the long-press on the version opens them (audit F39)
          _row(context, '版本',
              key: 'about-version',
              onLongPress: _openCodecDiagnostics,
              trailing: Text(kAppVersion, key: const ValueKey('about-version-value'), style: T.body17(c.text2, w: FontWeight.w400))),
        ];
      default:
        return [
          _row(context, '保存大小',
              key: 'export-size',
              sub: exportSizeDesc(s.exportLongEdge),
              onTap: () async {
                final v = await showExportSizeSheet(context, current: s.exportLongEdge);
                if (v != null) app.updateSettings((x) => x.exportLongEdge = v);
              },
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                Text(exportSizeName(s.exportLongEdge),
                    key: const ValueKey('export-size-value'), style: T.body17(c.text2, w: FontWeight.w400)),
                const SizedBox(width: 4),
                DIcon(DI.forward, size: 16, color: c.text2),
              ])),
          _row(context, '导出时去除位置信息',
              onTap: () => app.updateSettings((x) => x.stripLocation = !x.stripLocation),
              trailing: DSwitch(
                  key: const ValueKey('sw-strip'),
                  label: '导出时去除位置信息',
                  value: s.stripLocation,
                  onChanged: (v) => app.updateSettings((x) => x.stripLocation = v))),
          _row(context, '平台预设',
              key: 'presets',
              onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => PresetsPage(app: app))),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                Text('${presets.length} 个', style: T.body17(c.text2)),
                const SizedBox(width: 4),
                DIcon(DI.forward, size: 16, color: c.text2),
              ])),
        ];
    }
  }
}

/// Read-only list of the publish presets (editing is an open item in the requirements).
class PresetsPage extends StatelessWidget {
  const PresetsPage({super.key, required this.app});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Scaffold(
      backgroundColor: c.bg,
      body: Column(children: [
        PageBar('平台预设',
            leading: DIconButton(DI.back, label: '返回', ceramic: true, onPressed: () => Navigator.of(context).maybePop()),
            trailing: TextAction('完成', bold: true, size: 17, onPressed: () => Navigator.of(context).maybePop())),
        Expanded(
          child: ListView(padding: const EdgeInsets.only(bottom: Sp.xl), children: [
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 600),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Sp.m),
                  child: CeramicSurface(
                    radius: MatRadii.card,
                    padding: const EdgeInsets.all(6),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      for (var i = 0; i < presets.length; i++) ...[
                        if (i > 0) const SettingsDivider(),
                        Container(
                          constraints: const BoxConstraints(minHeight: 64),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: Sp.s),
                          alignment: Alignment.centerLeft,
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                            Text(presets[i].name, style: T.body17(c.text)),
                            Text('${presets[i].spec.split(' · ').first} · ${exportSizeName(presets[i].longEdge ?? app.settings.exportLongEdge)}',
                                style: T.small(c.text2, tabular: true)),
                          ]),
                        ),
                      ],
                    ]),
                  ),
                ),
              ),
            ),
          ]),
        ),
      ]),
    );
  }
}
