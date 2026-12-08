import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'camera_failure.dart';
import '../net/camera_route.dart';
import '../net/cancellation.dart';
import '../net/wifi_lease.dart';
import '../receiver/receiver.dart';
import '../core/camera_driver.dart';
import '../core/camera_registry.dart';
import 'paired_cameras.dart';

/// The facts the link's collaborators share: the collaborators themselves,
/// the cancellation scope, the verified route, and the one exclusive
/// operation that may run at a time. Nothing here is visible to screens.
class LinkCore {
  LinkCore({
    required this.registry,
    required this.leases,
    required this.resolver,
    required this.receiver,
    required this.profiles,
    required this.notify,
    this.manualHost,
  });

  final CameraRegistry registry;
  final WifiLeases leases;
  final RouteResolver resolver;
  final PhotoReceiver receiver;
  final PairedCameraStore profiles;
  final VoidCallback notify;
  String? manualHost;

  /// Debug builds only (see CameraSession.debugConnectToIp): a camera on the LAN at this
  /// address is used as is, with no Bluetooth identity check and no pairing.
  String? debugCameraIp;

  /// Persists the whole link (set by the session, which knows every part).
  Future<void> Function() save = () async {};

  bool disposed = false;
  CameraDevice? device;

  /// The driver of the chosen camera. Before any choice the first driver
  /// stands in (copy and capabilities only). A chosen camera whose driver is
  /// unknown never gets here: [CameraSession] refuses it when loading a
  /// profile and [SetupFlow.connect] when pairing.
  CameraDriver get driver {
    final d = device;
    if (d == null) return registry.drivers.first;
    return registry.forDevice(d) ?? (throw StateError('未知的相机品牌 ${d.driverId}'));
  }
  CameraRoute? route;
  String cameraHost = '', serverHost = '';

  /// Cancelled and replaced when the link is torn down: everything started
  /// under the old scope fails its next [check].
  Cancellation scope = Cancellation();
  Cancellation? _routeCancel;
  Future<CameraRoute>? _resolving;
  Cancellation? _resolvingScope;

  bool busy = false;
  String stage = 'bluetooth';
  String? error;
  CameraPreparationFailure? lastFailure;
  Completer<void>? _operationDone;

  /// Peers present when the route last changed; they belong to an old server
  /// address and no longer count as logged in.
  List<String> _staleLogins = [];

  void check(Cancellation s) {
    if (disposed || s.isCancelled) throw StateError('操作已取消');
  }

  void newScope() {
    scope.cancel();
    scope = Cancellation();
  }

  void cancelRoute() => _routeCancel?.cancel();

  // ------------------------------------------------------------ logins
  static bool usablePeer(String? peer) {
    final address = peer == null ? null : InternetAddress.tryParse(peer);
    return address != null &&
        address.type == InternetAddressType.IPv4 &&
        !address.isLoopback &&
        !address.isLinkLocal;
  }

  List<String> get authenticatedPeers {
    final live = [...receiver.state.peers.where(usablePeer)];
    for (final stale in _staleLogins) {
      live.remove(stale);
    }
    return live;
  }

  bool get loggedIn => authenticatedPeers.isNotEmpty;

  void forgetLogins() =>
      _staleLogins = [...receiver.state.peers.where(usablePeer)];

  /// The receiver changed: peers that left are forgotten, the newest one is
  /// the camera's address.
  void onReceiver() {
    if (receiver.state.peers.isEmpty) _staleLogins = [];
    final live = authenticatedPeers;
    if (live.isNotEmpty) cameraHost = live.last;
    notify();
  }

  // ------------------------------------------------------------- route
  void recordRoute(CameraRoute r) {
    if (serverHost.isNotEmpty && serverHost != r.localAddress) forgetLogins();
    route = r;
    cameraHost = r.cameraHost;
    notify();
  }

  /// Shared by concurrent callers of one scope: identity check over BLE, then
  /// manual -> saved host -> SSDP.
  Future<CameraRoute> resolveNetwork() {
    if (_resolving != null && identical(_resolvingScope, scope)) {
      return _resolving!;
    }
    final s = scope;
    final deviceId = device?.id;
    void checkValid() {
      check(s);
      if (device?.id != deviceId) throw StateError('相机已更换');
    }

    _resolvingScope = s;
    _routeCancel?.cancel();
    final cancellation = Cancellation();
    _routeCancel = cancellation;
    late final Future<CameraRoute> resolving;
    resolving = (() async {
      final uuid = debugCameraIp != null ? null : await driver.networkIdentity();
      check(s);
      if (debugCameraIp == null) await driver.prepareNetworkControl();
      check(s);
      final found = await resolver.resolve(
        expectedUdn: uuid,
        manualHost: debugCameraIp ?? manualHost,
        checkValid: checkValid,
        cancellation: cancellation,
      );
      checkValid();
      return found;
    })().whenComplete(() {
      cancellation.cancel();
      if (identical(_routeCancel, cancellation)) _routeCancel = null;
      if (identical(_resolving, resolving)) _resolving = null;
    });
    _resolving = resolving;
    return resolving;
  }

  // --------------------------------------------------------- operations
  /// Waits for the running operation; throws its failure when it failed.
  Future<void> waitForIdle(Cancellation s) async {
    while (busy) {
      final operation = _operationDone;
      if (operation == null) throw StateError('相机操作尚未完成');
      await operation.future;
      check(s);
      if (error != null) {
        throw lastFailure ?? CameraPreparationFailure('上一次相机连接或配置未完成，请重试。');
      }
    }
  }

  /// One exclusive operation: sets [busy], maps failures to user messages and
  /// drops results that belong to a torn-down scope. [onFail] runs on failure.
  Future<void> run(
    Future<void> Function(Cancellation scope) operation, {
    String at = 'bluetooth',
    VoidCallback? onFail,
  }) async {
    if (busy || disposed) return;
    busy = true;
    final done = Completer<void>();
    _operationDone = done;
    error = null;
    lastFailure = null;
    stage = at;
    final s = scope;
    notify();
    try {
      await operation(s);
    } catch (e) {
      if (!disposed && identical(s, scope)) {
        onFail?.call();
        debugPrint('CameraReceiver stage=failed stage=$stage error=$e');
        lastFailure = safeFailure(e, stage);
        error = lastFailure!.userMessage;
      }
    } finally {
      busy = false;
      if (identical(_operationDone, done)) _operationDone = null;
      done.complete();
      notify();
    }
  }
}
