import 'dart:async';

import '../../core/camera_driver.dart';
import '../../core/camera_link.dart';
import '../../core/capabilities.dart';
import '../../core/camera_settings.dart';
import '../../net/upnp_xml.dart' show DescriptionCheck;
import 'ble/sony_ble.dart';
import 'ptp/sony_liveview.dart';
import 'ptp/sony_ssh.dart';
import 'sony_link.dart';

/// Sony alpha cameras: Bluetooth pairing and provisioning, PTP/IP control,
/// live view. The only place in the app that knows these are Sony.
class SonyDriver implements CameraDriver {
  SonyDriver(
    SonyGatt gatt, {
    SonyBle? ble,
    this.viewFactory,
  }) : ble = ble ?? SonyBle(gatt),
       _gatt = gatt;

  /// The Bluetooth side, exposed to this folder's tests.
  final SonyBle ble;
  final SonyGatt _gatt;

  /// Replaces the real live view (tests).
  final SonyLiveView Function(Future<void> cancelled)? viewFactory;

  @override
  String get id => 'sony';
  @override
  String get displayName => 'Sony';

  @override
  CameraCapabilities get capabilities => const CameraCapabilities(
    settable: {
      SettingKey.shutter, SettingKey.aperture, SettingKey.iso,
      SettingKey.exposureComp, SettingKey.whiteBalance, SettingKey.focusMode,
      SettingKey.driveMode, SettingKey.fileFormat,
    },
    readable: {
      SettingKey.shutter, SettingKey.aperture, SettingKey.iso,
      SettingKey.exposureComp, SettingKey.whiteBalance, SettingKey.focusMode,
      SettingKey.driveMode, SettingKey.fileFormat,
    },
    halfPress: true,
    touchFocus: true,
    movie: true,
    liveView: true,
    autoTransfer: true,
    wifiModes: {WifiMode.cameraJoinsPhone, WifiMode.phoneJoinsCamera},
  );

  @override
  ImportGuide get importGuide => const ImportGuide(
    title: 'Sony：批量补传未传照片',
    serverMenuPath: '网络 › FTP 传输功能 › 服务器设置',
    steps: [
      '在相机中配置上面的 FTP 地址和账号，并将“网络 → FTP传输 → FTP传输功能 → FTP功能”设为“开”。',
      '打开“网络 → FTP传输 → FTP传输功能 → FTP传输”。双卡时，可先在“播放 → 播放目标 → 多个媒体卡播放设置”选择插槽。',
      '“目标组”选所需日期、文件夹或媒体；“静态影像/动态影像”选“仅静态影像”；“传输状态”选“仅未传输”，再按“确定”确认传输。菜单选项随机型和固件变化。',
    ],
    note: '“仅未传输”使用相机自己的传输标记，也包括传输失败的照片；它不是 Dapple 中尚未导入的照片列表。',
  );

  @override
  List<SetupStep> get setupSteps => const [
    SetupStep('find', '找到相机'),
    SetupStep('pair', '配对'),
    SetupStep('done', '完成'),
  ];

  @override
  DescriptionCheck get descriptionCheck => SonyDescription.check;

  @override
  Stream<void> get changes => ble.changes.map((_) {});

  @override
  DriverPhase get phase => switch (ble.phase) {
    SonyPhase.disconnected => DriverPhase.disconnected,
    SonyPhase.connecting => DriverPhase.connecting,
    SonyPhase.pairing => DriverPhase.pairing,
    SonyPhase.paired => DriverPhase.paired,
    SonyPhase.configuringAccessPoint ||
    SonyPhase.accessPointApplied ||
    SonyPhase.configuringFtp ||
    SonyPhase.configured => DriverPhase.configuring,
    SonyPhase.failed => DriverPhase.failed,
  };

  @override
  bool get paired => ble.paired;

  /// A NUL-only entry is the camera's list terminator, not an empty slot.
  @override
  List<CameraSlot> get slots => [
    for (var i = 0; i < ble.slots.length; i++)
      if (!ble.slots[i].contains('\u0000')) CameraSlot(i + 1, ble.slots[i].trim()),
  ];

  @override
  Future<List<CameraDevice>> scan() async => [
    for (final d in await ble.scan()) CameraDevice(d.id, d.name, driverId: id),
  ];

  @override
  Future<void> pair(CameraDevice device, {required bool previouslyPaired}) =>
      ble.connect(SonyDevice(device.id, device.name), previouslyPaired: previouslyPaired);

  @override
  Future<void> disconnect() => ble.disconnect();
  @override
  Future<void> dispose() => ble.dispose();

  @override
  Future<String?> networkIdentity() => ble.readCameraUuid();
  @override
  Future<void> prepareNetworkControl() => ble.prepareRemoteControl();

  @override
  Future<void> configureAccessPoint({required String ssid, required String password}) =>
      ble.configureAccessPoint(ssid: ssid, password: password);

  @override
  Future<void> writeReceiver(ReceiverTarget t) => ble.configureFtp(
    SonyFtpSettings(slot: t.slot, host: t.host, port: t.port, user: t.user, password: t.password),
  );

  @override
  Future<CameraAccessPoint> cameraAccessPoint({required Future<void> cancelled}) async {
    final ap = await ble.prepareCameraAccessPoint(cancelled: cancelled);
    return CameraAccessPoint(ssid: ap.ssid, password: ap.password, bssid: ap.bssid);
  }

  @override
  Future<CameraLink> openLink(LinkEndpoint endpoint) async {
    final view = viewFactory?.call(endpoint.cancelled) ??
        SonyLiveView(
          timeout: const Duration(seconds: 30),
          secureTransport: (host) =>
              openSonySecureRoute(host, _gatt, cancelled: endpoint.cancelled),
        );
    return SonyCameraLink(view, endpoint);
  }
}
