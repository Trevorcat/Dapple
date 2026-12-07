
enum SonyPhase {
  disconnected,
  connecting,
  pairing,
  paired,
  configuringAccessPoint,
  accessPointApplied,
  configuringFtp,
  configured,
  failed,
}

class SonyCameraAccessPoint {
  const SonyCameraAccessPoint({
    required this.ssid,
    required this.password,
    this.bssid,
  });
  final String ssid, password;
  final String? bssid;
  @override
  String toString() => 'SonyCameraAccessPoint(credentials redacted)';
}

class SonyFtpSettings {
  const SonyFtpSettings({
    required this.slot,
    required this.host,
    required this.port,
    required this.user,
    required this.password,
    this.name = 'Dapple',
    this.autoTransfer = true,
  });
  final int slot, port;
  final String host, user, password, name;
  final bool autoTransfer;
}
