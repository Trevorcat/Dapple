import 'net/camera_route.dart';
import 'sony/ble/sony_ble_types.dart';

enum SonyViewfinderPhase { idle, connecting, waitingForFrame, streaming, failed }

/// What the user can do about a failure.
enum CameraAction { retry, pairAgain, none }

/// One immutable snapshot of the camera link, as screens read it.
sealed class CameraState {
  const CameraState();
}

/// No camera chosen yet, or the chosen one is not connected.
final class CameraUnpaired extends CameraState {
  const CameraUnpaired({required this.hasCamera});
  final bool hasCamera;
}

/// Bluetooth pairing in progress (waiting for the confirmation on both sides).
final class CameraPairing extends CameraState {
  const CameraPairing();
}

/// A connection step is running: 'bluetooth', 'access_point', 'network', 'ftp'.
final class CameraConnecting extends CameraState {
  const CameraConnecting(this.stage);
  final String stage;
}

/// Paired. [route] is the verified network route when there is one;
/// [receiving] means the camera uploads to this phone.
final class CameraReady extends CameraState {
  const CameraReady({
    required this.route,
    required this.receiving,
    required this.configured,
  });
  final CameraRoute? route;
  final bool receiving, configured;
}

/// The live view owns the camera link.
final class CameraViewing extends CameraState {
  const CameraViewing(this.phase);
  final SonyViewfinderPhase phase;
}

final class CameraFailed extends CameraState {
  const CameraFailed({
    required this.stage,
    required this.message,
    required this.action,
  });
  final String stage, message;
  final CameraAction action;
}

/// The camera server slot Dapple writes into. A NUL-only entry is the camera's
/// list terminator, not an empty FTP slot.
abstract final class FtpSlots {
  static String label(String name) => name.trim();
  static bool isReal(String name) => !name.contains('\u0000');

  /// The slot already named "dapple", else the first empty one.
  static int? safe(List<String> slots) {
    final own = slots.indexWhere(
      (s) => isReal(s) && label(s).toLowerCase() == 'dapple',
    );
    if (own >= 0) return own + 1;
    final empty = slots.indexWhere((s) => isReal(s) && label(s).isEmpty);
    return empty < 0 ? null : empty + 1;
  }
}

/// Text for the setup page. Phase wording lives here, not in the UI.
String phaseStatus(SonyPhase phase, {required bool hasSelectedDevice}) =>
    switch (phase) {
      SonyPhase.connecting => '正在连接相机…',
      SonyPhase.pairing => '请确认手机和相机上的配对请求',
      SonyPhase.paired => '已配对，可配置无线接收',
      SonyPhase.configuringAccessPoint => '正在把 Wi-Fi 设置发送给相机…',
      SonyPhase.accessPointApplied => '相机已接受 Wi-Fi 设置',
      SonyPhase.configuringFtp => '正在把接收设置发送给相机…',
      SonyPhase.configured => '配置已保存，等待相机登录',
      SonyPhase.failed => '连接未完成，请重试',
      SonyPhase.disconnected =>
        hasSelectedDevice ? '相机尚未连接' : '首次使用请添加 α7R V',
    };
