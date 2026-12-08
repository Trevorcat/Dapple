import '../net/trace.dart';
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

  /// The driver of a remembered camera: null when no camera is chosen or when
  /// its driver id is unknown to this build (never a silent first-driver
  /// fallback: callers surface the error).
  CameraDriver? forDevice(CameraDevice? device) =>
      device == null ? null : byId(device.driverId);

  /// Which driver recognises a camera's UPnP description: its id. Throws the
  /// last driver's complaint when none does.
  String identify(Uri base, String xml) {
    Object? last;
    for (final d in drivers) {
      try {
        d.descriptionCheck(base, xml);
        return d.id;
      } catch (e) {
        last = e;
      }
    }
    throw last ?? const FormatException('Unknown camera');
  }

  /// Discovery accepts a description when any driver recognises it.
  void checkDescription(Uri base, String xml) => identify(base, xml);

  /// Disposes every driver; one that throws does not stop the others. The
  /// first failure is rethrown afterwards.
  Future<void> dispose() async {
    Object? first;
    StackTrace? firstStack;
    for (final d in drivers) {
      try {
        await d.dispose();
      } catch (e, st) {
        traceSwallowed('CameraRegistry.dispose(${d.id})', e, st);
        first ??= e;
        firstStack ??= st;
      }
    }
    if (first != null) Error.throwWithStackTrace(first, firstStack!);
  }
}
