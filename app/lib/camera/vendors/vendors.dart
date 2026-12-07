import '../core/camera_registry.dart';
import 'sony/ble/sony_gatt.dart';
import 'sony/sony_driver.dart';

/// Single-camera profile keys of earlier builds and the driver each belongs to.
const legacyProfiles = {'sony.alpha7rv.profile.v1': 'sony'};

/// The app's drivers. Adding a brand is one line here plus its folder.
CameraRegistry defaultCameraRegistry({SonyGatt? sonyGatt}) =>
    CameraRegistry([SonyDriver(sonyGatt ?? const ChannelSonyGatt())]);
