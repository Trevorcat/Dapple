part of 'camera_session.dart';

/// What the live view gets: the phone's address, the camera's address and,
/// when known, its description URL. [close] releases the lease it holds.
class SonyViewfinderNetworkSession {
  SonyViewfinderNetworkSession({
    required this.sourceAddress,
    this.cameraHost,
    this.descriptionUrl,
    required this.release,
    this.networkLost = const Stream<void>.empty(),
  });
  final String? sourceAddress, cameraHost;
  final Uri? descriptionUrl;
  final Stream<void> networkLost;
  final Future<void> Function() release;
  Future<void>? _closing;
  Future<void> close() => _closing ??= release();
}

/// Network for the live view: the shared route (phone hotspot / common Wi-Fi)
/// or, when [direct], the camera's own access point as a lease.
extension CameraSessionViewfinder on CameraSession {
  Future<void> _releaseViewfinderNetwork(Object owner) async {
    if (identical(_vfOwner, owner)) _vfOwner = null;
    await leases.release(owner);
  }

  Future<SonyViewfinderNetworkSession> _openViewfinderNetwork({
    required bool direct,
    required Future<void> cancelled,
  }) async {
    // Each open is its own operation; a newer open supersedes an older one.
    final owner = Object(), scope = _scope;
    _vfLatest = owner;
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
      _check(scope);
      if (wasCancelled || !identical(owner, _vfLatest)) {
        throw SonyPreparationFailure('取景连接已取消。');
      }
    }

    Future<T> wait<T>(Future<T> work) => Future.any<T>([
      work,
      cancelled.then<T>((_) => throw SonyPreparationFailure('取景连接已取消。')),
    ]);

    Future<void> ensurePaired() async {
      if (paired) return;
      final device = selectedDevice;
      if (device == null) throw SonyPreparationFailure('请先选择并配对相机。');
      await wait(connect(device, restore: true));
      check();
      if (!paired) {
        throw _lastFailure ?? SonyPreparationFailure('请唤醒相机并开启蓝牙。');
      }
    }

    try {
      final previous = _vfOwner;
      if (previous != null) await wait(_releaseViewfinderNetwork(previous));
      await wait(leases.settled);
      check();
      _vfOwner = owner;
      if (!direct) {
        await wait(initialize(reconnect: false));
        check();
        await wait(_waitForIdle(scope));
        check();
        await ensurePaired();
        final route = await wait(_resolveNetwork());
        check();
        _recordRoute(route);
        returned = true;
        return SonyViewfinderNetworkSession(
          sourceAddress: route.localAddress,
          cameraHost: route.cameraHost,
          descriptionUrl: route.descriptionUrl,
          release: () => _releaseViewfinderNetwork(owner),
        );
      }
      leases.reserve(owner);
      await wait(initialize(reconnect: false));
      check();
      await wait(_waitForIdle(scope));
      check();
      final earlierPreparation = _cameraPreparationDone;
      if (earlierPreparation != null) await wait(earlierPreparation);
      await ensurePaired();
      receiverPausedForViewfinder = true;
      _autoReconnect = false;
      await wait(receiver.pause());
      check();
      _forgetLogins();
      await wait(leases.releaseHotspot());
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
        leases.join(ssid: ap.ssid, password: ap.password, bssid: ap.bssid),
      );
      check();
      final lease = leases.adopt(owner, joined);
      returned = true;
      _changed();
      return SonyViewfinderNetworkSession(
        sourceAddress: lease.ip,
        cameraHost: lease.cameraHost,
        networkLost: lease.lost,
        release: () => _releaseViewfinderNetwork(owner),
      );
    } catch (failure) {
      await _releaseViewfinderNetwork(owner);
      throw safeFailure(failure, direct ? 'camera_wifi' : 'network');
    }
  }
}
