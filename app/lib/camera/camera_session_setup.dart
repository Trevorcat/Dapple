part of 'camera_session.dart';

/// Pairing, slot selection and one-time setup of the camera.
extension CameraSessionSetup on CameraSession {
  bool get selectedSlotExists =>
      slot != null &&
      slot! >= 1 &&
      slot! <= camera.slots.length &&
      FtpSlots.isReal(camera.slots[slot! - 1]);
  String? get selectedSlotName =>
      selectedSlotExists ? FtpSlots.label(camera.slots[slot! - 1]) : null;

  /// Overwriting a slot that holds another server needs the user's approval.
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

  Future<void> _waitForIdle(Cancellation scope) async {
    while (busy) {
      final operation = _operationDone;
      if (operation == null) throw StateError('相机操作尚未完成');
      await operation.future;
      _check(scope);
      if (error != null) {
        throw _lastFailure ?? SonyPreparationFailure('上一次相机连接或配置未完成，请重试。');
      }
    }
  }

  /// One exclusive operation: sets [busy], maps failures to user messages and
  /// drops results that belong to a torn-down scope.
  Future<void> _run(
    Future<void> Function(Cancellation scope) operation, {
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
    final scope = _scope;
    _changed();
    try {
      await operation(scope);
    } catch (e) {
      if (!_disposed && identical(scope, _scope)) {
        if (invalidateConfiguration) configured = false;
        debugPrint('SonyFtp stage=failed stage=$_operationStage error=$e');
        _lastFailure = safeFailure(e, _operationStage);
        error = _lastFailure!.userMessage;
      }
    } finally {
      busy = false;
      if (identical(_operationDone, operationDone)) _operationDone = null;
      operationDone.complete();
      _changed();
    }
  }

  Future<void> scan() => _run((scope) async {
    final found = await camera.scan();
    _check(scope);
    devices
      ..clear()
      ..addAll(found);
    _changed();
  });

  Future<void> _connect(SonyDevice device, {bool restore = false}) =>
      _run((scope) async {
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
        await camera.connect(
          device,
          previouslyPaired: restore && _rememberedPair,
        );
        _check(scope);
        _rememberedPair = true;
        if (!selectedSlotExists ||
            (selectedSlotName!.isNotEmpty &&
                selectedSlotName!.toLowerCase() != 'dapple')) {
          slot = FtpSlots.safe(camera.slots);
        }
        if (selectedSlotName?.toLowerCase() != 'dapple') {
          _ftpProfile = null;
          configured = false;
        }
        await _save();
      });

  /// Writes the Wi-Fi access point and the FTP server into the camera.
  Future<void> configure({bool force = false}) => _run(
    (scope) async {
      if (cameraWifiInUse) {
        throw SonyPreparationFailure('相机直连正在使用 Wi-Fi，请先停止取景，再恢复照片接收。');
      }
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
          final hotspot = await leases.startHotspot();
          acquiredHotspot = !hadHotspot;
          hotspotOwned = true;
          _check(scope);
          ssid = hotspot.ssid;
          password = hotspot.password;
          serverHost = hotspot.ip;
          if (serverHost != previousServerHost &&
              cameraHost == previousCameraHost) {
            cameraHost = '';
            _forgetLogins();
          }
        }
        if (ssid.trim().isEmpty) {
          throw SonyPreparationFailure('请输入相机要连接的热点或 Wi-Fi 名称。');
        }
        await _save();
        _check(scope);
        final apProfile = jsonEncode([ssid, password]);
        if (force || apProfile != _apProfile) {
          _operationStage = 'access_point';
          await camera.configureAccessPoint(ssid: ssid, password: password);
          _check(scope);
          _apProfile = apProfile;
          await _save();
        }
        _check(scope);
        _operationStage = 'network';
        CameraRoute? route;
        try {
          route = await _resolveNetwork();
          _check(scope);
          _recordRoute(route);
        } on Object {
          // Setup may run before the camera's Wi-Fi route can be proven (the
          // hotspot can still be starting). The write below then falls back to
          // a local-address membership check; the camera-subnet uniqueness is
          // re-applied on the first verified connection.
          route = null;
        }
        _operationStage = 'ftp';
        final info = await receiver.acquire();
        acquiredReceiver = info.newlyStarted;
        _check(scope);
        await _writeReceiver(
          info,
          route?.localAddress ?? '',
          scope,
          force: force,
        );
        _check(scope);
        configured = true;
        _autoReconnect = true;
        receiverPausedForViewfinder = false;
        await _save();
      } finally {
        if (_disposed || scope.isCancelled) {
          if (acquiredReceiver) await receiver.setEnabled(false);
          if (acquiredHotspot) {
            await leases.releaseHotspot();
            hotspotOwned = false;
          }
        }
      }
    },
    stage: 'network',
    invalidateConfiguration: true,
  );
}
