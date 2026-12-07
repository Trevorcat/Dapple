part of 'camera_session.dart';

/// Receiving photos: route + receiver + camera FTP write, and keeping the
/// camera pointed at this phone when its address changes.
extension CameraSessionReceive on CameraSession {
  Future<void> _connectAndReceive() {
    if (_connectingWorkflow != null) return _connectingWorkflow!;
    late final Future<void> work;
    work = (() async {
      await initialize(reconnect: false);
      if (!paired) {
        if (selectedDevice == null) {
          await scan();
          return;
        }
        if (!paired) await connect(selectedDevice!, restore: true);
        if (!paired || error != null) return;
      }
      await _run((scope) async {
        if (cameraWifiInUse) {
          throw SonyPreparationFailure('请先退出备用相机直连，再连接收图。');
        }
        if (!selectedSlotExists) slot = FtpSlots.safe(camera.slots);
        if (!selectedSlotExists || slotNeedsConfirmation) {
          throw SonyPreparationFailure('请在连接详情中选择并确认用于 Dapple 的相机服务器。');
        }
        _operationStage = 'network';
        _route = null;
        final route = await _resolveNetwork();
        _check(scope);
        _recordRoute(route);
        _operationStage = 'ftp';
        configured = false;
        final info = await receiver.acquire();
        if (_disposed || scope.isCancelled) {
          if (info.newlyStarted) await receiver.pause();
          _check(scope);
        }
        _receiveEnabled = true;
        await _writeReceiver(info, route.localAddress, scope);
        configured = true;
        _autoReconnect = true;
        receiverPausedForViewfinder = false;
        await _save();
      }, stage: 'network');
    })().whenComplete(() {
      if (identical(_connectingWorkflow, work)) _connectingWorkflow = null;
      _changed();
    });
    _connectingWorkflow = work;
    _changed();
    return work;
  }

  Future<void> _setAutomaticReceive(bool enabled) async {
    if (enabled) {
      await connectAndReceive();
      return;
    }
    if (connectionBusy) return;
    await receiver.setEnabled(false);
    _receiveEnabled = false;
    _changed();
  }

  Future<void> _writeReceiver(
    ReceiverInfo info,
    String host,
    Cancellation scope, {
    bool force = false,
  }) async {
    final written = await provisioner.write(
      receiver: info,
      route: _route,
      hostHint: host,
      knownCameraHost: cameraHost,
      slot: slot!,
      previousProfile: _ftpProfile,
      check: () => _check(scope),
      force: force,
    );
    _ftpProfile = written.profile;
    serverHost = written.host;
  }

  /// The phone's address on the camera network changed (hotspot restart, DHCP
  /// lease): repeat the single-slot BLE write instead of leaving the camera
  /// pointed at an address that no longer exists. Bounded, quiet on failure,
  /// never during a camera Wi-Fi lease or a running operation.
  Future<void> _resyncReceiverAddress() {
    if (!configured ||
        !paired ||
        busy ||
        cameraWifiInUse ||
        _vfOwner != null ||
        _ftpProfile == null) {
      return Future<void>.value();
    }
    final now = DateTime.now();
    if (_lastAddressResync != null &&
        now.difference(_lastAddressResync!) < const Duration(seconds: 10)) {
      return Future<void>.value();
    }
    return _addressResync ??= _resyncOnce().whenComplete(
      () => _addressResync = null,
    );
  }

  Future<void> _resyncOnce() async {
    _lastAddressResync = DateTime.now();
    final scope = _scope;
    try {
      final info = await receiver.acquire();
      if (_disposed || scope != _scope || busy) return;
      final verified = _route;
      if (verified == null) throw StateError('没有已验证的相机网络');
      final route = await resolver.refreshLocalAddress(verified);
      _check(scope);
      if (busy || cameraWifiInUse || _vfOwner != null) return;
      _recordRoute(route);
      if (FtpProvisioner.localServerAddress(
            route.localAddress,
            info,
            route.cameraHost,
          ) ==
          null) {
        throw StateError('接收器地址与当前相机路由冲突');
      }
      if (route.localAddress == serverHost) return;
      await _writeReceiver(info, route.localAddress, scope, force: true);
    } catch (_) {
      if (!_disposed && scope == _scope) {
        error = '手机在相机网段中的地址缺失或不唯一，请检查网络后重试。';
        _changed();
      }
    }
  }

}
