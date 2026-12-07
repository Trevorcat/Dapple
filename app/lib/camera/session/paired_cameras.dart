import 'dart:convert';

import '../net/local_network.dart';
import 'ble/sony_gatt.dart';
import 'secret_store.dart';

/// Everything remembered about the paired camera. Secrets (Wi-Fi password,
/// FTP profile) live in the platform keystore, never in preferences.
class SonyProfile {
  const SonyProfile({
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
  final SonyDevice? device;
  final int? slot;
  final String ssid, password, serverHost, cameraHost;
  final bool? usePhoneHotspot, autoReconnect;
  final bool paired, configured, receiverPausedForViewfinder;

  /// The live view joins the camera's own Wi-Fi instead of the shared network.
  final bool directViewfinder;
  final String? apProfile, ftpProfile;

  Map<String, dynamic> toJson() => {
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

  factory SonyProfile.fromJson(Map<String, dynamic> m) => SonyProfile(
    device: m['deviceId'] is String && m['deviceName'] is String
        ? SonyDevice(m['deviceId'] as String, m['deviceName'] as String)
        : null,
    slot: m['slot'] as int?,
    ssid: m['ssid'] as String? ?? '',
    password: m['password'] as String? ?? '',
    serverHost: m['serverHost'] as String? ?? '',
    cameraHost: m['cameraHost'] as String? ?? '',
    usePhoneHotspot: m['usePhoneHotspot'] as bool?,
    paired: m['paired'] == true,
    configured: m['configured'] == true,
    receiverPausedForViewfinder:
        m['receiverPausedForViewfinder'] as bool? ?? false,
    autoReconnect: m['autoReconnect'] as bool?,
    apProfile: m['apProfile'] as String?,
    ftpProfile: m['ftpProfile'] as String?,
    directViewfinder: m['directViewfinder'] == true,
  );
}

/// The only reader and writer of the paired-camera profile key.
class SonyProfileStore {
  const SonyProfileStore(this.secrets);
  final SecretStore secrets;
  static const key = 'sony.alpha7rv.profile.v1';

  Future<SonyProfile?> load() async {
    final raw = await secrets.readSecret(key);
    if (raw == null) return null;
    return SonyProfile.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  Future<void> save(SonyProfile profile) =>
      secrets.writeSecret(key, jsonEncode(profile.toJson()));

  /// The last verified camera address, for the saved-host route.
  Future<String?> savedCameraHost() async {
    final raw = await secrets.readSecret(key);
    if (raw == null) return null;
    try {
      final profile = jsonDecode(raw);
      final host = profile is Map ? profile['cameraHost'] : null;
      return host is String && usableIpv4(host) ? host : null;
    } on FormatException {
      return null;
    }
  }
}
