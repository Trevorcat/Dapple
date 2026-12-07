part of 'camera_session.dart';

/// The remembered camera (profile in the platform keystore) and reconnecting.
extension CameraSessionProfile on CameraSession {
  Future<void> initialize({bool reconnect = true}) async {
    await (_loading ??= _load());
    if (reconnect) await resume();
  }

  Future<void> _load() async {
    try {
      final p = await profiles.load();
      if (p != null) {
        selectedDevice = p.device ?? selectedDevice;
        slot = p.slot;
        ssid = p.ssid;
        password = p.password;
        serverHost = p.serverHost;
        if (cameraHost.isEmpty) cameraHost = p.cameraHost;
        usePhoneHotspot = p.usePhoneHotspot ?? usePhoneHotspot;
        _rememberedPair = p.paired;
        configured = p.configured;
        _apProfile = p.apProfile;
        _ftpProfile = p.ftpProfile;
        _autoReconnect = p.autoReconnect ?? configured;
        receiverPausedForViewfinder = p.receiverPausedForViewfinder;
      }
      _changed();
    } catch (_) {
      error = '上次相机连接未能恢复，请打开相机后重试';
      _changed();
    }
  }

  Future<void> _save() => profiles.save(
    SonyProfile(
      device: selectedDevice,
      slot: slot,
      ssid: ssid,
      password: password,
      serverHost: serverHost,
      cameraHost: cameraHost,
      usePhoneHotspot: usePhoneHotspot,
      paired: _rememberedPair,
      configured: configured,
      receiverPausedForViewfinder: receiverPausedForViewfinder,
      autoReconnect: _autoReconnect,
      apProfile: _apProfile,
      ftpProfile: _ftpProfile,
    ),
  );

  Future<void> resume() async {
    if (_disposed ||
        _vfOwner != null ||
        busy ||
        !automaticReceiveEnabled ||
        !configured ||
        !_autoReconnect ||
        selectedDevice == null) {
      return;
    }
    final now = DateTime.now();
    if (_lastReconnect != null &&
        now.difference(_lastReconnect!) < const Duration(seconds: 15)) {
      return;
    }
    _lastReconnect = now;
    if (!paired) await connect(selectedDevice!, restore: true);
    if (paired && !_disposed && automaticReceiveEnabled) {
      await connectAndReceive();
    }
  }

}
