import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;

import '../services/ftp_ingest.dart';
import '../services/sony/sony_controller.dart';
import '../services/sony/sony_protocol.dart';

class SonyPreparationFailure extends StateError {
  SonyPreparationFailure(this.userMessage) : super(userMessage);
  final String userMessage;
}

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

class SonyViewfinderNetworkSession {
  SonyViewfinderNetworkSession({
    required this.sourceAddress,
    this.cameraHost,
    required this.release,
    this.networkLost = const Stream<void>.empty(),
  });
  final String? sourceAddress, cameraHost;
  final Stream<void> networkLost;
  final Future<void> Function() release;
  Future<void>? _closing;
  Future<void> close() => _closing ??= release();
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
    _networkSub = this.platform.events.listen(_networkEvent);
    if (initialReceiverStatus != null) receiverSnapshot(initialReceiverStatus);
  }

  final ChannelSonyCameraPlatform platform;
  final Future<SonyReceiverInfo> Function() startReceiver;
  final Future<void> Function()? stopReceiver;
  late final SonyController camera;
  late final StreamSubscription<SonyPhase> _cameraSub;
  StreamSubscription<FtpEvent>? _ftpSub;
  StreamSubscription<Map<dynamic, dynamic>>? _networkSub;
  int _viewfinderNetworkGeneration = 0;
  int? _viewfinderNetworkOwner, _nativeWifiOwner;
  String? _nativeWifiLeaseId;
  Future<void> _cameraWifiRelease = Future<void>.value();
  Future<void>? _cameraPreparationDone;
  Completer<void>? _activeNetworkLost;
  int _cameraWifiReleasePending = 0;
  final Set<String> _lostNetworkLeases = {};
  bool receiverPausedForViewfinder = false;
  bool get cameraWifiInUse =>
      _nativeWifiOwner != null || _cameraWifiReleasePending > 0;

  void _networkEvent(Map<dynamic, dynamic> event) {
    if (event['type'] != 'networkLost' || event['leaseId'] is! String) return;
    final id = event['leaseId'] as String;
    if (_lostNetworkLeases.length >= 16) {
      _lostNetworkLeases.remove(_lostNetworkLeases.first);
    }
    _lostNetworkLeases.add(id);
    if (id == _nativeWifiLeaseId && _activeNetworkLost?.isCompleted == false) {
      _activeNetworkLost!.complete();
    }
  }

  Future<void> _releaseViewfinderNetwork(int owner) async {
    if (_viewfinderNetworkOwner == owner) _viewfinderNetworkOwner = null;
    if (_nativeWifiOwner != owner) return;
    final leaseId = _nativeWifiLeaseId;
    _cameraWifiReleasePending++;
    _nativeWifiOwner = null;
    _nativeWifiLeaseId = null;
    _activeNetworkLost = null;
    final releasing = _cameraWifiRelease
        .then((_) => platform.releaseCameraWifi(leaseId: leaseId))
        .whenComplete(() {
          _cameraWifiReleasePending--;
          _changed();
        });
    _cameraWifiRelease = releasing.catchError((Object _) {});
    await releasing;
  }

  Future<SonyViewfinderNetworkSession> openViewfinderNetwork({
    required bool direct,
    required Future<void> cancelled,
  }) async {
    final owner = ++_viewfinderNetworkGeneration, generation = _generation;
    var wasCancelled = false, returned = false;
    unawaited(
      cancelled.then((_) {
        wasCancelled = true;
        if (!returned) {
          unawaited(_releaseViewfinderNetwork(owner).catchError((Object _) {}));
        }
      }),
    );
    void check() {
      _check(generation);
      if (wasCancelled || owner != _viewfinderNetworkGeneration) {
        throw SonyPreparationFailure('取景连接已取消。');
      }
    }

    Future<T> wait<T>(Future<T> work) => Future.any<T>([
      work,
      cancelled.then<T>((_) => throw SonyPreparationFailure('取景连接已取消。')),
    ]);
    try {
      final previous = _viewfinderNetworkOwner;
      if (previous != null) await wait(_releaseViewfinderNetwork(previous));
      await wait(_cameraWifiRelease);
      check();
      _viewfinderNetworkOwner = owner;
      if (!direct) {
        await wait(initialize(reconnect: false));
        check();
        await wait(_waitForIdle(generation));
        check();
        if (!paired) {
          final device = selectedDevice;
          if (device == null) throw SonyPreparationFailure('请先选择并配对相机。');
          await wait(connect(device, restore: true));
          check();
          if (!paired) {
            throw _lastFailure ?? SonyPreparationFailure('请唤醒相机并开启蓝牙。');
          }
        }
        final addresses = await wait(platform.networkAddresses());
        check();
        final usable = [
          for (final row in addresses)
            if (row['iface'] is String && row['ip'] is String)
              FtpAddress(
                row['iface'] as String,
                row['ip'] as String,
                hotspot: row['hotspot'] as bool?,
              ),
        ].where((address) => address.isUsable).toList();
        final current =
            usable.where((address) => address.ip == serverHost).firstOrNull ??
            preferredAddress(usable);
        if (current == null) {
          throw SonyPreparationFailure('当前没有可用的共同 Wi-Fi。请先让手机和相机连接同一 Wi-Fi。');
        }
        await wait(camera.prepareRemoteControl());
        check();
        returned = true;
        // A phone can keep upstream Wi-Fi and its own hotspot at the same time.
        // Interface names/order cannot identify the camera's network. Unless a
        // live authenticated peer or our owned hotspot proves the route, let
        // SSDP use every Wi-Fi interface rather than pinning the upstream one.
        final verifiedRoute =
            current.ip == serverHost && (ftpAuthenticated || hotspotOwned);
        return SonyViewfinderNetworkSession(
          sourceAddress: usable.length == 1 || verifiedRoute
              ? current.ip
              : null,
          cameraHost: current.ip == serverHost && ftpAuthenticated
              ? cameraHost
              : null,
          release: () => _releaseViewfinderNetwork(owner),
        );
      }
      _nativeWifiOwner = owner;
      await wait(initialize(reconnect: false));
      check();
      await wait(_waitForIdle(generation));
      check();
      final earlierPreparation = _cameraPreparationDone;
      if (earlierPreparation != null) await wait(earlierPreparation);
      if (!paired) {
        final device = selectedDevice;
        if (device == null) throw SonyPreparationFailure('请先选择并配对相机。');
        await wait(connect(device, restore: true));
        check();
        if (!paired) {
          throw _lastFailure ?? SonyPreparationFailure('请唤醒相机并开启蓝牙。');
        }
      }
      receiverPausedForViewfinder = true;
      _runtimeConfigured = false;
      _autoReconnect = false;
      await wait(stopReceiver?.call() ?? Future<void>.value());
      check();
      _authenticatedPeers.clear();
      await wait(platform.releaseHotspot());
      hotspotOwned = false;
      check();
      await wait(_save());
      check();
      _changed();
      final preparation = camera.prepareCameraAccessPoint(cancelled: cancelled);
      _cameraPreparationDone = preparation.then<void>(
        (_) {},
        onError: (Object _) {},
      );
      final ap = await wait(preparation);
      check();
      final joined = await wait(
        platform
            .joinCameraWifi(
              ssid: ap.ssid,
              password: ap.password,
              bssid: ap.bssid,
            )
            .timeout(const Duration(seconds: 50)),
      );
      check();
      final source = joined['ip'] as String?,
          peer = joined['cameraHost'] as String?;
      final ip = source == null ? null : InternetAddress.tryParse(source);
      if (ip == null ||
          ip.type != InternetAddressType.IPv4 ||
          ip.isLoopback ||
          ip.isLinkLocal ||
          ip.rawAddress[0] == 0 ||
          ip.rawAddress[0] >= 224) {
        throw SonyPreparationFailure('相机 Wi-Fi 尚未取得可用地址，请重新连接。');
      }
      _nativeWifiLeaseId = joined['leaseId'] as String?;
      if (_nativeWifiLeaseId != null &&
          _lostNetworkLeases.contains(_nativeWifiLeaseId)) {
        throw SonyPreparationFailure('相机 Wi-Fi 已断开，请重新连接。');
      }
      final lost = Completer<void>();
      _activeNetworkLost = lost;
      returned = true;
      _changed();
      return SonyViewfinderNetworkSession(
        sourceAddress: source,
        cameraHost: peer,
        networkLost: lost.future.asStream(),
        release: () => _releaseViewfinderNetwork(owner),
      );
    } catch (failure) {
      await _releaseViewfinderNetwork(owner);
      throw _safeFailure(failure, direct ? 'camera_wifi' : 'network');
    }
  }

  static const _profileKey = 'sony.alpha7rv.profile.v1';
  final List<SonyDevice> devices = [];
  SonyDevice? selectedDevice;
  int? slot;
  String ssid = '', password = '', serverHost = '', cameraHost = '';
  bool usePhoneHotspot, busy = false, configured = false, hotspotOwned = false;
  bool _rememberedPair = false, _disposed = false, _autoReconnect = false;
  Future<void>? _loading;
  Future<void>? _viewfinderPreparing;
  Completer<void>? _operationDone;
  bool _runtimeConfigured = false;
  String _operationStage = 'bluetooth';
  SonyPreparationFailure? _lastFailure;

  static SonyPreparationFailure _safeFailure(Object failure, String stage) {
    if (failure is SonyPreparationFailure) return failure;
    if (failure is SonyApConfigurationFailure) {
      return SonyPreparationFailure(failure.userMessage);
    }
    if (stage == 'network') {
      final code = failure is PlatformException ? failure.code : '';
      return SonyPreparationFailure(switch (code) {
        'hotspot_unsupported' =>
          'Dapple 没能自动开启手机热点。请在手机设置中开启“个人热点”，然后关闭本页“自动开启手机热点”，保存一次名称和密码。',
        'hotspot_configuration' => '没能读取上次保存的热点信息。请重新保存手机热点的名称和密码。',
        'hotspot' => '手机热点连接没有建立。请确认手机“个人热点”已开启，再重试。',
        'permission' => '手机热点权限未获允许。请在系统设置中允许附近 Wi-Fi 权限。',
        _ => '相机还没连上手机。请确认手机热点已开启，再重试。',
      });
    }
    if (stage == 'camera_wifi') {
      return SonyPreparationFailure(
        '相机直连 Wi-Fi 未能就绪。请唤醒相机，允许系统连接相机 Wi-Fi 后重试。',
      );
    }
    return SonyPreparationFailure(switch (stage) {
      'access_point' => '相机未能保存 Wi-Fi 设置。请检查相机的接入点设置。',
      'ftp' => '照片接收配置未完成。请检查相机 FTP 设置。',
      'remote' => '相机当前不允许手机遥控。请退出相机的其他连接或遥控状态后重试。',
      _ => '相机蓝牙连接未完成。请唤醒相机并确认蓝牙已开启。',
    });
  }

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
    if (receiverPausedForViewfinder) return '照片接收已暂停；需要收图时请到连接设置恢复。';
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
          var stage = 'bluetooth';
          try {
            await initialize(reconnect: false);
            _check(generation);
            await _waitForIdle(generation);
            if (!paired) {
              final device = selectedDevice;
              if (device == null) throw SonyPreparationFailure('请先选择并配对相机。');
              await connect(device, restore: true);
              _check(generation);
              if (!paired) {
                throw _lastFailure ?? SonyPreparationFailure('请开启相机和蓝牙后重新连接。');
              }
            }
            stage = 'network';
            final localAddress = await _hasLocalServerAddress();
            _check(generation);
            if (!_runtimeConfigured ||
                (usePhoneHotspot && !hotspotOwned) ||
                !localAddress) {
              await _waitForIdle(generation);
              debugPrint(
                'SonyConnection stage=viewfinder_network result=restoring',
              );
              await configure();
              _check(generation);
              if (!_runtimeConfigured) {
                throw _lastFailure ?? SonyPreparationFailure('无线接收网络未能恢复。');
              }
            }
            if ((usePhoneHotspot && !hotspotOwned) ||
                !await _hasLocalServerAddress()) {
              throw SonyPreparationFailure(
                '当前没有可用的相机 Wi-Fi 或热点接口。请检查手机热点或共同 Wi-Fi。',
              );
            }
            debugPrint('SonyConnection stage=viewfinder_network result=ready');
            stage = 'remote';
            await camera.prepareRemoteControl();
            _check(generation);
          } catch (failure) {
            throw _safeFailure(failure, stage);
          }
        })().whenComplete(() {
          if (identical(_viewfinderPreparing, preparing)) {
            _viewfinderPreparing = null;
          }
        });
    _viewfinderPreparing = preparing;
    return preparing;
  }

  Future<void> _waitForIdle(int generation) async {
    while (busy) {
      final operation = _operationDone;
      if (operation == null) throw StateError('相机操作尚未完成');
      await operation.future;
      _check(generation);
      if (error != null) {
        throw _lastFailure ?? SonyPreparationFailure('上一次相机连接或配置未完成，请重试。');
      }
    }
  }

  Future<bool> _hasLocalServerAddress() async {
    if (serverHost.isEmpty) return false;
    final addresses = await platform.networkAddresses();
    return addresses.any(
      (entry) =>
          entry['ip'] == serverHost &&
          entry['iface'] is String &&
          FtpAddress(
            entry['iface'] as String,
            entry['ip'] as String,
            hotspot: entry['hotspot'] as bool?,
          ).isUsable,
    );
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
        receiverPausedForViewfinder =
            m['receiverPausedForViewfinder'] as bool? ?? false;
      }
      _changed();
    } catch (_) {
      error = '上次相机连接未能恢复，请打开相机后重试';
      _changed();
    }
  }

  Future<void> resume() async {
    if (_disposed ||
        _viewfinderNetworkOwner != null ||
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
      'receiverPausedForViewfinder': receiverPausedForViewfinder,
      'autoReconnect': _autoReconnect,
      'apProfile': _apProfile,
      'ftpProfile': _ftpProfile,
    }),
  );

  Future<void> _run(
    Future<void> Function(int) operation, {
    String stage = 'bluetooth',
    bool invalidateConfiguration = false,
  }) async {
    if (busy || _disposed) return;
    busy = true;
    final operationDone = Completer<void>();
    _operationDone = operationDone;
    error = null;
    _lastFailure = null;
    _operationStage = stage;
    final generation = _generation;
    _changed();
    try {
      await operation(generation);
    } catch (e) {
      if (!_disposed && generation == _generation) {
        if (invalidateConfiguration) configured = false;
        _lastFailure = _safeFailure(e, _operationStage);
        error = _lastFailure!.userMessage;
      }
    } finally {
      busy = false;
      if (identical(_operationDone, operationDone)) _operationDone = null;
      operationDone.complete();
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
    _runtimeConfigured = false;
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

  Future<void> configure({bool force = false}) => _run(
    (generation) async {
      if (cameraWifiInUse) {
        throw SonyPreparationFailure('相机直连正在使用 Wi-Fi，请先停止取景，再恢复照片接收。');
      }
      _runtimeConfigured = false;
      configured = false;
      if (!paired) throw SonyPreparationFailure('请先连接并配对相机。');
      if (!selectedSlotExists) throw SonyPreparationFailure('请选择一个相机上的服务器设置。');
      if (slotNeedsConfirmation) {
        throw SonyPreparationFailure('请先确认覆盖所选相机服务器设置。');
      }
      var acquiredHotspot = false, acquiredReceiver = false;
      final hadHotspot = hotspotOwned;
      final previousServerHost = serverHost, previousCameraHost = cameraHost;
      try {
        if (usePhoneHotspot) {
          final hotspot = await platform.createHotspot();
          acquiredHotspot = !hadHotspot;
          hotspotOwned = true;
          _check(generation);
          ssid = hotspot['ssid'] as String? ?? '';
          password = hotspot['password'] as String? ?? '';
          serverHost = hotspot['ip'] as String? ?? '';
          if (serverHost != previousServerHost &&
              cameraHost == previousCameraHost) {
            cameraHost = '';
            _authenticatedPeers.clear();
          }
        }
        if (ssid.trim().isEmpty) {
          throw SonyPreparationFailure('请输入相机要连接的热点或 Wi-Fi 名称。');
        }
        await _save();
        _check(generation);
        final apProfile = jsonEncode([ssid, password]);
        if (force || apProfile != _apProfile) {
          _operationStage = 'access_point';
          await camera.configureAccessPoint(ssid: ssid, password: password);
          _check(generation);
          _apProfile = apProfile;
          await _save();
        }
        _check(generation);
        _operationStage = 'ftp';
        final receiver = await startReceiver();
        acquiredReceiver = receiver.newlyStarted;
        _check(generation);
        if (!usePhoneHotspot || serverHost.isEmpty) serverHost = receiver.host;
        if (serverHost != previousServerHost &&
            cameraHost == previousCameraHost) {
          cameraHost = '';
          _authenticatedPeers.clear();
        }
        final host = InternetAddress.tryParse(serverHost);
        if (host == null ||
            host.type != InternetAddressType.IPv4 ||
            host.isLoopback ||
            host.isLinkLocal) {
          throw SonyPreparationFailure('还没有可用的 Wi-Fi 或热点地址。请检查手机网络连接。');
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
        receiverPausedForViewfinder = false;
        await _save();
        _runtimeConfigured = true;
      } finally {
        if (_disposed || generation != _generation) {
          if (acquiredReceiver) await stopReceiver?.call();
          if (acquiredHotspot) {
            await platform.releaseHotspot();
            hotspotOwned = false;
          }
        }
      }
    },
    stage: 'network',
    invalidateConfiguration: true,
  );

  Future<void> disconnect() async {
    _generation++;
    _clearSlotApproval();
    await camera.disconnect();
    _changed();
  }

  Future<void> stop() async {
    final networkOwner = _viewfinderNetworkOwner;
    if (networkOwner != null) await _releaseViewfinderNetwork(networkOwner);
    _generation++;
    _runtimeConfigured = false;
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
    unawaited(_networkSub?.cancel());
    final networkOwner = _viewfinderNetworkOwner;
    if (networkOwner != null) {
      unawaited(
        _releaseViewfinderNetwork(networkOwner).catchError((Object _) {}),
      );
    }
    unawaited(camera.dispose().catchError((Object _) {}));
    unawaited(platform.releaseHotspot().catchError((Object _) {}));
    super.dispose();
  }
}
