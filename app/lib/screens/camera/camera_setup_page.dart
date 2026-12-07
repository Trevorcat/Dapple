import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../camera/core/copy.dart';
import '../../camera/session/camera_session.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/icons.dart';
import '../home/wireless_import_sheet.dart';

/// Camera management: a short flow (find, pair, done) with one primary action
/// per step. Network and receive options live under 连接详情. Copy uses the
/// driver's display name; steps come from the driver.
class CameraSetupPage extends StatefulWidget {
  const CameraSetupPage({
    super.key,
    required this.session,
    this.app,
    this.onViewfinder,
    this.isIOS,
  });
  final CameraSession session;
  final AppState? app;

  /// Opens the viewfinder (the last step's action); null hides it.
  final VoidCallback? onViewfinder;
  final bool? isIOS;

  @override
  State<CameraSetupPage> createState() => _CameraSetupPageState();
}

class _CameraSetupPageState extends State<CameraSetupPage> {
  final _ssid = TextEditingController(), _password = TextEditingController();
  bool _details = false;
  String? _message;
  CameraSession get session => widget.session;
  bool get ios => widget.isIOS ?? Platform.isIOS;

  @override
  void initState() {
    super.initState();
    _sync();
    unawaited(session.initialize(reconnect: false).then((_) {
      if (mounted) setState(_sync);
    }));
  }

  void _sync() {
    final d = session.state.details;
    _ssid.text = d.ssid;
    _password.text = d.password;
  }

