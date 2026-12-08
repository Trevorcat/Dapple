import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'camera_state.dart';
import 'link_core.dart';
import 'receive_control.dart';
import 'setup_flow.dart';
import 'viewfinder_link.dart';
import '../net/camera_route.dart';
import '../net/network_platform.dart';
import '../net/ssdp.dart';
import '../net/wifi_lease.dart';
import '../receiver/receiver.dart';
import '../core/camera_driver.dart';
import '../core/camera_registry.dart';
import '../vendors/vendors.dart';
import '../core/secret_store.dart';
import '../net/trace.dart';
import 'paired_cameras.dart';
import '../viewfinder/viewfinder_controller.dart';

export 'camera_failure.dart' show CameraPreparationFailure;
export 'camera_state.dart';
export '../receiver/receiver.dart' show ReceiverInfo;

/// The camera link as one object. It composes the collaborators that own the
/// parts of the link: [SetupFlow] (pairing and provisioning), [ReceiveControl]
/// (automatic receive) and [ViewfinderLink] (network for the live view), over
/// the shared [LinkCore]. Screens read [state] and call the commands here.
class CameraSession extends ChangeNotifier {
  CameraSession({
    required CameraRegistry registry,
    required WifiLeases leases,
    required RouteResolver resolver,
    required PhotoReceiver receiver,
    required PairedCameraStore profiles,
    String? manualHost,
    bool Function()? receiverEnabled,
    bool? automaticHotspot,
  }) {
    _core = LinkCore(
      registry: registry,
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
    _cameraSubs = [
      for (final d in registry.drivers)
        d.changes.listen((_) {
          if (!d.paired) {
            _setup.clearApproval();
            _core.route = null;
          }
          _changed();
        }),
    ];
    receiver.addListener(_core.onReceiver);
    _addressSub = resolver.network.changes.listen(
      (_) => unawaited(_receive.resyncAddress(viewing: _link.active)),
    );
    _lostSub = leases.activeLost.listen((_) => _core.route = null);
    _leaseSub = leases.changes.listen((_) => _changed());
    _core.onReceiver();
  }

  /// Production wiring: native Bluetooth/secret channels, the app's one network [platform] and the
  /// [receiver] the app already owns.
  factory CameraSession.production({
    required PhotoReceiver receiver,
    bool Function()? receiverEnabled,
    required NetworkPlatform platform,
  }) {
    final profiles = PairedCameraStore(const ChannelSecretStore(), legacy: legacyProfiles);
    final registry = defaultCameraRegistry();
    final ports = _SessionPorts(profiles);
    final resolver = RouteResolver(
      network: receiver.network,
      discovery: SsdpDiscovery(
        network: receiver.network,
        validate: registry.checkDescription,
        identify: registry.identify,
        trace: (stage, [detail = '']) =>
            debugPrint('CameraDiscovery stage=$stage${detail.isEmpty ? '' : ' $detail'}'),
      ),
      ports: ports,
      validate: registry.checkDescription,
      identify: registry.identify,
    );
    return ports.session = CameraSession(
      registry: registry,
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
  late final List<StreamSubscription<void>> _cameraSubs;
  late final StreamSubscription<void> _addressSub, _lostSub, _leaseSub;
  Future<void>? _loading;
  bool _directViewfinder = false, _disposed = false;

  /// Whether the stored profile was read successfully. Until then (or after a
  /// failed read) nothing is written: the in-memory defaults would replace the
  /// profile that could not be read.
  bool _loadedOk = false;

  @visibleForTesting
  bool get profileLoaded => _loadedOk;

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
      return _core.driver.phase == DriverPhase.pairing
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
    brand: _core.driver.displayName,
    capabilities: _core.driver.capabilities,
    setupSteps: _core.driver.setupSteps,
    importGuide: _core.driver.importGuide,
    devices: List.unmodifiable(_setup.devices),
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

  /// A camera was chosen before (paired or not).
  bool get hasSelectedCamera => _core.device != null;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  // ------------------------------------------------------------- commands
  Future<void> scan() => _setup.scan();
  Future<void> connect(CameraDevice device, {bool restore = false}) =>
      _setup.connect(device, restore: restore);
  Future<void> connectAndReceive() => _receive.connectAndReceive();
  Future<void> setAutomaticReceive(bool on) => _receive.setAutomatic(on);
  Future<void> configure({bool force = false}) => _setup.configure(force: force);
  bool confirmSlotOverwrite(int slot, String name) =>
      _setup.confirmSlotOverwrite(slot, name);
  void chooseSlot(int? slot) => _setup.chooseSlot(slot);
  void setNetwork({String? ssid, String? password}) =>
      _setup.setNetwork(name: ssid, secret: password);
  void setUsePhoneHotspot(bool on) => _setup.setPhoneHotspot(on);
  /// Debug builds only: use the camera (or the simulator, docs/camera/simulator.md) at [host]
  /// on the same LAN. The live view then needs neither Bluetooth pairing nor discovery; the
  /// route is checked as for a manual address (description on port 64321, same /24 as this
  /// device). null goes back to the paired camera. Never reachable from release builds.
  void debugConnectToIp(String? host) {
    if (!kDebugMode) throw StateError('debugConnectToIp is for debug builds');
    _core.debugCameraIp = host == null || host.isEmpty ? null : host;
    _core.route = null;
    _core.cancelRoute();
    _changed();
  }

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
      // The driver that recognised the camera on the network opens the link.
      openLink: (endpoint) =>
          (_core.registry.byId(endpoint.driverId ?? '') ?? _core.driver).openLink(endpoint),
      locate: (host, source, cancellation) =>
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
    if (reconnect && _loadedOk) await resume();
  }

  Future<void> resume() => _receive.resume(viewing: _link.active);

  Future<void> _load() async {
    try {
      final p = await _core.profiles.load();
      final unknown = p?.device != null && _core.registry.forDevice(p!.device) == null;
      if (unknown) {
        // Paired with a brand this build does not know: keep the stored entry
        // untouched, show it as not connected.
        _core.error = '已保存的相机品牌当前版本不支持';
      } else if (p != null) {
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
      _loadedOk = true;
      _changed();
    } catch (e, st) {
      traceSwallowed('CameraSession._load', e, st);
      _loadedOk = false;
      _loading = null; // the next initialize reads again
      _core.error = '上次相机连接未能恢复，请打开相机后重试';
      _changed();
    }
  }

  Future<void> _save() async {
    if (!_loadedOk) {
      traceSwallowed('CameraSession._save', 'profile not loaded; not writing', StackTrace.current);
      return;
    }
    await _core.profiles.save(_profile());
  }

  CameraProfile _profile() => CameraProfile(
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
    await _core.driver.disconnect();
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
      await _core.driver.disconnect();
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
    for (final s in _cameraSubs) {
      unawaited(s.cancel());
    }
    unawaited(_addressSub.cancel());
    unawaited(_lostSub.cancel());
    unawaited(_leaseSub.cancel());
    unawaited(_teardown());
    super.dispose();
  }
}

/// Everything that must be given back when the session goes away, each step on
/// its own so one failure does not skip the rest.
extension on CameraSession {
  Future<void> _teardown() async {
    Future<void> step(String name, Future<void> Function() f) async {
      try {
        await f();
      } catch (e, st) {
        traceSwallowed('CameraSession.dispose $name', e, st);
      }
    }

    await step('viewfinder', _link.releaseAll);
    await step('hotspot', _core.leases.releaseHotspot);
    await step('drivers', _core.registry.dispose);
    await step('leases', _core.leases.dispose);
  }
}

/// Route persistence backed by the session's own profile.
class _SessionPorts implements RoutePorts {
  _SessionPorts(this.profiles);
  final PairedCameraStore profiles;
  late final CameraSession session;
  @override
  Future<String?> savedCameraHost() => profiles.savedCameraHost();
  @override
  Future<void> remember(CameraRoute route) => session.rememberRoute(route);
  @override
  void trace(String stage, [String detail = '']) =>
      debugPrint('Camera network $stage${detail.isEmpty ? '' : ' $detail'}');
}
