import 'dart:convert';

import '../core/camera_driver.dart';
import '../core/secret_store.dart';
import '../net/local_network.dart';

/// Everything remembered about one paired camera. Secrets (Wi-Fi password,
/// FTP profile) live in the platform keystore, never in preferences.
///
/// Generic meaning of the fields: [device] (which driver and which camera),
/// [slot] (the camera's numbered server entry in use, see [CameraSlot]),
/// [ssid]/[password] (the network the camera is told to join), [serverHost]
/// (this phone's address on it), [cameraHost] (the camera's last verified
/// address). [apProfile] and [ftpProfile] are opaque fingerprints of what was last
/// written into the camera: core only compares them for equality, only the
/// driver and the provisioning code give them meaning.
class CameraProfile {
  const CameraProfile({
    this.device,
    this.slot,
    this.ssid = '',
    this.password = '',
    this.serverHost = '',
    this.cameraHost = '',
    this.usePhoneHotspot,
    this.paired = false,
    this.configured = false,
    this.receiverPausedForViewfinder = false,
    this.autoReconnect,
    this.apProfile,
    this.ftpProfile,
    this.directViewfinder = false,
  });
  final CameraDevice? device;
  final int? slot;
  final String ssid, password, serverHost, cameraHost;
  final bool? usePhoneHotspot, autoReconnect;
  final bool paired, configured, receiverPausedForViewfinder;

  /// The live view joins the camera's own Wi-Fi instead of the shared network.
  final bool directViewfinder;
  final String? apProfile, ftpProfile;

  Map<String, dynamic> toJson() => {
    'driver': device?.driverId,
    'deviceId': device?.id,
    'deviceName': device?.name,
    'slot': slot,
    'ssid': ssid,
    'password': password,
    'serverHost': serverHost,
    'cameraHost': cameraHost,
    'usePhoneHotspot': usePhoneHotspot,
    'paired': paired,
    'configured': configured,
    'receiverPausedForViewfinder': receiverPausedForViewfinder,
    'autoReconnect': autoReconnect,
    'apProfile': apProfile,
    'ftpProfile': ftpProfile,
    'directViewfinder': directViewfinder,
  };

  /// [defaultDriver] names the driver of a profile written before drivers
  /// existed.
  factory CameraProfile.fromJson(Map<String, dynamic> m, {String defaultDriver = ''}) =>
      CameraProfile(
        device: m['deviceId'] is String && m['deviceName'] is String
            ? CameraDevice(
                m['deviceId'] as String,
                m['deviceName'] as String,
                driverId: m['driver'] as String? ?? defaultDriver,
              )
            : null,
        slot: m['slot'] as int?,
        ssid: m['ssid'] as String? ?? '',
        password: m['password'] as String? ?? '',
        serverHost: m['serverHost'] as String? ?? '',
        cameraHost: m['cameraHost'] as String? ?? '',
        usePhoneHotspot: m['usePhoneHotspot'] as bool?,
        paired: m['paired'] == true,
        configured: m['configured'] == true,
        receiverPausedForViewfinder: m['receiverPausedForViewfinder'] as bool? ?? false,
        autoReconnect: m['autoReconnect'] as bool?,
        apProfile: m['apProfile'] as String?,
        ftpProfile: m['ftpProfile'] as String?,
        directViewfinder: m['directViewfinder'] == true,
      );
}

/// The cameras this phone has paired: one entry per driver + camera id, and
/// which one is current. Replaces the single-camera profile of earlier builds
/// (read once, migrated into this list).
class PairedCameraStore {
  const PairedCameraStore(this.secrets, {this.legacy = const {}});
  final SecretStore secrets;
  static const key = 'camera.paired.v1';

  /// Keys of single-camera profiles written by earlier builds, each with the
  /// driver it belonged to (supplied by the vendor list, not known here).
  final Map<String, String> legacy;

  Future<Map<String, dynamic>> _read() async {
    final raw = await secrets.readSecret(key);
    if (raw != null) {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic> && decoded.containsKey('cameras')) {
        return decoded;
      }
    }
    final found = <CameraProfile>[];
    for (final e in legacy.entries) {
      final old = await secrets.readSecret(e.key);
      if (old == null) continue;
      found.add(CameraProfile.fromJson(jsonDecode(old) as Map<String, dynamic>, defaultDriver: e.value));
    }
    if (found.isEmpty) return {'version': 1, 'current': null, 'cameras': <dynamic>[]};
    final migrated = _compose(found, found.first);
    await secrets.writeSecret(key, jsonEncode(migrated));
    return migrated;
  }

  static String _id(CameraProfile p) => '${p.device?.driverId}:${p.device?.id}';

  static Map<String, dynamic> _compose(List<CameraProfile> all, CameraProfile? current) => {
    'version': 1,
    'current': current == null || current.device == null ? null : _id(current),
    'cameras': [for (final p in all) p.toJson()],
  };

  /// Every paired camera.
  Future<List<CameraProfile>> all() async {
    final m = await _read();
    return [
      for (final c in (m['cameras'] as List? ?? const []))
        if (c is Map<String, dynamic>) CameraProfile.fromJson(c),
    ];
  }

  /// The current camera, or null when none was ever paired.
  Future<CameraProfile?> load() async {
    final m = await _read();
    final list = [
      for (final c in (m['cameras'] as List? ?? const []))
        if (c is Map<String, dynamic>) CameraProfile.fromJson(c),
    ];
    if (list.isEmpty) return null;
    final current = m['current'];
    for (final p in list) {
      if (_id(p) == current) return p;
    }
    return list.first;
  }

  /// Stores [profile] (replacing the same driver + camera) and makes it current.
  Future<void> save(CameraProfile profile) async {
    final list = await all();
    final id = _id(profile);
    final index = list.indexWhere((p) => _id(p) == id);
    if (index >= 0) {
      list[index] = profile;
    } else {
      list.add(profile);
    }
    await secrets.writeSecret(key, jsonEncode(_compose(list, profile)));
  }

  /// The last verified address of the current camera, for the saved-host route.
  Future<String?> savedCameraHost() async {
    try {
      final host = (await load())?.cameraHost;
      return host != null && usableIpv4(host) ? host : null;
    } on FormatException {
      return null;
    }
  }
}
