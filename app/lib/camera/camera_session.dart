import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'camera_failure.dart';
import 'camera_state.dart';
import 'ftp_provisioning.dart';
import 'net/camera_route.dart';
import 'net/cancellation.dart';
import 'net/network_platform.dart';
import 'net/ssdp.dart';
import 'net/wifi_lease.dart';
import 'receiver/receiver.dart';
import 'sony/ble/sony_ble.dart';
import 'sony/secret_store.dart';
import 'sony/sony_description.dart';
import 'sony/sony_profile.dart';

export 'camera_failure.dart' show SonyPreparationFailure;
export 'camera_state.dart';
export 'receiver/receiver.dart' show ReceiverInfo;

part 'camera_session_profile.dart';
part 'camera_session_receive.dart';
part 'camera_session_setup.dart';
part 'camera_session_viewfinder.dart';

/// The camera link as one object: composes Bluetooth ([SonyBle]), camera Wi-Fi
/// and hotspot leases ([WifiLeases]), route resolution ([RouteResolver]) and
/// the photo receiver ([PhotoReceiver]). Screens depend on this class and on
/// [CameraState] only.
class CameraSession extends ChangeNotifier {
  CameraSession({
    required this.camera,
    required this.leases,
    required this.resolver,
    required this.receiver,
    required this.profiles,
    this.manualHost,
    this.receiverEnabled,
    bool? automaticHotspot,
  }) : usePhoneHotspot = automaticHotspot ?? Platform.isAndroid {
    provisioner = FtpProvisioner(ble: camera, resolver: resolver);
    _cameraSub = camera.changes.listen((_) {
      if (!camera.paired) {
        _clearSlotApproval();
        _route = null;
      }
      _changed();
    });
    receiver.addListener(_onReceiver);
    _addressSub = resolver.network.changes.listen(
      (_) => unawaited(_resyncReceiverAddress()),
    );
    _lostSub = leases.activeLost.listen((_) => _route = null);
    _leaseSub = leases.changes.listen((_) => _changed());
    _onReceiver();
  }

  /// Production wiring: native Bluetooth/secret/network channels and the
  /// [receiver] the app already owns.
  factory CameraSession.production({
    required PhotoReceiver receiver,
    bool Function()? receiverEnabled,
    NetworkPlatform platform = const ChannelNetworkPlatform(),
  }) {
    final profiles = SonyProfileStore(const ChannelSecretStore());
    final ports = _SessionPorts(profiles);
    final resolver = RouteResolver(
      network: receiver.network,
      discovery: SsdpDiscovery(
        network: receiver.network,
        validate: SonyDescription.check,
        trace: _traceSsdp,
      ),
      ports: ports,
      validate: SonyDescription.check,
    );
    return ports.session = CameraSession(
      camera: SonyBle(const ChannelSonyGatt()),
      leases: WifiLeases(platform),
      resolver: resolver,
      receiver: receiver,
      profiles: profiles,
      receiverEnabled: receiverEnabled,
    );
  }

  static void _traceSsdp(String stage, [String detail = '']) =>
      debugPrint('SonyDiscovery stage=$stage${detail.isEmpty ? '' : ' $detail'}');

  final SonyBle camera;
  final WifiLeases leases;
  final RouteResolver resolver;
  final PhotoReceiver receiver;
  final SonyProfileStore profiles;
  late final FtpProvisioner provisioner;
  final bool Function()? receiverEnabled;
  String? manualHost;

  late final StreamSubscription<SonyPhase> _cameraSub;
  late final StreamSubscription<void> _addressSub, _lostSub, _leaseSub;

  // ---------------------------------------------------------------- state
  final List<SonyDevice> devices = [];
  SonyDevice? selectedDevice;
  int? slot;
  String ssid = '', password = '', serverHost = '', cameraHost = '';
  bool usePhoneHotspot, busy = false, configured = false, hotspotOwned = false;
  bool receiverPausedForViewfinder = false;
  String? error;
  SonyViewfinderPhase viewfinderPhase = SonyViewfinderPhase.idle;
  String? viewfinderError;

  bool _receiveEnabled = false;
  bool _rememberedPair = false, _disposed = false, _autoReconnect = false;
  CameraRoute? _route;
  Future<void>? _connectingWorkflow, _loading;
  Completer<void>? _operationDone;
  String _operationStage = 'bluetooth';
  SonyPreparationFailure? _lastFailure;
  DateTime? _lastReconnect, _lastAddressResync;
  String? _apProfile, _ftpProfile;
  Future<void>? _addressResync;
  Object? _viewfinderOwner;
  Object? _vfOwner, _vfLatest;
  Future<void>? _cameraPreparationDone;
  int? _approvedSlot;
  String? _approvedSlotName;

