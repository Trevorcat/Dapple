import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../state/sony_connection.dart';
import '../../state/app_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/icons.dart';
import 'wireless_import_sheet.dart';

class SonySetupPage extends StatefulWidget {
  const SonySetupPage({
    super.key,
    required this.connection,
    this.isIOS,
    this.app,
  });
  final AppState? app;
  final SonyConnection connection;
  final bool? isIOS;
  @override
  State<SonySetupPage> createState() => _SonySetupPageState();
}

class _SonySetupPageState extends State<SonySetupPage> {
  final _ssid = TextEditingController(), _password = TextEditingController();
  SonyConnection get connection => widget.connection;
  String? _message;
  bool get ios => widget.isIOS ?? Platform.isIOS;
  @override
  void initState() {
    super.initState();
    _sync();
    unawaited(
      connection.initialize(reconnect: false).then((_) {
        if (mounted) setState(_sync);
      }),
    );
  }

  void _sync() {
    _ssid.text = connection.ssid;
    _password.text = connection.password;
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
      if (mounted) _message = '操作未完成，请重试';
    }
    if (mounted && connection.error != null) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(connection.error!)));
    }
    if (mounted) setState(_sync);
  }

  Future<void> _configure() async {
    if (connection.slotNeedsConfirmation) {
      final slot = connection.slot!, name = connection.selectedSlotName!;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('覆盖服务器 $slot？'),
          content: Text('“$name”将替换为 Dapple 的照片接收设置。原配置会被覆盖，其他服务器不受影响。'),
          actions: [
            TextButton(
              key: const ValueKey('sony-overwrite-cancel'),
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            TextButton(
              key: const ValueKey('sony-overwrite-confirm'),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认覆盖'),
            ),
          ],
        ),
      );
      if (!mounted ||
          confirmed != true ||
          !connection.confirmSlotOverwrite(slot, name)) {
        return;
      }
    }
    await _act(() => connection.configure(force: true));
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
          listenable: Listenable.merge([
            connection,
            if (widget.app != null) widget.app!,
          ]),
          builder: (context, _) {
            final busy = connection.connectionBusy;
            return Column(
              children: [
                Padding(
                  padding: const EdgeInsets.only(left: Sp.l, right: Sp.s),
                  child: Row(
                    children: [
                      Expanded(child: Text('相机', style: T.title(c.text))),
                      DIconButton(
                        DI.close,
                        label: '关闭相机管理',
                        onPressed: () => Navigator.of(context).maybePop(),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: ListView(
                    padding: EdgeInsets.fromLTRB(
                      Sp.l,
                      Sp.s,
                      Sp.l,
                      Sp.l + MediaQuery.viewInsetsOf(context).bottom,
                    ),
                    children: [
                      Text(
                        connection.selectedDevice?.name ?? '连接相机',
                        style: T.body17(c.text),
                      ),
                      const SizedBox(height: Sp.xs),
                      Text(
                        busy
                            ? connection.status
                            : connection.networkConnected
                            ? '相机已连接'
                            : connection.paired
                            ? '蓝牙已配对 · 等待网络连接'
                            : '相机待连接',
                        key: const ValueKey('sony-status'),
                        style: T.bodyL(c.text2),
                      ),
                      if (connection.error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: Sp.s),
                          child: Text(
                            connection.error!,
                            style: T.small(c.warn),
                          ),
                        ),
                      if (_message != null)
                        Text(_message!, style: T.small(c.warn)),
                      const SizedBox(height: Sp.m),
                      if (connection.selectedDevice != null)
                        PrimaryButton(
                          '连接相机',
                          key: const ValueKey('sony-connect'),
                          onPressed: busy
                              ? null
                              : () => _act(connection.connectAndReceive),
                        ),
                      if (!connection.paired) ...[
                        const SizedBox(height: Sp.s),
                        Text(
                          '首次使用，请在相机上开启蓝牙配对，并确认连接请求。',
                          style: T.small(c.text2),
                        ),
                        SecondaryButton(
                          '查找相机',
                          key: const ValueKey('sony-scan'),
                          onPressed: busy ? null : () => _act(connection.scan),
                        ),
                        for (final device in connection.devices)
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(device.name, style: T.body(c.text)),
                            trailing: DIcon(DI.forward, color: c.text2),
                            enabled: !busy,
                            onTap: () => _act(() async {
                              await connection.connect(device, restore: false);
                                if (connection.paired) {
                                await connection.connectAndReceive();
                                }
                            }),
                          ),
                      ],
                      const SizedBox(height: Sp.l),
                      Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('自动收图', style: T.body17(c.text)),
                                Text('拍摄后接收到 Dapple', style: T.small(c.text2)),
                              ],
                            ),
                          ),
                          Semantics(
                            enabled: !busy,
                            child: IgnorePointer(
                              ignoring: busy,
                              child: Opacity(
                                opacity: busy ? .4 : 1,
                                child: DSwitch(
                                  key: const ValueKey('sony-auto-receive'),
                                  label: '自动收图',
                                  value:
                                      widget.app?.settings.ftpEnabled ??
                                      connection.automaticReceiveEnabled,
                                  onChanged: (v) => _act(
                                    () => connection.setAutomaticReceive(v),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: Sp.s),
                      Text(
                        connection.ftpAuthenticated
                            ? '相机已登录照片接收服务'
                            : (widget.app?.ftpRunning == true)
                            ? '接收已开启，等待相机传图'
                            : '连接后可自动接收照片',
                        style: T.small(c.text2),
                      ),
                      const SizedBox(height: Sp.l),
                      ExpansionTile(
                        key: const ValueKey('sony-details'),
                        tilePadding: EdgeInsets.zero,
                        childrenPadding: const EdgeInsets.only(bottom: Sp.m),
                        trailing: DIcon(DI.down, color: c.text2),
                        title: Text('连接详情', style: T.body(c.text)),
                        children: _details(context, busy),
                      ),
                      TextAction(
                        busy ? '取消连接' : '断开相机',
                        onPressed: () => _act(connection.disconnect),
                      ),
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

  List<Widget> _details(BuildContext context, bool busy) {
    final c = context.c;
    return [
      Text('手机热点', style: T.body17(c.text)),
      const SizedBox(height: Sp.s),
      Text(
        ios
            ? '先在手机设置中打开“个人热点”，在这里保存一次名称和密码。接收照片时请保持 App 打开。'
            : '已开启的手机热点可保存一次名称和密码，之后由 Dapple 自动设置相机。',
        style: T.small(c.text2),
      ),
      if (!ios)
        Row(
          children: [
            Expanded(child: Text('自动开启手机热点', style: T.body(c.text))),
            IgnorePointer(
              ignoring: busy,
              child: DSwitch(
                value: connection.usePhoneHotspot,
                label: '自动开启手机热点',
                onChanged: (v) =>
                    setState(() => connection.usePhoneHotspot = v),
              ),
            ),
          ],
        ),
      if (!connection.usePhoneHotspot || ios) ...[
        TextField(
          key: const ValueKey('sony-wifi-ssid'),
          controller: _ssid,
          enabled: !busy,
          autocorrect: false,
          style: T.body(c.text),
          decoration: const InputDecoration(labelText: '热点名称'),
          onChanged: (v) => connection.ssid = v,
        ),
        const SizedBox(height: Sp.s),
        TextField(
          key: const ValueKey('sony-wifi-password'),
          controller: _password,
          enabled: !busy,
          obscureText: true,
          autocorrect: false,
          enableSuggestions: false,
          style: T.body(c.text),
          decoration: const InputDecoration(labelText: '热点密码'),
          onChanged: (v) => connection.password = v,
        ),
      ],
      const SizedBox(height: Sp.m),
      if (connection.paired) ...[
        DropdownButtonFormField<int>(
          key: ValueKey('sony-ftp-slot-${connection.slot}'),
          initialValue: connection.selectedSlotExists ? connection.slot : null,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Dapple 使用的相机服务器设置'),
          items: [
            for (var i = 0; i < connection.camera.slots.length; i++)
              if (SonyConnection.isRealSlot(connection.camera.slots[i]))
                DropdownMenuItem(
                  value: i + 1,
                  child: Text(
                    '服务器 ${i + 1} · ${SonyConnection.slotLabel(connection.camera.slots[i]).isEmpty ? '空闲' : SonyConnection.slotLabel(connection.camera.slots[i])}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
          ],
          onChanged: busy ? null : (v) => setState(() => connection.slot = v),
        ),
        const SizedBox(height: Sp.s),
        Text(
          SonyConnection.safeSlot(connection.camera.slots) == null
              ? '没有空闲或 Dapple 服务器。请选择一个现有设置，确认覆盖后用于 Dapple。'
              : '覆盖其他已有配置前会再次确认。',
          style: T.small(c.text2),
        ),
      ],
      const SizedBox(height: Sp.m),
      SecondaryButton(
        connection.configured ? '更新连接设置' : '保存热点并配置接收',
        key: const ValueKey('sony-configure'),
        onPressed: !connection.paired || busy || !connection.selectedSlotExists
            ? null
            : _configure,
      ),
      if (connection.configured && connection.serverHost.isNotEmpty)
        Text('接收地址：${connection.serverHost}', style: T.small(c.text2)),
      if (widget.app != null)
        TextAction(
          '手动 FTP 接收设置',
          onPressed: () => openWirelessImport(context, widget.app!),
        ),
    ];
  }
}
