import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../camera_failure.dart';
import '../camera_state.dart';
import '../ftp_provisioning.dart';
import '../net/camera_route.dart';
import '../net/cancellation.dart';
import '../receiver/receiver.dart';
import '../sony/ble/sony_ble.dart';
import 'link_core.dart';

/// Pairing, choosing the camera's server slot, and the one-time provisioning
/// of the camera (Wi-Fi access point and photo receiver).
class SetupFlow {
  SetupFlow(this._core, {required bool phoneHotspot, required this.onConfigured})
    : usePhoneHotspot = phoneHotspot,
      _provisioner = FtpProvisioner(ble: _core.camera, resolver: _core.resolver);

  final LinkCore _core;
  final FtpProvisioner _provisioner;

  /// Called after a successful [configure]: the camera now pushes to us.
  final VoidCallback onConfigured;

  final List<SonyDevice> devices = [];
  int? slot;
  String ssid = '', password = '';
  bool usePhoneHotspot, configured = false, hotspotOwned = false;
  bool rememberedPair = false;
  String? apProfile, ftpProfile;
  int? _approvedSlot;
  String? _approvedSlotName;

  bool get paired => _core.camera.paired;
  List<String> get _slots => _core.camera.slots;
  bool get slotExists =>
      slot != null &&
      slot! >= 1 &&
      slot! <= _slots.length &&
      FtpSlots.isReal(_slots[slot! - 1]);
  String? get slotName => slotExists ? FtpSlots.label(_slots[slot! - 1]) : null;

  /// Overwriting a slot that holds another server needs the user's approval.
  bool get slotNeedsConfirmation {
    final name = slotName;
    return name != null &&
        name.isNotEmpty &&
        name.toLowerCase() != 'dapple' &&
        (_approvedSlot != slot || _approvedSlotName != name);
  }

  List<CameraSlot> get slotList => [
    for (var i = 0; i < _slots.length; i++)
      if (FtpSlots.isReal(_slots[i])) CameraSlot(i + 1, FtpSlots.label(_slots[i])),
  ];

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
    if (!slotExists) slot = FtpSlots.safe(_slots);
  }

  Future<void> scan() => _core.run((scope) async {
    final found = await _core.camera.scan();
    _core.check(scope);
    devices
      ..clear()
      ..addAll(found);
    _core.notify();
  });

  Future<void> connect(SonyDevice device, {bool restore = false}) =>
      _core.run((scope) async {
        clearApproval();
        if (_core.device?.id != device.id) {
          slot = null;
          configured = false;
          rememberedPair = false;
          apProfile = null;
          ftpProfile = null;
        }
        _core.device = device;
        await _core.camera.connect(
          device,
          previouslyPaired: restore && rememberedPair,
        );
        _core.check(scope);
        rememberedPair = true;
        if (!slotExists || (slotName!.isNotEmpty && slotName!.toLowerCase() != 'dapple')) {
          slot = FtpSlots.safe(_slots);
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
    final written = await _provisioner.write(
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
        throw SonyPreparationFailure('相机直连正在使用 Wi-Fi，请先停止取景，再恢复照片接收。');
      }
      configured = false;
      if (!paired) throw SonyPreparationFailure('请先连接并配对相机。');
      if (!slotExists) throw SonyPreparationFailure('请选择一个相机上的服务器设置。');
      if (slotNeedsConfirmation) {
        throw SonyPreparationFailure('请先确认覆盖所选相机服务器设置。');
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
          throw SonyPreparationFailure('请输入相机要连接的热点或 Wi-Fi 名称。');
        }
        await _core.save();
        _core.check(scope);
        final profile = jsonEncode([ssid, password]);
        if (force || profile != apProfile) {
          _core.stage = 'access_point';
          await _core.camera.configureAccessPoint(ssid: ssid, password: password);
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
