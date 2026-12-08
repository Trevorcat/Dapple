part of 'app_state.dart';

/// The library as the camera-receive coordinator sees it (see [FtpIngestHost]):
/// the photo map and what a received photo needs, nothing else of [AppState].
class _FtpHost implements FtpIngestHost {
  _FtpHost(this.app);
  final AppState app;

  @override
  bool get isDemo => app.isDemo;
  @override
  bool get receiverPlatform => app.ftpPlatform;
  @override
  bool get desktopFiles => app.usesDesktopFiles;
  @override
  AppSettings get settings => app.settings;
  @override
  String get cameraName => app.cameraName;
  @override
  Map<String, Photo> get photos => app._photos;
  @override
  bool isExcluded(String id) => app._excludedLibraryIds.contains(id) || app._trash.containsKey(id);
  @override
  void clearExclusion(String id) => app._excludedLibraryIds.remove(id);
  @override
  Photo register(Photo photo) {
    if (app.frozen) app._held.add(photo.id);
    return app._photos[photo.id] = app._withDefaultBase(photo);
  }

  @override
  // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
  void notify() => app.notifyListeners();
  @override
  void changed() => app.changed();
  @override
  void photosAdded() {
    for (final ph in app._photos.values) {
      if (ph.status == PhotoStatus.pending) app._enqueue(ph.id);
    }
    if (app.usesDesktopFiles) unawaited(app._pumpFtpExports());
    app._scheduleDetect();
  }
}
