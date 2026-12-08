import '../net/cancellation.dart';
import '../net/upnp_xml.dart' show DescriptionCheck;
import 'camera_link.dart';
import 'capabilities.dart';

/// A camera found by a scan.
class CameraDevice {
  const CameraDevice(this.id, this.name, {this.driverId = ''});
  final String id, name;

  /// The driver that found it ('' = not yet known).
  final String driverId;
}

/// One numbered server entry stored in the camera: a place where the camera
/// keeps "push photos to this host" settings. A brand without such a list
/// reports no slots; one with a single entry reports slot 1.
class CameraSlot {
  const CameraSlot(this.number, this.label);

  /// 1-based, as the camera numbers them.
  final int number;

  /// The name stored in the camera; empty for a free entry.
  final String label;
  bool get isFree => label.isEmpty;
  bool get isDapple => label.toLowerCase() == 'dapple';
}

enum DriverPhase {
  disconnected,
  connecting,
  pairing,
  paired,
  configuring,
  failed,
}

/// Where the phone's receiver is, as written into the camera: which of its
/// [CameraSlot]s to use and the FTP host, port and login to push to. How a
/// brand stores that is its driver's business.
class ReceiverTarget {
  const ReceiverTarget({
    required this.slot,
    required this.host,
    required this.port,
    required this.user,
    required this.password,
  });
  final int slot, port;
  final String host, user, password;
}

/// The camera's own Wi-Fi access point, for a direct live view.
class CameraAccessPoint {
  const CameraAccessPoint({required this.ssid, required this.password, this.bssid});
  final String ssid, password;
  final String? bssid;
  @override
  String toString() => 'CameraAccessPoint(credentials redacted)';
}

/// Where a link is opened: the camera's address, ours, and the description
/// the route already proved when there is one.
class LinkEndpoint {
  const LinkEndpoint({
    this.cameraHost,
    this.sourceAddress,
    this.descriptionUrl,
    this.driverId,
    required this.locate,
    required this.cancelled,
    required this.cancellation,
  });
  final String? cameraHost, sourceAddress;
  final Uri? descriptionUrl;

  /// The driver that recognised the camera on the network (null: use the
  /// paired camera's driver, e.g. after joining its own access point).
  final String? driverId;

  /// Finds the camera by discovery when [descriptionUrl] is not known.
  final Future<Uri> Function(String? host, String? source, Cancellation c) locate;
  final Future<void> cancelled;
  final Cancellation cancellation;
}

/// One generic setup step the setup screen renders.
class SetupStep {
  const SetupStep(this.id, this.title);
  final String id, title;
}

/// How to send photos the camera already holds, from the camera's own menus.
/// Copy only: the app never browses or pulls from the camera.
class ImportGuide {
  const ImportGuide({
    required this.title,
    required this.steps,
    this.note,
    this.serverMenuPath,
  });

  /// Heading of the guide (names the brand or camera line).
  final String title;

  /// Numbered steps, in order (without numbers).
  final List<String> steps;

  /// A closing remark in secondary style.
  final String? note;

  /// Where the FTP server entry lives in the camera's menus.
  final String? serverMenuPath;
}

/// Everything brand-specific about talking to a camera. The session, the
/// viewfinder and the screens know only this interface; each brand lives in
/// `camera/vendors/<brand>/`.
abstract class CameraDriver {
  String get id;
  String get displayName;
  CameraCapabilities get capabilities;

  /// The camera's own menu steps for sending already-shot photos (null: the
  /// app shows generic wording).
  ImportGuide? get importGuide;

  /// The steps of first-time setup, in order (find, pair, done ...).
  List<SetupStep> get setupSteps;

  /// Checks a camera's network description during discovery.
  DescriptionCheck get descriptionCheck;

  // --- pairing / provisioning ------------------------------------------
  Stream<void> get changes;
  DriverPhase get phase;
  bool get paired;

  /// The camera's receiver slots (empty when it has none).
  List<CameraSlot> get slots;
  Future<List<CameraDevice>> scan();
  Future<void> pair(CameraDevice device, {required bool previouslyPaired});
  Future<void> disconnect();
  Future<void> dispose();

  /// The camera's network identity (matched against discovery), if it has one.
  Future<String?> networkIdentity();

  /// Makes the camera accept network control before discovery.
  Future<void> prepareNetworkControl();
  Future<void> configureAccessPoint({required String ssid, required String password});
  Future<void> writeReceiver(ReceiverTarget target);
  Future<CameraAccessPoint> cameraAccessPoint({required Future<void> cancelled});

  // --- live link -------------------------------------------------------
  Future<CameraLink> openLink(LinkEndpoint endpoint);
}
