import 'package:flutter/services.dart' show PlatformException;

import '../net/wifi_lease.dart';
import '../core/user_failure.dart';

/// A failure whose message is safe to show to the user.
class CameraPreparationFailure extends StateError {
  CameraPreparationFailure(this.userMessage) : super(userMessage);
  final String userMessage;
}

/// Maps any low-level failure at [stage] to a user-safe message. Native and
/// protocol details never reach the UI.
CameraPreparationFailure safeFailure(Object failure, String stage) {
  if (failure is CameraPreparationFailure) return failure;
  if (failure is LeaseFailure) return CameraPreparationFailure(failure.message);
  if (failure is UserFacingFailure) {
    return CameraPreparationFailure(failure.userMessage);
  }
  if (stage == 'network') {
    final code = failure is PlatformException ? failure.code : '';
    return CameraPreparationFailure(switch (code) {
      'hotspot_unsupported' =>
        'Dapple 没能自动开启手机热点。请在手机设置中开启“个人热点”，然后关闭本页“自动开启手机热点”，保存一次名称和密码。',
      'hotspot_configuration' => '没能读取上次保存的热点信息。请重新保存手机热点的名称和密码。',
      'hotspot' => '手机热点连接没有建立。请确认手机“个人热点”已开启，再重试。',
      'permission' => '手机热点权限未获允许。请在系统设置中允许附近 Wi-Fi 权限。',
      _ => '相机还没连上手机。请确认手机热点已开启，再重试。',
    });
  }
  if (stage == 'camera_wifi') {
    return CameraPreparationFailure(
      '相机直连 Wi-Fi 未能就绪。请唤醒相机，允许系统连接相机 Wi-Fi 后重试。',
    );
  }
  return CameraPreparationFailure(switch (stage) {
    'access_point' => '相机未能保存 Wi-Fi 设置。请检查相机的接入点设置。',
    'ftp' => '照片接收配置未完成。请检查相机 FTP 设置。',
    'remote' => '相机当前不允许手机遥控。请退出相机的其他连接或遥控状态后重试。',
    _ => '相机蓝牙连接未完成。请唤醒相机并确认蓝牙已开启。',
  });
}