  /// Cancelled and replaced when the link is torn down: everything started
  /// under the old scope fails its next [_check].
  Cancellation _scope = Cancellation();
  Cancellation? _routeCancel;
  Future<CameraRoute>? _resolving;
  Cancellation? _resolvingScope;

  /// Peers present when the route last changed; they belong to an old server
  /// address and no longer count as logged in.
  List<String> _staleLogins = [];

  CameraRoute? get route => _route;
  bool get paired => camera.paired;
  bool get connectionBusy => busy || _connectingWorkflow != null;
  bool get cameraWifiInUse => leases.inUse;
  bool get networkConnected => _route != null || ftpAuthenticated;
  bool get automaticReceiveEnabled => receiverEnabled?.call() ?? _receiveEnabled;

  List<String> get authenticatedPeers {
    final live = [...receiver.state.peers.where(_usablePeer)];
    for (final stale in _staleLogins) {
      live.remove(stale);
    }
    return live;
  }

  bool get ftpAuthenticated => authenticatedPeers.isNotEmpty;

  // The workflows live in the part files; these four stay real members so the
  // screens' test doubles can replace them.
  Future<void> connect(SonyDevice device, {bool restore = false}) =>
      _connect(device, restore: restore);
  Future<void> connectAndReceive() => _connectAndReceive();
  Future<void> setAutomaticReceive(bool enabled) => _setAutomaticReceive(enabled);
  Future<SonyViewfinderNetworkSession> openViewfinderNetwork({
    required bool direct,
    required Future<void> cancelled,
  }) => _openViewfinderNetwork(direct: direct, cancelled: cancelled);

  /// The whole link as one immutable snapshot.
  CameraState get state {
    if (error != null) {
      return CameraFailed(
        stage: _operationStage,
        message: error!,
        action: CameraAction.retry,
      );
    }
    if (viewfinderPhase != SonyViewfinderPhase.idle) {
      return CameraViewing(viewfinderPhase);
    }
    if (connectionBusy) {
      return camera.phase == SonyPhase.pairing
          ? const CameraPairing()
          : CameraConnecting(_operationStage);
    }
    if (!paired) return CameraUnpaired(hasCamera: selectedDevice != null);
    return CameraReady(
      route: _route,
      receiving: ftpAuthenticated || (receiver.running && configured),
      configured: configured,
    );
  }

