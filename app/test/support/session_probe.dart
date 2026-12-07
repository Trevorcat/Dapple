import 'package:dapple/camera/session/camera_session.dart';
import 'package:dapple/camera/session/viewfinder_link.dart';
import 'package:dapple/camera/vendors/sony/ble/sony_ble.dart';

/// The session's inner facts under the names the workflow tests use. Reads go
/// through the same objects the session's own state is built from.
extension SessionProbe on CameraSession {
  // ignore: invalid_use_of_visible_for_testing_member
  dynamic get _p => parts;

  String? get error => switch (state) {
    CameraFailed(:final message) => message,
    _ => null,
  };
  set error(String? v) => _p.core.error = v;
  bool get busy => _p.core.busy as bool;
  set busy(bool v) => _p.core.busy = v;
  bool get connectionBusy => state is CameraConnecting || state is CameraPairing;
  bool get configured => _p.setup.configured as bool;
  set configured(bool v) => _p.setup.configured = v;
  int? get slot => _p.setup.slot as int?;
  set slot(int? v) => _p.setup.slot = v;
  String get ssid => _p.setup.ssid as String;
  set ssid(String v) => _p.setup.ssid = v;
  String get password => _p.setup.password as String;
  set password(String v) => _p.setup.password = v;
  String get serverHost => _p.core.serverHost as String;
  set serverHost(String v) => _p.core.serverHost = v;
  String get cameraHost => _p.core.cameraHost as String;
  set cameraHost(String v) => _p.core.cameraHost = v;
  SonyDevice? get selectedDevice { final d = _p.core.device as CameraDevice?; return d == null ? null : SonyDevice(d.id, d.name); }
  set selectedDevice(SonyDevice? v) => _p.core.device = v == null ? null : CameraDevice(v.id, v.name, driverId: "sony");
  bool get usePhoneHotspot => _p.setup.usePhoneHotspot as bool;
  set usePhoneHotspot(bool v) => _p.setup.usePhoneHotspot = v;
  bool get hotspotOwned => _p.setup.hotspotOwned as bool;
  set hotspotOwned(bool v) => _p.setup.hotspotOwned = v;
  bool get receiverPausedForViewfinder => _p.receive.pausedForViewfinder as bool;
  bool get ftpAuthenticated => _p.core.loggedIn as bool;
  bool get networkConnected => (state is CameraReady) && (state as CameraReady).online;
  bool get automaticReceiveEnabled => _p.receive.enabled as bool;
  bool get slotNeedsConfirmation => _p.setup.slotNeedsConfirmation as bool;
  bool get selectedSlotExists => _p.setup.slotExists as bool;
  String? get selectedSlotName => _p.setup.slotName as String?;
  bool get paired => _p.setup.paired as bool;
  SonyBle get camera => ((_p.core.driver) as dynamic).ble as SonyBle;
  Object get leases => _p.core.leases as Object;
  Object get resolver => _p.core.resolver as Object;
  Object get receiver => _p.core.receiver as Object;
  Future<void> connectSony(SonyDevice d, {bool restore = false}) =>
      connect(CameraDevice(d.id, d.name, driverId: "sony"), restore: restore);
  Future<ViewfinderNetwork> openViewfinderNetwork({
    required bool direct,
    required Future<void> cancelled,
  }) => (_p.link as ViewfinderLink).open(direct: direct, cancelled: cancelled);
}
