import 'camera_driver.dart';

/// The drivers this app knows. The only file outside a vendor folder that may
/// name a vendor is where the app builds its registry (see
/// `vendors/vendors.dart`).
class CameraRegistry {
  CameraRegistry(this.drivers) : assert(drivers.isNotEmpty);
  final List<CameraDriver> drivers;

  CameraDriver? byId(String id) {
    for (final d in drivers) {
      if (d.id == id) return d;
    }
    return null;
  }

  /// The driver for a remembered camera; the first driver when unknown.
  CameraDriver forDevice(CameraDevice? device) =>
      (device == null ? null : byId(device.driverId)) ?? drivers.first;

  /// Discovery accepts a description when any driver recognises it.
  void checkDescription(Uri base, String xml) {
    Object? last;
    for (final d in drivers) {
      try {
        d.descriptionCheck(base, xml);
        return;
      } catch (e) {
        last = e;
      }
    }
    throw last ?? const FormatException('Unknown camera');
  }

  Future<void> dispose() async {
    for (final d in drivers) {
      await d.dispose();
    }
  }
}
