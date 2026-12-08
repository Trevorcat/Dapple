import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'camera_failure.dart';
import 'ftp_provisioning.dart';
import '../net/camera_route.dart';
import '../net/cancellation.dart';
import '../net/trace.dart';
import '../receiver/receiver.dart';
import '../core/camera_driver.dart';
import 'link_core.dart';

/// Pairing, choosing the camera's server slot, and the one-time provisioning
/// of the camera (Wi-Fi access point and photo receiver).
class SetupFlow {
  SetupFlow(this._core, {required bool phoneHotspot, required this.onConfigured})
    : usePhoneHotspot = phoneHotspot;

  final LinkCore _core;

  /// Called after a successful [configure]: the camera now pushes to us.
  final VoidCallback onConfigured;

  final List<CameraDevice> devices = [];
  int? slot;
  String ssid = '', password = '';
  bool usePhoneHotspot, configured = false, hotspotOwned = false;
  bool rememberedPair = false;
  String? apProfile, ftpProfile;
  int? _approvedSlot;
  String? _approvedSlotName;

  bool get paired => _core.driver.paired;
  List<CameraSlot> get slotList => _core.driver.slots;
  CameraSlot? get _slotEntry {
    for (final s in slotList) {
      if (s.number == slot) return s;
    }
    return null;
  }

  bool get slotExists => _slotEntry != null;
  String? get slotName => _slotEntry?.label;

  /// Overwriting a slot that holds another server needs the user's approval.
  bool get slotNeedsConfirmation {
    final name = slotName;
    return name != null &&
        name.isNotEmpty &&
        name.toLowerCase() != 'dapple' &&
        (_approvedSlot != slot || _approvedSlotName != name);
  }

  void chooseSlot(int? number) {
    slot = number;
    _core.notify();
  }

  void setNetwork({String? name, String? secret}) {
    if (name != null) ssid = name;
    if (secret != null) password = secret;
  }

  void setPhoneHotspot(bool on) {
    usePhoneHotspot = on;
    _core.notify();
  }

  bool confirmSlotOverwrite(int selected, String name) {
    if (!paired || _core.busy || !slotExists || slot != selected || slotName != name) {
      return false;
    }
    _approvedSlot = selected;
    _approvedSlotName = name;
    return true;
  }

  void clearApproval() {
    _approvedSlot = null;
    _approvedSlotName = null;
  }

  /// The first free or Dapple slot, when none is chosen yet.
  void pickSafeSlot() {
    if (!slotExists) slot = _safeSlot();
  }

  /// The slot already named "dapple", else the first free one.
  int? _safeSlot() {
    for (final s in slotList) {
      if (s.isDapple) return s.number;
    }
    for (final s in slotList) {
      if (s.isFree) return s.number;
    }
    return null;
  }

  Future<void> scan() => _core.run((scope) async {
    // Every driver scans at once and on its own: one failing brand does not
    // hide another's cameras. Only when all of them fail is the scan an error.
    final outcomes = await Future.wait([
      for (final d in _core.registry.drivers) _scanDriver(d),
    ]);
    _core.check(scope);
    final found = [for (final o in outcomes) ...o.found];
    final failures = [for (final o in outcomes) if (o.error != null) o.error!];
    if (failures.length == outcomes.length) throw failures.first;
    devices
      ..clear()
      ..addAll(found);
    _core.notify();
  });

  Future<({List<CameraDevice> found, Object? error})> _scanDriver(CameraDriver d) async {
    try {
      final found = await d.scan();
      return (
        found: [
          for (final x in found)
            x.driverId.isEmpty ? CameraDevice(x.id, x.name, driverId: d.id) : x,
        ],
        error: null,
      );
    } catch (e, st) {
      traceSwallowed('SetupFlow.scan(${d.id})', e, st);
      return (found: const <CameraDevice>[], error: e);
    }
  }

