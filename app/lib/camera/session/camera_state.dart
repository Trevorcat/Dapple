import 'net/camera_route.dart';

/// What the user can do about a failure.
enum CameraAction { retry, pairAgain, none }

/// A camera found by the Bluetooth scan.
class CameraDevice {
  const CameraDevice(this.id, this.name);
  final String id, name;
}

/// One server entry stored in the camera.
class CameraSlot {
  const CameraSlot(this.number, this.label);

  /// 1-based, as the camera numbers them.
  final int number;

  /// The name stored in the camera; empty for a free entry.
  final String label;
  bool get isFree => label.isEmpty;
  bool get isDapple => label.toLowerCase() == 'dapple';
}

/// What the setup and connection details show; read-only, copied per snapshot.
class CameraDetails {
  const CameraDetails({
    this.cameraName,
    this.devices = const [],
    this.slots = const [],
    this.slot,
    this.slotNeedsConfirmation = false,
    this.ssid = '',
    this.password = '',
    this.serverHost = '',
    this.usePhoneHotspot = false,
    this.configured = false,
    this.automaticReceive = false,
    this.receivePaused = false,
    this.paired = false,
    this.cameraWifiInUse = false,
  });
  static const empty = CameraDetails();
  final String? cameraName;
  final List<CameraDevice> devices;
  final List<CameraSlot> slots;
  final int? slot;
  final bool slotNeedsConfirmation;
  final String ssid, password, serverHost;
  final bool usePhoneHotspot, configured, automaticReceive, receivePaused;
  final bool paired, cameraWifiInUse;

  CameraSlot? get selectedSlot {
    for (final s in slots) {
      if (s.number == slot) return s;
    }
    return null;
  }
}

/// One immutable snapshot of the camera link: the only thing screens read.
sealed class CameraState {
  const CameraState(this.details);
  final CameraDetails details;
  String? get cameraName => details.cameraName;
}

/// No camera chosen yet, or the chosen one is not connected.
final class CameraUnpaired extends CameraState {
  const CameraUnpaired(super.details, {required this.hasCamera});
  final bool hasCamera;
}

/// Bluetooth pairing in progress (waiting for the confirmation on both sides).
final class CameraPairing extends CameraState {
  const CameraPairing(super.details);
}

/// A connection step is running: 'bluetooth', 'access_point', 'network', 'ftp'.
final class CameraConnecting extends CameraState {
  const CameraConnecting(super.details, this.stage);
  final String stage;
}

/// Paired. [route] is the verified network route when there is one;
/// [receiving] means the camera uploads to this phone and [loggedIn] that it
/// is logged in right now; [viewing] means the live view holds the link.
final class CameraReady extends CameraState {
  const CameraReady(
    super.details, {
    this.route,
    this.receiving = false,
    this.loggedIn = false,
    this.viewing = false,
  });
  final CameraRoute? route;
  final bool receiving, loggedIn, viewing;

  /// The camera can be reached over the network right now.
  bool get online => route != null || loggedIn;
}

final class CameraFailed extends CameraState {
  const CameraFailed(
    super.details, {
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
