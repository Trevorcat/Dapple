import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../state/sony_connection.dart';
import 'sony_viewfinder_page.dart';

class SonySetupPage extends StatefulWidget {
  const SonySetupPage({super.key, required this.connection, this.isIOS});
  final SonyConnection connection;
  final bool? isIOS;
  @override
  State<SonySetupPage> createState() => _SonySetupPageState();
}

class _SonySetupPageState extends State<SonySetupPage> {
  final _ssid = TextEditingController(), _password = TextEditingController();
  SonyConnection get connection => widget.connection;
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
    try {
      await action();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('操作未完成，请重试')));
      }
    }
    if (mounted && connection.error != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(connection.error!)));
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
            FilledButton(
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
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Sony α7R V')),
    body: ListenableBuilder(
      listenable: connection,
      builder: (context, _) => ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Text(
            connection.status,
            key: const ValueKey('sony-status'),
            style: Theme.of(context).textTheme.titleMedium,
          ),
          if (connection.busy)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: LinearProgressIndicator(),
            ),
          const SizedBox(height: 12),
          if (!connection.paired) const Text('首次使用，请在相机上开启蓝牙配对，并确认连接请求。'),
          const SizedBox(height: 8),
          FilledButton.tonal(
            key: const ValueKey('sony-scan'),
            onPressed: connection.busy || connection.paired
                ? null
                : () => _act(connection.scan),
            child: const Text('查找 α7R V'),
          ),
          if (connection.selectedDevice != null && !connection.paired)
            OutlinedButton(
              onPressed: connection.busy
                  ? null
                  : () => _act(
                      () => connection.connect(
                        connection.selectedDevice!,
                        restore: true,
                      ),
                    ),
              child: Text('连接 ${connection.selectedDevice!.name}'),
            ),
          for (final device in connection.devices)
            ListTile(
              title: Text(device.name),
              subtitle: Text(device.id),
              trailing: const Icon(Icons.chevron_right),
              enabled: !connection.busy && !connection.paired,
              onTap: () =>
                  _act(() => connection.connect(device, restore: true)),
            ),
          const Divider(height: 32),
          Text('手机热点', style: Theme.of(context).textTheme.titleMedium),
          if (ios)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Text(
                '先在手机设置中打开“个人热点”，在这里保存一次名称和密码。Dapple 会自动设置相机；接收照片时请保持 App 打开。',
              ),
            )
          else
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('自动开启手机热点'),
              subtitle: const Text('已在手机设置中开启热点？关闭此项，保存一次热点名称和密码。'),
              value: connection.usePhoneHotspot,
              onChanged: connection.busy
                  ? null
                  : (value) =>
                        setState(() => connection.usePhoneHotspot = value),
            ),
          if (!connection.usePhoneHotspot || ios) ...[
            TextField(
              key: const ValueKey('sony-wifi-ssid'),
              controller: _ssid,
              enabled: !connection.busy,
              autocorrect: false,
              decoration: const InputDecoration(labelText: '热点名称'),
              onChanged: (value) => connection.ssid = value,
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('sony-wifi-password'),
              controller: _password,
              enabled: !connection.busy,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(labelText: '热点密码'),
              onChanged: (value) => connection.password = value,
            ),
          ],
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Text('热点信息和照片接收设置由 Dapple 发给相机，无需在相机上手动输入。'),
          ),
          if (connection.paired) ...[
            const SizedBox(height: 16),
            DropdownButtonFormField<int>(
              key: ValueKey('sony-ftp-slot-${connection.slot}'),
              initialValue: connection.selectedSlotExists
                  ? connection.slot
                  : null,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Dapple 使用的相机服务器设置'),
              items: [
                for (var i = 0; i < connection.camera.slots.length; i++)
                  if (SonyConnection.isRealSlot(connection.camera.slots[i]))
                    DropdownMenuItem(
                      value: i + 1,
                      child: Text(
                        '服务器 ${i + 1} · ${SonyConnection.slotLabel(connection.camera.slots[i]).isEmpty ? '空闲' : SonyConnection.slotLabel(connection.camera.slots[i])}',
                      ),
                    ),
              ],
              onChanged: connection.busy
                  ? null
                  : (value) => setState(() => connection.slot = value),
            ),
            const SizedBox(height: 8),
            Text(
              SonyConnection.safeSlot(connection.camera.slots) == null
                  ? '没有空闲或 Dapple 服务器。请选择一个现有设置，确认覆盖后用于 Dapple。'
                  : '请选择 Dapple 使用的服务器。覆盖其他已有配置前会再次确认。',
            ),
          ],
          const SizedBox(height: 16),
          FilledButton(
            key: const ValueKey('sony-configure'),
            onPressed:
                !connection.paired ||
                    connection.busy ||
                    !connection.selectedSlotExists
                ? null
                : _configure,
            child: Text(connection.configured ? '更新连接设置' : '自动配置并开始接收'),
          ),
          if (connection.configured &&
              !connection.receiverPausedForViewfinder) ...[
            const SizedBox(height: 8),
            Text(
              connection.ftpAuthenticated
                  ? '相机已登录照片接收服务'
                  : '连接信息已发给相机，正在等待相机连上。',
            ),
            if (connection.serverHost.isNotEmpty)
              Text('接收地址：${connection.serverHost}'),
          ],
          const SizedBox(height: 8),
          OutlinedButton(
            key: const ValueKey('sony-viewfinder'),
            onPressed: connection.busy
                ? null
                : () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => SonyViewfinderPage(
                          initialHost: connection.cameraHost,
                          prepareRemote: connection.prepareViewfinder,
                          openNetwork: (direct, cancelled) =>
                              connection.openViewfinderNetwork(
                                direct: direct,
                                cancelled: cancelled,
                              ),
                          sourceAddressProvider: () =>
                              connection.serverHost.isEmpty
                              ? null
                              : connection.serverHost,
                          cameraHostProvider: () => connection.cameraHost,
                          sourceAddress: connection.serverHost.isEmpty
                              ? null
                              : connection.serverHost,
                          platform: connection.platform,
                        ),
                      ),
                    );
                  },
            child: const Text('无线实时取景'),
          ),
          const SizedBox(height: 12),
          TextButton(
            onPressed: connection.busy
                ? () => _act(connection.disconnect)
                : () => _act(connection.stop),
            child: Text(connection.busy ? '取消连接' : '停止接收并断开'),
          ),
        ],
      ),
    ),
  );
}