  Future<void> connect(CameraDevice device, {bool restore = false}) =>
      _core.run((scope) async {
        if (_core.registry.forDevice(device) == null) {
          throw CameraPreparationFailure('这台相机的品牌当前版本不支持。');
        }
        clearApproval();
        if (_core.device?.id != device.id) {
          slot = null;
          configured = false;
          rememberedPair = false;
          apProfile = null;
          ftpProfile = null;
        }
        _core.device = device;
        await _core.driver.pair(
          device,
          previouslyPaired: restore && rememberedPair,
        );
        _core.check(scope);
        rememberedPair = true;
        if (!slotExists || (slotName!.isNotEmpty && slotName!.toLowerCase() != 'dapple')) {
          slot = _safeSlot();
        }
        if (slotName?.toLowerCase() != 'dapple') {
          ftpProfile = null;
          configured = false;
        }
        await _core.save();
      });

  /// Writes the photo receiver's address into the camera's slot.
  Future<void> writeReceiver(
    ReceiverInfo info,
    String host,
    Cancellation scope, {
    bool force = false,
  }) async {
    final written = await FtpProvisioner(
      driver: _core.driver,
      resolver: _core.resolver,
    ).write(
      receiver: info,
      route: _core.route,
      hostHint: host,
      knownCameraHost: _core.cameraHost,
      slot: slot!,
      previousProfile: ftpProfile,
      check: () => _core.check(scope),
      force: force,
    );
    ftpProfile = written.profile;
    _core.serverHost = written.host;
  }

  /// Writes the Wi-Fi access point and the FTP server into the camera.
  Future<void> configure({bool force = false}) => _core.run(
    (scope) async {
      if (_core.leases.inUse) {
        throw CameraPreparationFailure('相机直连正在使用 Wi-Fi，请先停止取景，再恢复照片接收。');
      }
      configured = false;
      if (!paired) throw CameraPreparationFailure('请先连接并配对相机。');
      if (!slotExists) throw CameraPreparationFailure('请选择一个相机上的服务器设置。');
      if (slotNeedsConfirmation) {
        throw CameraPreparationFailure('请先确认覆盖所选相机服务器设置。');
      }
      var acquiredHotspot = false, acquiredReceiver = false;
      final hadHotspot = hotspotOwned;
      final previousServer = _core.serverHost, previousCamera = _core.cameraHost;
      try {
        if (usePhoneHotspot) {
          final hotspot = await _core.leases.startHotspot();
          acquiredHotspot = !hadHotspot;
          hotspotOwned = true;
          _core.check(scope);
          ssid = hotspot.ssid;
          password = hotspot.password;
          _core.serverHost = hotspot.ip;
          if (_core.serverHost != previousServer && _core.cameraHost == previousCamera) {
            _core.cameraHost = '';
            _core.forgetLogins();
          }
        }
        if (ssid.trim().isEmpty) {
          throw CameraPreparationFailure('请输入相机要连接的热点或 Wi-Fi 名称。');
        }
        await _core.save();
        _core.check(scope);
        final profile = jsonEncode([ssid, password]);
        if (force || profile != apProfile) {
          _core.stage = 'access_point';
          await _core.driver.configureAccessPoint(ssid: ssid, password: password);
          _core.check(scope);
          apProfile = profile;
          await _core.save();
        }
        _core.check(scope);
        _core.stage = 'network';
        CameraRoute? route;
        try {
          route = await _core.resolveNetwork();
          _core.check(scope);
          _core.recordRoute(route);
        } on Object {
          // Setup may run before the camera's Wi-Fi route can be proven (the
          // hotspot can still be starting). The write below then falls back to
          // a local-address membership check; the camera-subnet uniqueness is
          // re-applied on the first verified connection.
          route = null;
        }
        _core.stage = 'ftp';
        final info = await _core.receiver.acquire();
        acquiredReceiver = info.newlyStarted;
        _core.check(scope);
        await writeReceiver(info, route?.localAddress ?? '', scope, force: force);
        _core.check(scope);
        configured = true;
        onConfigured();
        await _core.save();
      } finally {
        if (_core.disposed || scope.isCancelled) {
          if (acquiredReceiver) await _core.receiver.setEnabled(false);
          if (acquiredHotspot) {
            await _core.leases.releaseHotspot();
            hotspotOwned = false;
          }
        }
      }
    },
    at: 'network',
    onFail: () => configured = false,
  );
}
