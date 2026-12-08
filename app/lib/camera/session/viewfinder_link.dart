import 'dart:async';

import 'camera_failure.dart';
import '../net/trace.dart';
import 'link_core.dart';
import 'receive_control.dart';
import 'setup_flow.dart';

/// What the live view gets: the phone's address, the camera's address and,
/// when known, its description URL. [close] releases the lease it holds.
class ViewfinderNetwork {
  ViewfinderNetwork({
    required this.sourceAddress,
    this.cameraHost,
    this.descriptionUrl,
    this.driverId,
    required this.release,
    this.networkLost = const Stream<void>.empty(),
  });
  final String? sourceAddress, cameraHost, driverId;
  final Uri? descriptionUrl;
  final Stream<void> networkLost;
  final Future<void> Function() release;
  Future<void>? _closing;
  Future<void> close() => _closing ??= release();
}

/// Network for the live view: the shared route (phone hotspot / common Wi-Fi)
/// or, when [direct], the camera's own access point as a lease. Owns who holds
/// the camera Wi-Fi.
class ViewfinderLink {
  ViewfinderLink(this._core, this._setup, this._receive, {required this.load});

  final LinkCore _core;
  final SetupFlow _setup;
  final ReceiveControl _receive;

  /// Loads the remembered camera (the session's profile).
  final Future<void> Function() load;

  Object? _owner, _latest;
  Future<void>? _preparationDone;

  bool get active => _owner != null;

  Future<void> _release(Object owner) async {
    if (identical(_owner, owner)) _owner = null;
    await _core.leases.release(owner);
  }

  /// Releases whoever holds the live-view network (teardown).
  Future<void> releaseAll() async {
    final owner = _owner;
    if (owner != null) await _release(owner);
  }

  Future<ViewfinderNetwork> open({
    required bool direct,
    required Future<void> cancelled,
  }) async {
    // Each open is its own operation; a newer open supersedes an older one.
    final owner = Object(), scope = _core.scope;
    _latest = owner;
    var wasCancelled = false, returned = false, paused = false;
    unawaited(
      cancelled.then((_) {
        wasCancelled = true;
        if (!returned) {
          unawaited(_release(owner).catchError((Object e, StackTrace st) {
            traceSwallowed('ViewfinderLink.cancel release', e, st);
          }));
        }
      }),
    );
    void check() {
      _core.check(scope);
      if (wasCancelled || !identical(owner, _latest)) {
        throw CameraPreparationFailure('取景连接已取消。');
      }
    }

    Future<T> wait<T>(Future<T> work) => Future.any<T>([
      work,
      cancelled.then<T>((_) => throw CameraPreparationFailure('取景连接已取消。')),
    ]);

    Future<void> ensurePaired() async {
      if (_setup.paired) return;
      final device = _core.device;
      if (device == null) throw CameraPreparationFailure('请先选择并配对相机。');
      await wait(_setup.connect(device, restore: true));
      check();
      if (!_setup.paired) {
        throw _core.lastFailure ?? CameraPreparationFailure('请唤醒相机并开启蓝牙。');
      }
    }

    try {
      final previous = _owner;
      if (previous != null) await wait(_release(previous));
      await wait(_core.leases.settled);
      check();
      _owner = owner;
      if (!direct) {
        await wait(load());
        check();
        await wait(_core.waitForIdle(scope));
        check();
        if (_core.debugCameraIp == null) await ensurePaired();
        final route = await wait(_core.resolveNetwork());
        check();
        _core.recordRoute(route);
        returned = true;
        return ViewfinderNetwork(
          sourceAddress: route.localAddress,
          cameraHost: route.cameraHost,
          descriptionUrl: route.descriptionUrl,
          driverId: route.driverId,
          release: () => _release(owner),
        );
      }
      _core.leases.reserve(owner);
      await wait(load());
      check();
      await wait(_core.waitForIdle(scope));
      check();
      final earlier = _preparationDone;
      if (earlier != null) await wait(earlier);
      await ensurePaired();
      paused = true;
      await wait(_receive.pauseForViewfinder());
      check();
      await wait(_core.leases.releaseHotspot());
      _setup.hotspotOwned = false;
      check();
      await wait(_core.save());
      check();
      _core.notify();
      final preparation = _core.driver.cameraAccessPoint(cancelled: cancelled);
      _preparationDone = preparation.then<void>((_) {}, onError: (Object e, StackTrace st) => traceSwallowed('viewfinder_link#1', e, st));
      final ap = await wait(preparation);
      check();
      final joined = await wait(
        _core.leases.join(ssid: ap.ssid, password: ap.password, bssid: ap.bssid),
      );
      check();
      final lease = _core.leases.adopt(owner, joined);
      returned = true;
      _core.notify();
      return ViewfinderNetwork(
        sourceAddress: lease.ip,
        cameraHost: lease.cameraHost,
        networkLost: lease.lost,
        release: () => _release(owner),
      );
    } catch (failure) {
      // A release problem must never replace the failure that got us here.
      try {
        await _release(owner);
      } catch (e, st) {
        traceSwallowed('ViewfinderLink.open release', e, st);
      }
      // Photo receiving was stopped for a live view that never came: bring it back.
      if (paused && identical(owner, _latest)) {
        unawaited(_receive.resumeAfterFailedViewfinder().catchError((Object e, StackTrace st) {
          traceSwallowed('ViewfinderLink.resume receiver', e, st);
        }));
      }
      throw safeFailure(failure, direct ? 'camera_wifi' : 'network');
    }
  }
}
