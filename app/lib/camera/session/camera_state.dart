import '../core/camera_driver.dart';
import '../core/capabilities.dart';
import '../net/camera_route.dart';

export '../core/camera_driver.dart' show CameraDevice, CameraSlot, ImportGuide, SetupStep;
export '../core/capabilities.dart';

// The receiver values the screens show, reached through the session layer (screens never import receiver/ or net/).
export '../net/local_network.dart' show LocalAddress, preferredAddress;
export '../receiver/ftp_backend.dart' show FtpEvent, ftpPasswordError, generateFtpPassword;
export '../receiver/ftp_issue.dart' show FtpIssue;

/// What the user can do about a failure.
enum CameraAction { retry, pairAgain, none }

/// What the setup and connection details show; read-only, copied per snapshot.
class CameraDetails {
  const CameraDetails({
    this.cameraName,
    this.brand = '',
    this.capabilities = const CameraCapabilities(),
    this.setupSteps = const [],
    this.importGuide,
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

  /// The driver's display name (copy uses it, never a hard-coded brand).
  final String brand;
  final CameraCapabilities capabilities;
  final List<SetupStep> setupSteps;

  /// The driver's menu steps for sending photos from the camera, if it has them.
  final ImportGuide? importGuide;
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
