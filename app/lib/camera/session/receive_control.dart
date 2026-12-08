import 'dart:async';

import 'package:flutter/foundation.dart';

import 'camera_failure.dart';
import 'ftp_provisioning.dart';
import '../net/cancellation.dart';
import 'link_core.dart';
import 'setup_flow.dart';

/// Automatic receive: the camera pushes new shots to this phone. Owns whether
/// receive is on, paused for the live view, and the reconnect policy.
class ReceiveControl {
  ReceiveControl(this._core, this._setup, {this.enabledOverride});

  final LinkCore _core;
  final SetupFlow _setup;

  /// The app's own switch, when it has one (settings); else the session's.
  final bool Function()? enabledOverride;

  bool _enabled = false;
  bool autoReconnect = false, _autoReconnectBeforePause = false;

  /// The live view took the camera's Wi-Fi; receive stays off until restored.
  bool pausedForViewfinder = false;
  Future<void>? workflow;
  Future<void>? _addressResync;
  DateTime? _lastReconnect, _lastAddressResync;

  bool get enabled => enabledOverride?.call() ?? _enabled;
  bool get receiving =>
      _core.loggedIn || (_core.receiver.running && _setup.configured);

  /// A shot was just provisioned: reconnect on its own from now on.
  void onConfigured() {
    autoReconnect = true;
    pausedForViewfinder = false;
  }

  Future<void> connectAndReceive() {
    if (workflow != null) return workflow!;
    late final Future<void> work;
    work = (() async {
      if (!_setup.paired) {
        final device = _core.device;
        if (device == null) {
          await _setup.scan();
          return;
        }
        await _setup.connect(device, restore: true);
        if (!_setup.paired || _core.error != null) return;
      }
      await _core.run((scope) async {
        if (_core.leases.inUse) {
          throw CameraPreparationFailure('请先退出备用相机直连，再连接收图。');
        }
        _setup.pickSafeSlot();
        if (!_setup.slotExists || _setup.slotNeedsConfirmation) {
          throw CameraPreparationFailure('请在连接详情中选择并确认用于 Dapple 的相机服务器。');
        }
        _core.stage = 'network';
        _core.route = null;
        final route = await _core.resolveNetwork();
        _core.check(scope);
        _core.recordRoute(route);
        _core.stage = 'ftp';
        _setup.configured = false;
        final info = await _core.receiver.acquire();
        if (_core.disposed || scope.isCancelled) {
          if (info.newlyStarted) await _core.receiver.pause();
          _core.check(scope);
        }
        _enabled = true;
        await _setup.writeReceiver(info, route.localAddress, scope);
        _setup.configured = true;
        onConfigured();
        await _core.save();
      }, at: 'network');
    })().whenComplete(() {
      if (identical(workflow, work)) workflow = null;
      _core.notify();
    });
    workflow = work;
    _core.notify();
    return work;
  }

  Future<void> setAutomatic(bool on) async {
    if (on) {
      await connectAndReceive();
      return;
    }
    if (_core.busy || workflow != null) return;
    await _core.receiver.setEnabled(false);
    _enabled = false;
    _core.notify();
  }

  /// Reconnects a configured camera that dropped (app resume, new session).
  Future<void> resume({required bool viewing}) async {
    if (_core.disposed ||
        viewing ||
        _core.busy ||
        !enabled ||
        !_setup.configured ||
        !autoReconnect ||
        _core.device == null) {
      return;
    }
    final now = DateTime.now();
    if (_lastReconnect != null &&
        now.difference(_lastReconnect!) < const Duration(seconds: 15)) {
      return;
    }
    _lastReconnect = now;
    if (!_setup.paired) await _setup.connect(_core.device!, restore: true);
    if (_setup.paired && !_core.disposed && enabled) await connectAndReceive();
  }

  /// The live view needs the camera's Wi-Fi: stop receiving until restored.
  Future<void> pauseForViewfinder() async {
    if (!pausedForViewfinder) _autoReconnectBeforePause = autoReconnect;
    pausedForViewfinder = true;
    autoReconnect = false;
    await _core.receiver.pause();
    _core.forgetLogins();
  }

  /// The live view could not start: undo [pauseForViewfinder] and reconnect.
  Future<void> resumeAfterFailedViewfinder() async {
    if (!pausedForViewfinder || _core.disposed) return;
    pausedForViewfinder = false;
    autoReconnect = _autoReconnectBeforePause;
    _lastReconnect = null;
    await _core.save();
    await resume(viewing: false);
  }

  void reset() {
    _enabled = false;
    autoReconnect = false;
  }

  /// The phone's address on the camera network changed (hotspot restart, DHCP
  /// lease): repeat the single-slot BLE write instead of leaving the camera
  /// pointed at an address that no longer exists. Bounded, quiet on failure,
  /// never during a camera Wi-Fi lease or a running operation.
  Future<void> resyncAddress({required bool viewing}) {
    if (!_setup.configured ||
        !_setup.paired ||
        _core.busy ||
        _core.leases.inUse ||
        viewing ||
        _setup.ftpProfile == null) {
      return Future<void>.value();
    }
    final now = DateTime.now();
    if (_lastAddressResync != null &&
        now.difference(_lastAddressResync!) < const Duration(seconds: 10)) {
      return Future<void>.value();
    }
    return _addressResync ??= _resyncOnce(viewing).whenComplete(
      () => _addressResync = null,
    );
  }

  Future<void> _resyncOnce(bool viewing) async {
    _lastAddressResync = DateTime.now();
    final Cancellation scope = _core.scope;
    try {
      final info = await _core.receiver.acquire();
      if (_core.disposed || scope != _core.scope || _core.busy) return;
      final verified = _core.route;
      if (verified == null) throw StateError('没有已验证的相机网络');
      final route = await _core.resolver.refreshLocalAddress(verified);
      _core.check(scope);
      if (_core.busy || _core.leases.inUse) return;
      _core.recordRoute(route);
      if (FtpProvisioner.localServerAddress(
            route.localAddress,
            info,
            route.cameraHost,
          ) ==
          null) {
        throw StateError('接收器地址与当前相机路由冲突');
      }
      if (route.localAddress == _core.serverHost) return;
      await _setup.writeReceiver(info, route.localAddress, scope, force: true);
    } catch (e) {
      debugPrint('Camera receive resync failed: ${e.runtimeType}');
      if (!_core.disposed && scope == _core.scope) {
        _core.error = '手机在相机网段中的地址缺失或不唯一，请检查网络后重试。';
        _core.notify();
      }
    }
  }
}