  @override
  void dispose() {
    _ssid.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _act(Future<void> Function() action) async {
    setState(() => _message = null);
    try {
      await action();
    } catch (_) {
      if (mounted) _message = '没有完成，再试一次';
    }
    if (mounted) setState(_sync);
  }

  Future<void> _configure(CameraDetails d) async {
    if (d.slotNeedsConfirmation) {
      final slot = d.slot!, name = d.selectedSlot!.label;
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) {
          final c = context.c;
          return Dialog(
            backgroundColor: c.surface,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(Rd.panel)),
            child: Padding(
              padding: const EdgeInsets.all(Sp.xl),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('覆盖服务器 $slot？', style: T.body17(c.text, w: FontWeight.w600)),
                  const SizedBox(height: Sp.m),
                  Text('「$name」会被替换，其他服务器不受影响', style: T.bodyL(c.text2)),
                  const SizedBox(height: Sp.xl),
                  Row(children: [
                    Expanded(child: SecondaryButton('取消', key: const ValueKey('overwrite-cancel'), onPressed: () => Navigator.pop(context, false))),
                    const SizedBox(width: Sp.m),
                    Expanded(child: PrimaryButton('覆盖', key: const ValueKey('overwrite-confirm'), danger: true, onPressed: () => Navigator.pop(context, true))),
                  ]),
                ],
              ),
            ),
          );
        },
      );
      if (!mounted || ok != true || !session.confirmSlotOverwrite(slot, name)) return;
    }
    await _act(() => session.configure(force: true));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Material(
      key: const ValueKey('camera-management-sheet'),
      color: c.surface,
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * .85,
        child: ListenableBuilder(
          listenable: Listenable.merge([session, ?widget.app]),
          builder: (context, _) {
            final state = session.state;
            return Column(
              children: [
                Padding(
                  padding: const EdgeInsets.only(left: Sp.l, right: Sp.s),
                  child: Row(children: [
                    Expanded(child: Text('相机', style: T.title(c.text))),
                    DIconButton(DI.close, label: '关闭', onPressed: () => Navigator.of(context).maybePop()),
                  ]),
                ),
                Expanded(
                  child: ListView(
                    padding: EdgeInsets.fromLTRB(Sp.l, Sp.s, Sp.l, Sp.l + MediaQuery.viewInsetsOf(context).bottom),
                    children: [
                      _Steps(state.details, _stepOf(state)),
                      const SizedBox(height: Sp.xl),
                      ..._step(context, state),
                      const SizedBox(height: Sp.xl),
                      _detailsRow(context, state),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// 0 find, 1 pair, 2 done: from what the session reports.
  int _stepOf(CameraState s) => switch (s) {
    CameraUnpaired() => 0,
    CameraPairing() => 1,
    CameraConnecting(stage: 'bluetooth') => 1,
    CameraFailed(stage: 'bluetooth') => 1,
    _ => 2,
  };

  List<Widget> _step(BuildContext context, CameraState state) {
    final c = context.c;
    final d = state.details;
    final brand = d.brand;
    final busy = state is CameraPairing || state is CameraConnecting;
    final name = d.cameraName ?? brand;
    Widget line(String t, {bool warn = false, Key? key}) =>
        Text(spaced(t), key: key, style: T.bodyL(warn ? c.warn : c.text2));
    if (state is CameraFailed) {
      return [
        Text(spaced(name), style: T.body17(c.text)),
        const SizedBox(height: Sp.s),
        line(state.message, warn: true, key: const ValueKey('camera-status')),
        const SizedBox(height: Sp.l),
        PrimaryButton(
          state.action == CameraAction.pairAgain ? '重新配对' : '重试',
          key: const ValueKey('camera-retry'),
          onPressed: () => _act(session.connectAndReceive),
        ),
      ];
    }
    if (state is CameraPairing || (state is CameraConnecting && state.stage == 'bluetooth')) {
      return [
        line('在 $brand 上确认配对', key: const ValueKey('camera-status')),
        const SizedBox(height: Sp.l),
        SecondaryButton('取消', key: const ValueKey('camera-cancel'), onPressed: () => _act(session.disconnect)),
      ];
    }
    if (state is CameraConnecting) {
      return [
        Text(spaced(name), style: T.body17(c.text)),
        const SizedBox(height: Sp.s),
        line('正在连接', key: const ValueKey('camera-status')),
        const SizedBox(height: Sp.l),
        SecondaryButton('取消', key: const ValueKey('camera-cancel'), onPressed: () => _act(session.disconnect)),
      ];
    }
    if (state is CameraReady) {
      return [
        Text(spaced(name), style: T.body17(c.text)),
        const SizedBox(height: Sp.s),
        line(state.online ? '已连接' : '已配对 · 等待网络', key: const ValueKey('camera-status')),
        const SizedBox(height: Sp.l),
        if (!state.online)
          PrimaryButton('连接', key: const ValueKey('camera-connect'), onPressed: busy ? null : () => _act(session.connectAndReceive))
        else if (widget.onViewfinder != null && d.capabilities.liveView)
          PrimaryButton('取景', key: const ValueKey('camera-viewfinder'), onPressed: widget.onViewfinder)
        else
          PrimaryButton('完成', key: const ValueKey('camera-done'), onPressed: () => Navigator.of(context).maybePop()),
      ];
    }
    // Unpaired: choose a camera, or connect the remembered one.
    final hasCamera = state is CameraUnpaired && state.hasCamera;
    return [
      if (hasCamera) ...[
        Text(spaced(name), style: T.body17(c.text)),
        const SizedBox(height: Sp.l),
        PrimaryButton('连接', key: const ValueKey('camera-connect'), onPressed: () => _act(session.connectAndReceive)),
        const SizedBox(height: Sp.m),
      ],
      line(hasCamera ? '换一台相机' : '在相机上打开蓝牙配对，然后点查找', key: const ValueKey('camera-status')),
      const SizedBox(height: Sp.m),
      hasCamera
          ? SecondaryButton('查找相机', key: const ValueKey('camera-scan'), onPressed: () => _act(session.scan))
          : PrimaryButton('查找相机', key: const ValueKey('camera-scan'), onPressed: () => _act(session.scan)),
      for (final dev in d.devices)
        _Row(
          dev.name,
          key: ValueKey('camera-device-${dev.id}'),
          onTap: () => _act(() async {
            await session.connect(dev, restore: false);
            await session.connectAndReceive();
          }),
        ),
      if (_message != null) Padding(padding: const EdgeInsets.only(top: Sp.m), child: line(_message!, warn: true)),
    ];
  }

  Widget _detailsRow(BuildContext context, CameraState state) {
    final c = context.c;
    final d = state.details;
    final busy = state is CameraPairing || state is CameraConnecting;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _Row('连接详情', key: const ValueKey('camera-details'), trailing: DI.down, onTap: () => setState(() => _details = !_details)),
        if (_details) ...[
          const SizedBox(height: Sp.m),
          _Switch('自动收图', '拍摄后接收到 Dapple', widget.app?.settings.ftpEnabled ?? d.automaticReceive,
              busy ? null : (v) => _act(() => session.setAutomaticReceive(v)), const ValueKey('camera-auto-receive')),
          if (d.capabilities.wifiModes.contains(WifiMode.phoneJoinsCamera)) ...[
            const SizedBox(height: Sp.m),
            _Switch('相机热点直连', '手机直接加入相机的 Wi-Fi 取景', session.directViewfinder,
                busy ? null : session.setDirectViewfinder, const ValueKey('camera-direct')),
          ],
          const SizedBox(height: Sp.l),
          Text('手机热点', style: T.body17(c.text)),
          const SizedBox(height: Sp.s),
          Text(ios ? '先在系统设置里打开个人热点，在这里保存名称和密码' : '保存一次名称和密码，之后自动设置相机', style: T.smallL(c.text2)),
          if (!ios) ...[
            const SizedBox(height: Sp.m),
            _Switch('自动开启热点', null, d.usePhoneHotspot, busy ? null : session.setUsePhoneHotspot, const ValueKey('camera-hotspot')),
          ],
          if (!d.usePhoneHotspot || ios) ...[
            const SizedBox(height: Sp.m),
            _Field('热点名称', _ssid, const ValueKey('camera-ssid'), !busy, (v) => session.setNetwork(ssid: v)),
            const SizedBox(height: Sp.s),
            _Field('热点密码', _password, const ValueKey('camera-password'), !busy, (v) => session.setNetwork(password: v), secret: true),
          ],
          if (d.paired && d.slots.isNotEmpty) ...[
            const SizedBox(height: Sp.l),
            Text('照片接收位置', style: T.body17(c.text)),
            for (final s in d.slots)
              _Row(
                '服务器 ${s.number} · ${s.isFree ? '空闲' : s.label}',
                key: ValueKey('camera-slot-${s.number}'),
                trailing: d.slot == s.number ? DI.check : null,
                onTap: busy ? null : () => setState(() => session.chooseSlot(s.number)),
              ),
          ],
          const SizedBox(height: Sp.m),
          SecondaryButton(
            d.configured ? '更新连接设置' : '保存并配置接收',
            key: const ValueKey('camera-configure'),
            onPressed: !d.paired || busy || d.selectedSlot == null ? null : () => _configure(d),
          ),
          if (d.configured && d.serverHost.isNotEmpty)
            Padding(padding: const EdgeInsets.only(top: Sp.s), child: Text(spaced('接收地址 ${d.serverHost}'), style: T.small(c.text2, tabular: true))),
          if (widget.app != null)
            TextAction('手动接收设置…', onPressed: () => openWirelessImport(context, widget.app!)),
          TextAction(busy ? '取消连接' : '断开相机', onPressed: () => _act(session.disconnect)),
        ],
      ],
    );
  }
}

class _Steps extends StatelessWidget {
  const _Steps(this.details, this.index);
  final CameraDetails details;
  final int index;
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final steps = details.setupSteps;
    return Row(
      key: const ValueKey('camera-steps'),
      children: [
        for (var i = 0; i < steps.length; i++) ...[
          if (i > 0) Expanded(child: Container(height: 1, color: c.sep)),
          Semantics(
            label: '第 ${i + 1} 步 ${steps[i].title}${i == index ? '，当前' : ''}',
            excludeSemantics: true,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Sp.s),
              child: Column(children: [
                Dot(i <= index ? c.accent : c.track, size: 10),
                const SizedBox(height: Sp.xs),
                Text(steps[i].title, maxLines: 1, style: T.cap(i == index ? c.text : c.text2)),
              ]),
            ),
          ),
        ],
      ],
    );
  }
}

class _Row extends StatelessWidget {
  const _Row(this.label, {super.key, this.onTap, this.trailing});
  final String label;
  final VoidCallback? onTap;
  final DI? trailing;
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Semantics(
      button: true,
      enabled: onTap != null,
      label: label,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Opacity(
          opacity: onTap == null ? .4 : 1,
          child: Container(
            constraints: const BoxConstraints(minHeight: 52),
            child: Row(children: [
              Expanded(child: Text(spaced(label), style: T.body(c.text))),
              if (trailing != null) DIcon(trailing!, size: 20, color: c.text2) else DIcon(DI.forward, size: 18, color: c.text2),
            ]),
          ),
        ),
      ),
    );
  }
}

