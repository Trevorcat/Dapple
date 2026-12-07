import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'camera_state.dart';
import 'link/link_core.dart';
import 'link/receive_control.dart';
import 'link/setup_flow.dart';
import 'link/viewfinder_link.dart';
import 'net/camera_route.dart';
import 'net/network_platform.dart';
import 'net/ssdp.dart';
import 'net/wifi_lease.dart';
import 'receiver/receiver.dart';
import 'sony/ble/sony_ble.dart';
import 'sony/ptp/sony_liveview.dart';
import 'sony/ptp/sony_ssh.dart';
import 'sony/secret_store.dart';
import 'sony/sony_profile.dart';
import 'viewfinder/viewfinder_controller.dart';

export 'camera_failure.dart' show SonyPreparationFailure;
export 'camera_state.dart';
export 'receiver/receiver.dart' show ReceiverInfo;

/// The camera link as one object. It composes the collaborators that own the
/// parts of the link: [SetupFlow] (pairing and provisioning), [ReceiveControl]
/// (automatic receive) and [ViewfinderLink] (network for the live view), over
/// the shared [LinkCore]. Screens read [state] and call the commands here.
class CameraSession extends ChangeNotifier {
  CameraSession({
    required SonyBle camera,
    required WifiLeases leases,
    required RouteResolver resolver,
    required PhotoReceiver receiver,
    required SonyProfileStore profiles,
    String? manualHost,
    bool Function()? receiverEnabled,
    bool? automaticHotspot,
  }) {
    _core = LinkCore(
      camera: camera,
      leases: leases,
      resolver: resolver,
      receiver: receiver,
      profiles: profiles,
      manualHost: manualHost,
      notify: _changed,
    )..save = _save;
    _setup = SetupFlow(
      _core,
      phoneHotspot: automaticHotspot ?? Platform.isAndroid,
      onConfigured: () => _receive.onConfigured(),
    );
    _receive = ReceiveControl(_core, _setup, enabledOverride: receiverEnabled);
    _link = ViewfinderLink(_core, _setup, _receive, load: _load);
    _cameraSub = camera.changes.listen((_) {
      if (!camera.paired) {
        _setup.clearApproval();
        _core.route = null;
      }
      _changed();
    });
    receiver.addListener(_core.onReceiver);
    _addressSub = resolver.network.changes.listen(
      (_) => unawaited(_receive.resyncAddress(viewing: _link.active)),
    );
    _lostSub = leases.activeLost.listen((_) => _core.route = null);
    _leaseSub = leases.changes.listen((_) => _changed());
    _core.onReceiver();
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
        trace: (stage, [detail = '']) =>
            debugPrint('SonyDiscovery stage=$stage${detail.isEmpty ? '' : ' $detail'}'),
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

  late final LinkCore _core;
  late final SetupFlow _setup;
  late final ReceiveControl _receive;
  late final ViewfinderLink _link;
  late final StreamSubscription<SonyPhase> _cameraSub;
  late final StreamSubscription<void> _addressSub, _lostSub, _leaseSub;
  Future<void>? _loading;
  bool _directViewfinder = false, _disposed = false;

  /// The collaborators, for tests only; screens never see them.
  @visibleForTesting
  ({LinkCore core, SetupFlow setup, ReceiveControl receive, ViewfinderLink link}) get parts =>
      (core: _core, setup: _setup, receive: _receive, link: _link);

  // ---------------------------------------------------------------- state
  /// The whole link as one immutable snapshot.
  CameraState get state {
    final details = _details();
    if (_core.error != null) {
      return CameraFailed(
        details,
        stage: _core.stage,
        message: _core.error!,
        action: CameraAction.retry,
      );
    }
    if (_core.busy || _receive.workflow != null) {
      return _core.camera.phase == SonyPhase.pairing
          ? CameraPairing(details)
          : CameraConnecting(details, _core.stage);
    }
    if (!_setup.paired) {
      return CameraUnpaired(details, hasCamera: _core.device != null);
    }
    return CameraReady(
      details,
      route: _core.route,
      receiving: _receive.receiving,
      loggedIn: _core.loggedIn,
      viewing: _link.active,
    );
  }

  CameraDetails _details() => CameraDetails(
    cameraName: _core.device?.name,
    devices: [for (final d in _setup.devices) CameraDevice(d.id, d.name)],
    slots: _setup.slotList,
    slot: _setup.slot,
    slotNeedsConfirmation: _setup.slotNeedsConfirmation,
    ssid: _setup.ssid,
    password: _setup.password,
    serverHost: _setup.configured ? _core.serverHost : '',
    usePhoneHotspot: _setup.usePhoneHotspot,
    configured: _setup.configured,
    automaticReceive: _receive.enabled,
    receivePaused: _receive.pausedForViewfinder,
    paired: _setup.paired,
    cameraWifiInUse: _core.leases.inUse,
  );

  /// The live view or a camera-Wi-Fi lease holds the phone's Wi-Fi.
  bool get cameraWifiInUse => _core.leases.inUse;
  bool get directViewfinder => _directViewfinder;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  // ------------------------------------------------------------- commands
  Future<void> scan() => _setup.scan();
  Future<void> connect(CameraDevice device, {bool restore = false}) =>
      _setup.connect(SonyDevice(device.id, device.name), restore: restore);
  Future<void> connectAndReceive() => _receive.connectAndReceive();
  Future<void> setAutomaticReceive(bool on) => _receive.setAutomatic(on);
  Future<void> configure({bool force = false}) => _setup.configure(force: force);
  bool confirmSlotOverwrite(int slot, String name) =>
      _setup.confirmSlotOverwrite(slot, name);
  void chooseSlot(int? slot) => _setup.chooseSlot(slot);
  void setNetwork({String? ssid, String? password}) =>
      _setup.setNetwork(name: ssid, secret: password);
  void setUsePhoneHotspot(bool on) => _setup.setPhoneHotspot(on);
  void setDirectViewfinder(bool on) {
    _directViewfinder = on;
    _changed();
    unawaited(_save());
  }

  /// A fresh live view controller (not started). The caller disposes it.
  ViewfinderController openViewfinder() => ViewfinderController(
    ViewfinderDeps(
      openNetwork: (direct, cancelled) =>
          _link.open(direct: direct, cancelled: cancelled),
      createView: (cancelled) => SonyLiveView(
        timeout: const Duration(seconds: 30),
        secureTransport: (host) => openSonySecureRoute(
          host,
          _core.camera.platform,
          cancelled: cancelled,
        ),
      ),
      findDescription: (host, source, cancellation) =>
          _core.resolver.discovery.locate(
            cameraHost: host == null || host.isEmpty ? null : host,
            sourceAddress: source,
            cancellation: cancellation,
          ),
    ),
    direct: _directViewfinder,
  );

  // --------------------------------------------------------------- profile
  Future<void> initialize({bool reconnect = true}) async {
    await (_loading ??= _load());
    if (reconnect) await resume();
  }

  Future<void> resume() => _receive.resume(viewing: _link.active);

  Future<void> _load() async {
    try {
      final p = await _core.profiles.load();
      if (p != null) {
        _core.device = p.device ?? _core.device;
        _setup
          ..slot = p.slot
          ..ssid = p.ssid
          ..password = p.password
          ..usePhoneHotspot = p.usePhoneHotspot ?? _setup.usePhoneHotspot
          ..rememberedPair = p.paired
          ..configured = p.configured
          ..apProfile = p.apProfile
          ..ftpProfile = p.ftpProfile;
        _core.serverHost = p.serverHost;
        if (_core.cameraHost.isEmpty) _core.cameraHost = p.cameraHost;
        _receive
          ..autoReconnect = p.autoReconnect ?? p.configured
          ..pausedForViewfinder = p.receiverPausedForViewfinder;
        _directViewfinder = p.directViewfinder;
      }
      _changed();
    } catch (_) {
      _core.error = '上次相机连接未能恢复，请打开相机后重试';
      _changed();
    }
  }

  Future<void> _save() => _core.profiles.save(
    SonyProfile(
      device: _core.device,
      slot: _setup.slot,
      ssid: _setup.ssid,
      password: _setup.password,
      serverHost: _core.serverHost,
      cameraHost: _core.cameraHost,
      usePhoneHotspot: _setup.usePhoneHotspot,
      paired: _setup.rememberedPair,
      configured: _setup.configured,
      receiverPausedForViewfinder: _receive.pausedForViewfinder,
      autoReconnect: _receive.autoReconnect,
      apProfile: _setup.apProfile,
      ftpProfile: _setup.ftpProfile,
      directViewfinder: _directViewfinder,
    ),
  );

  Future<void> rememberRoute(CameraRoute route) async {
    final scope = _core.scope;
    final deviceId = _core.device?.id;
    await initialize(reconnect: false);
    _core.check(scope);
    if (_core.device?.id != deviceId) throw StateError('相机已更换');
    _core.cameraHost = route.cameraHost;
    await _save();
  }

  // ---------------------------------------------------------------- teardown
  Future<void> disconnect() async {
    _core.route = null;
    _core.cancelRoute();
    _core.newScope();
    _setup.clearApproval();
    await _core.camera.disconnect();
    _changed();
  }

  Future<void> stop() async {
    _core.route = null;
    _receive.reset();
    await _link.releaseAll();
    _core.cancelRoute();
    _core.newScope();
    _setup.clearApproval();
    try {
      await _core.camera.disconnect();
    } finally {
      try {
        await _core.receiver.setEnabled(false);
      } finally {
        await _core.leases.releaseHotspot();
        _setup.hotspotOwned = false;
        _core.forgetLogins();
        _changed();
        if (_loading != null) await _save();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _core.disposed = true;
    _core.cancelRoute();
    _core.scope.cancel();
    _core.receiver.removeListener(_core.onReceiver);
    unawaited(_cameraSub.cancel());
    unawaited(_addressSub.cancel());
    unawaited(_lostSub.cancel());
    unawaited(_leaseSub.cancel());
    unawaited(_link.releaseAll().catchError((Object _) {}));
    unawaited(_core.camera.dispose().catchError((Object _) {}));
    unawaited(_core.leases.releaseHotspot().catchError((Object _) {}));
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
  Future<void> remember(CameraRoute route) => session.rememberRoute(route);
  @override
  void trace(String stage, [String detail = '']) =>
      debugPrint('Sony network $stage${detail.isEmpty ? '' : ' $detail'}');
}
