import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../services/ftp_ingest.dart';
import '../services/sony/sony_controller.dart';

class SonyReceiverInfo {
  const SonyReceiverInfo(
    this.host,
    this.port,
    this.user,
    this.password, {
    this.newlyStarted = false,
  });
  final String host, user, password;
  final int port;
  final bool newlyStarted;
}

/// Owns a camera connection beyond the lifetime of the setup sheet. Secrets are
/// stored through the native secure store, never in normal preferences or logs.
class SonyConnection extends ChangeNotifier {
  SonyConnection({
    ChannelSonyCameraPlatform? platform,
    required this.startReceiver,
    this.stopReceiver,
    Stream<FtpEvent>? receiverEvents,
    FtpStatus? initialReceiverStatus,
    bool? automaticHotspot,
    SonyController? controller,
  }) : platform = platform ?? const ChannelSonyCameraPlatform(),
       usePhoneHotspot = automaticHotspot ?? Platform.isAndroid {
    camera = controller ?? SonyController(this.platform);
    _cameraSub = camera.changes.listen((_) {
      if (!camera.paired) _clearSlotApproval();
      _changed();
    });
    _ftpSub = receiverEvents?.listen(_ftpEvent);
    if (initialReceiverStatus != null) receiverSnapshot(initialReceiverStatus);
  }

  final ChannelSonyCameraPlatform platform;
  final Future<SonyReceiverInfo> Function() startReceiver;
  final Future<void> Function()? stopReceiver;
  late final SonyController camera;
  late final StreamSubscription<SonyPhase> _cameraSub;
  StreamSubscription<FtpEvent>? _ftpSub;
  static const _profileKey = 'sony.alpha7rv.profile.v1';
  final List<SonyDevice> devices = [];
  SonyDevice? selectedDevice;
  int? slot;
  String ssid = '', password = '', serverHost = '', cameraHost = '';
  bool usePhoneHotspot, busy = false, configured = false, hotspotOwned = false;
  bool _rememberedPair = false, _disposed = false, _autoReconnect = false;
  Future<void>? _loading;
  Future<void>? _viewfinderPreparing;
  DateTime? _lastReconnect;
  String? _apProfile, _ftpProfile;
  String? error;
  final Map<String, int> _authenticatedPeers = {};
  bool get ftpAuthenticated => _authenticatedPeers.isNotEmpty;
  bool get paired => camera.paired;
  int _generation = 0;
  int? _approvedSlot;
  String? _approvedSlotName;

  static String slotLabel(String name) => name.trim();

  // A NUL-only entry is the camera's list terminator, not an empty FTP slot.
  static bool isRealSlot(String name) => !name.contains('\u0000');

  bool get selectedSlotExists =>
      slot != null &&
      slot! >= 1 &&
      slot! <= camera.slots.length &&
      isRealSlot(camera.slots[slot! - 1]);
  String? get selectedSlotName =>
      selectedSlotExists ? slotLabel(camera.slots[slot! - 1]) : null;
  bool get slotNeedsConfirmation {
    final name = selectedSlotName;
    return name != null &&
        name.isNotEmpty &&
        name.toLowerCase() != 'dapple' &&
        (_approvedSlot != slot || _approvedSlotName != name);
  }

  bool confirmSlotOverwrite(int selected, String name) {
    if (!paired ||
        busy ||
        !selectedSlotExists ||
        slot != selected ||
        selectedSlotName != name) {
      return false;
    }
    _approvedSlot = selected;
    _approvedSlotName = name;
    return true;
  }

  void _clearSlotApproval() {
    _approvedSlot = null;
    _approvedSlotName = null;
  }

  static int? safeSlot(List<String> slots) {
    final own = slots.indexWhere(
      (s) => isRealSlot(s) && slotLabel(s).toLowerCase() == 'dapple',
    );
    if (own >= 0) return own + 1;
    final empty = slots.indexWhere(
      (s) => isRealSlot(s) && slotLabel(s).isEmpty,
    );
    return empty < 0 ? null : empty + 1;
  }