class _Switch extends StatelessWidget {
  const _Switch(this.title, this.sub, this.value, this.onChanged, this.switchKey);
  final String title;
  final String? sub;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final Key switchKey;
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Row(children: [
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: T.body(c.text)),
          if (sub != null) Text(sub!, style: T.small(c.text2)),
        ]),
      ),
      IgnorePointer(
        ignoring: onChanged == null,
        child: Opacity(opacity: onChanged == null ? .4 : 1, child: DSwitch(key: switchKey, label: title, value: value, onChanged: onChanged ?? (_) {})),
      ),
    ]);
  }
}

class _Field extends StatelessWidget {
  const _Field(this.label, this.controller, this.fieldKey, this.enabled, this.onChanged, {this.secret = false});
  final String label;
  final TextEditingController controller;
  final Key fieldKey;
  final bool enabled, secret;
  final ValueChanged<String> onChanged;
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Container(
      constraints: const BoxConstraints(minHeight: 52),
      padding: const EdgeInsets.symmetric(horizontal: Sp.l),
      decoration: BoxDecoration(color: c.chip, borderRadius: BorderRadius.circular(Rd.block)),
      child: TextField(
        key: fieldKey,
        controller: controller,
        enabled: enabled,
        obscureText: secret,
        autocorrect: false,
        enableSuggestions: false,
        style: T.body(c.text),
        cursorColor: c.accent,
        decoration: InputDecoration(border: InputBorder.none, hintText: label, hintStyle: T.body(c.text2)),
        onChanged: onChanged,
      ),
    );
  }
}