  String get status {
    if (error != null) return error!;
    if (receiverPausedForViewfinder) return '照片接收已暂停；需要收图时请到连接设置恢复。';
    if (ftpAuthenticated) return '相机已登录，等待照片';
    if (configured && paired && !busy) return '配置已保存，等待相机登录';
    return phaseStatus(camera.phase, hasSelectedDevice: selectedDevice != null);
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void _check(Cancellation scope) {
    if (_disposed || scope.isCancelled) throw StateError('操作已取消');
  }

  static bool _usablePeer(String? peer) {
    final address = peer == null ? null : InternetAddress.tryParse(peer);
    return address != null &&
        address.type == InternetAddressType.IPv4 &&
        !address.isLoopback &&
        !address.isLinkLocal;
  }

  void _forgetLogins() =>
      _staleLogins = [...receiver.state.peers.where(_usablePeer)];

  void _onReceiver() {
    final peers = receiver.state.peers;
    if (peers.isEmpty) _staleLogins = [];
    final live = authenticatedPeers;
    if (live.isNotEmpty) cameraHost = live.last;
    _changed();
  }

  // ------------------------------------------------------------- viewfinder
  void reportViewfinderPhase(
    SonyViewfinderPhase phase, {
    Object? owner,
    String? error,
  }) {
    if (phase == SonyViewfinderPhase.connecting) _viewfinderOwner = owner;
    if (!identical(owner, _viewfinderOwner)) return;
    viewfinderPhase = phase;
    viewfinderError = error;
    _changed();
  }

  /// A reachability report from the live view: remembered only when no
  /// service-verified route exists yet.
  void recordCameraNetwork(String peer, String source) {
    final local = InternetAddress.tryParse(source);
    final remote = InternetAddress.tryParse(peer);
    if (local == null ||
        remote == null ||
        local.isLoopback ||
        local.isLinkLocal ||
        local.type != InternetAddressType.IPv4 ||
        remote.isLoopback ||
        // The camera's own address is never a local source address.
        local.address == remote.address) {
      return;
    }
    if (serverHost.isNotEmpty && serverHost != source) _forgetLogins();
    _route ??= CameraRoute(
      cameraHost: peer,
      localAddress: source,
      descriptionUrl: Uri.parse('http://$peer:64321/dd.xml'),
      source: RouteSource.ssdp,
    );
    cameraHost = peer;
    _changed();
  }

  Future<void> rememberCameraRoute(CameraRoute route) async {
    final scope = _scope;
    final deviceId = selectedDevice?.id;
    await initialize(reconnect: false);
    _check(scope);
    if (selectedDevice?.id != deviceId) throw StateError('相机已更换');
    cameraHost = route.cameraHost;
    await _save();
  }

  void _recordRoute(CameraRoute route) {
    if (serverHost.isNotEmpty && serverHost != route.localAddress) {
      _forgetLogins();
    }
    _route = route;
    cameraHost = route.cameraHost;
    _changed();
  }

  /// Shared by concurrent callers of one scope: identity check over BLE, then
  /// manual -> saved host -> SSDP.
  Future<CameraRoute> _resolveNetwork() {
    if (_resolving != null && identical(_resolvingScope, _scope)) {
      return _resolving!;
    }
    final scope = _scope;
    final deviceId = selectedDevice?.id;
    void checkValid() {
      _check(scope);
      if (selectedDevice?.id != deviceId) throw StateError('相机已更换');
    }

    _resolvingScope = scope;
    _routeCancel?.cancel();
    final cancellation = Cancellation();
    _routeCancel = cancellation;
    late final Future<CameraRoute> resolving;
    resolving = (() async {
      final uuid = await camera.readCameraUuid();
      _check(scope);
      await camera.prepareRemoteControl();
      _check(scope);
      final route = await resolver.resolve(
        expectedUdn: uuid,
        manualHost: manualHost,
        checkValid: checkValid,
        cancellation: cancellation,
      );
      checkValid();
      return route;
    })().whenComplete(() {
      cancellation.cancel();
      if (identical(_routeCancel, cancellation)) _routeCancel = null;
      if (identical(_resolving, resolving)) _resolving = null;
    });
    _resolving = resolving;
    return resolving;
  }

  // ---------------------------------------------------------------- teardown
  Future<void> disconnect() async {
    _route = null;
    _routeCancel?.cancel();
    _newScope();
    _clearSlotApproval();
    await camera.disconnect();
    _changed();
  }

  void _newScope() {
    _scope.cancel();
    _scope = Cancellation();
  }

  Future<void> stop() async {
    _route = null;
    _receiveEnabled = false;
    final owner = _vfOwner;
    if (owner != null) await _releaseViewfinderNetwork(owner);
    _routeCancel?.cancel();
    _newScope();
    _clearSlotApproval();
    _autoReconnect = false;
    try {
      await camera.disconnect();
    } finally {
      try {
        await receiver.setEnabled(false);
      } finally {
        await leases.releaseHotspot();
        hotspotOwned = false;
        _forgetLogins();
        _changed();
        if (_loading != null) await _save();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _routeCancel?.cancel();
    _scope.cancel();
    receiver.removeListener(_onReceiver);
    unawaited(_cameraSub.cancel());
    unawaited(_addressSub.cancel());
    unawaited(_lostSub.cancel());
    unawaited(_leaseSub.cancel());
    final owner = _vfOwner;
    if (owner != null) {
      unawaited(_releaseViewfinderNetwork(owner).catchError((Object _) {}));
    }
    unawaited(camera.dispose().catchError((Object _) {}));
    unawaited(leases.releaseHotspot().catchError((Object _) {}));
    super.dispose();
  }
}

/// Route persistence backed by the session's own profile.
class _SessionPorts implements RoutePorts {
  _SessionPorts(this.profiles);
  final SonyProfileStore profiles;
  late final CameraSession session;
  @override
  Future<String?> savedCameraHost() => profiles.savedCameraHost();
  @override
  Future<void> remember(CameraRoute route) => session.rememberCameraRoute(route);
  @override
  void trace(String stage, [String detail = '']) =>
      debugPrint('Sony network $stage${detail.isEmpty ? '' : ' $detail'}');
}