  String get status {
    if (error != null) return error!;
    if (ftpAuthenticated) return '相机已登录，等待照片';
    if (configured && paired && !busy) return '配置已保存，等待相机登录';
    return switch (camera.phase) {
      SonyPhase.connecting => '正在连接相机…',
      SonyPhase.pairing => '请确认手机和相机上的配对请求',
      SonyPhase.paired => '已配对，可配置无线接收',
      SonyPhase.configuringAccessPoint => '正在把 Wi-Fi 设置发送给相机…',
      SonyPhase.accessPointApplied => '相机已接受 Wi-Fi 设置',
      SonyPhase.configuringFtp => '正在把接收设置发送给相机…',
      SonyPhase.configured => '配置已保存，等待相机登录',
      SonyPhase.failed => '连接未完成，请重试',
      SonyPhase.disconnected =>
        selectedDevice == null ? '首次使用请添加 α7R V' : '相机尚未连接',
    };
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void _ftpEvent(FtpEvent e) {
    if (e.type == 'authenticated' && e.peer != null) {
      _authenticatedPeers.update(
        e.peer!,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
      cameraHost = e.peer!;
    } else if (e.type == 'clientDisconnected' && e.peer != null) {
      final count = _authenticatedPeers[e.peer] ?? 0;
      if (count > 1) {
        _authenticatedPeers[e.peer!] = count - 1;
      } else {
        _authenticatedPeers.remove(e.peer);
      }
    } else if (e.type == 'state' && e.running == false) {
      _authenticatedPeers.clear();
    }
    _changed();
  }

  void receiverSnapshot(FtpStatus status) {
    _authenticatedPeers.clear();
    for (final peer in status.peers) {
      _authenticatedPeers.update(peer, (count) => count + 1, ifAbsent: () => 1);
    }
    if (status.peers.isNotEmpty) cameraHost = status.peers.first;
    _changed();
  }

  Future<void> initialize({bool reconnect = true}) async {
    await (_loading ??= _load());
    if (reconnect) await resume();
  }

  Future<void> prepareViewfinder() {
    if (_viewfinderPreparing != null) return _viewfinderPreparing!;
    final generation = _generation;
    late final Future<void> preparing;
    preparing =
        (() async {
          await initialize(reconnect: false);
          _check(generation);
          if (!paired) {
            final device = selectedDevice;
            if (device == null) throw StateError('请先选择并配对相机');
            if (busy) throw StateError('相机正在连接，请稍后重试');
            await connect(device, restore: true);
            _check(generation);
            if (!paired) throw StateError('请开启相机和蓝牙后重新连接');
          }
          await camera.prepareRemoteControl();
          _check(generation);
        })().whenComplete(() {
          if (identical(_viewfinderPreparing, preparing)) {
            _viewfinderPreparing = null;
          }
        });
    _viewfinderPreparing = preparing;
    return preparing;
  }

  Future<void> _load() async {
    try {
      final raw = await platform.readSecret(_profileKey);
      if (raw != null) {
        final m = jsonDecode(raw) as Map<String, dynamic>;
        if (m['deviceId'] is String && m['deviceName'] is String) {
          selectedDevice = SonyDevice(
            m['deviceId'] as String,
            m['deviceName'] as String,
          );
        }
        slot = m['slot'] as int?;
        ssid = m['ssid'] as String? ?? '';
        password = m['password'] as String? ?? '';
        serverHost = m['serverHost'] as String? ?? '';
        if (cameraHost.isEmpty) cameraHost = m['cameraHost'] as String? ?? '';
        usePhoneHotspot = m['usePhoneHotspot'] as bool? ?? usePhoneHotspot;
        _rememberedPair = m['paired'] == true;
        configured = m['configured'] == true;
        _apProfile = m['apProfile'] as String?;
        _ftpProfile = m['ftpProfile'] as String?;
        _autoReconnect = m['autoReconnect'] as bool? ?? configured;
      }
      _changed();
    } catch (_) {
      error = '上次相机连接未能恢复，请打开相机后重试';
      _changed();
    }
  }

  Future<void> resume() async {
    if (_disposed ||
        busy ||
        paired ||
        !configured ||
        !_autoReconnect ||
        selectedDevice == null) {
      return;
    }
    final now = DateTime.now();
    if (_lastReconnect != null &&
        now.difference(_lastReconnect!) < const Duration(seconds: 15)) {
      return;
    }
    _lastReconnect = now;
    await connect(selectedDevice!, restore: true);
    if (paired && !_disposed && !ftpAuthenticated) await configure();
  }

  Future<void> _save() => platform.writeSecret(
    _profileKey,
    jsonEncode({
      'deviceId': selectedDevice?.id,
      'deviceName': selectedDevice?.name,
      'slot': slot,
      'ssid': ssid,
      'password': password,
      'serverHost': serverHost,
      'cameraHost': cameraHost,
      'usePhoneHotspot': usePhoneHotspot,
      'paired': _rememberedPair,
      'configured': configured,
      'autoReconnect': _autoReconnect,
      'apProfile': _apProfile,
      'ftpProfile': _ftpProfile,
    }),
  );

  Future<void> _run(Future<void> Function(int) operation) async {
    if (busy || _disposed) return;
    busy = true;
    error = null;
    final generation = _generation;
    _changed();
    try {
      await operation(generation);
    } catch (e) {
      if (!_disposed && generation == _generation) {
        error = '操作未完成：${e.toString()}';
      }
    } finally {
      busy = false;
      _changed();
    }
  }

  void _check(int generation) {
    if (_disposed || generation != _generation) throw StateError('操作已取消');
  }

  Future<void> scan() => _run((generation) async {
    final found = await camera.scan();
    _check(generation);
    devices
      ..clear()
      ..addAll(found);
    _changed();
  });

  Future<void> connect(SonyDevice device, {bool restore = false}) => _run((
    generation,
  ) async {
    _clearSlotApproval();
    final sameDevice = selectedDevice?.id == device.id;
    if (!sameDevice) {
      slot = null;
      configured = false;
      _rememberedPair = false;
      _apProfile = null;
      _ftpProfile = null;
    }
    selectedDevice = device;
    await camera.connect(device, previouslyPaired: restore && _rememberedPair);
    _check(generation);
    _rememberedPair = true;
    if (!selectedSlotExists ||
        (selectedSlotName!.isNotEmpty &&
            selectedSlotName!.toLowerCase() != 'dapple')) {
      slot = safeSlot(camera.slots);
    }
    if (selectedSlotName?.toLowerCase() != 'dapple') {
      _ftpProfile = null;
      configured = false;
    }
    await _save();
  });

  Future<void> configure({bool force = false}) => _run((generation) async {
    if (!paired) throw StateError('请先连接并配对相机');
    if (!selectedSlotExists) throw StateError('请选择一个相机上的服务器设置');
    if (slotNeedsConfirmation) {
      throw StateError('请先确认覆盖服务器 $slot · $selectedSlotName');
    }
    var acquiredHotspot = false, acquiredReceiver = false;
    final hadHotspot = hotspotOwned;
    try {
      if (usePhoneHotspot) {
        final hotspot = await platform.createHotspot();
        acquiredHotspot = !hadHotspot;
        hotspotOwned = true;
        _check(generation);
        ssid = hotspot['ssid'] as String? ?? '';
        password = hotspot['password'] as String? ?? '';
        serverHost = hotspot['ip'] as String? ?? '';
      }
      if (ssid.trim().isEmpty) throw StateError('请输入相机要连接的热点或 Wi-Fi 名称');
      await _save();
      _check(generation);
      final apProfile = jsonEncode([ssid, password]);
      if (force || apProfile != _apProfile) {
        await camera.configureAccessPoint(ssid: ssid, password: password);
        _check(generation);
        _apProfile = apProfile;
        await _save();
      }
      _check(generation);
      final receiver = await startReceiver();
      acquiredReceiver = receiver.newlyStarted;
      _check(generation);
      if (!usePhoneHotspot || serverHost.isEmpty) serverHost = receiver.host;
      final host = InternetAddress.tryParse(serverHost);
      if (host == null ||
          host.type != InternetAddressType.IPv4 ||
          host.isLoopback ||
          host.isLinkLocal) {
        throw StateError('还没有可用的 Wi-Fi 或热点地址');
      }
      final ftpProfile = jsonEncode([
        slot,
        serverHost,
        receiver.port,
        receiver.user,
        receiver.password,
      ]);
      if (force || ftpProfile != _ftpProfile) {
        await camera.configureFtp(
          SonyFtpSettings(
            slot: slot!,
            host: serverHost,
            port: receiver.port,
            user: receiver.user,
            password: receiver.password,
          ),
        );
        _check(generation);
        _ftpProfile = ftpProfile;
      }
      _check(generation);
      configured = true;
      _autoReconnect = true;
      await _save();
    } finally {
      if (_disposed || generation != _generation) {
        if (acquiredReceiver) await stopReceiver?.call();
        if (acquiredHotspot) {
          await platform.releaseHotspot();
          hotspotOwned = false;
        }
      }
    }
  });

  Future<void> disconnect() async {
    _generation++;
    _clearSlotApproval();
    await camera.disconnect();
    _changed();
  }

  Future<void> stop() async {
    _generation++;
    _clearSlotApproval();
    _autoReconnect = false;
    try {
      await camera.disconnect();
    } finally {
      try {
        await stopReceiver?.call();
      } finally {
        await platform.releaseHotspot();
        hotspotOwned = false;
        _authenticatedPeers.clear();
        _changed();
        if (_loading != null) await _save();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    unawaited(_cameraSub.cancel());
    unawaited(_ftpSub?.cancel());
    unawaited(camera.dispose().catchError((Object _) {}));
    unawaited(platform.releaseHotspot().catchError((Object _) {}));
    super.dispose();
  }
}
