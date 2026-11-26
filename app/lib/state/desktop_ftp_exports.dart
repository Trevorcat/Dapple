part of 'app_state.dart';

extension DesktopFtpExports on AppState {
  Future<void> chooseFtpInbox() async {
    try {
      final folder = await (PlatformServices.current.media as MacFiles).chooseInbox();
      if (folder == null) return;
      ftpRoot = folder;
      if (ftpRunning) await setFtpEnabled(true, persist: false);
      changed(save: false);
    } catch (e) {
      FtpIssue.inbox.log(e);
      showToast(FtpIssue.inbox.message);
    }
  }

  Future<void> autoExportFtp(bool on) async {
    if (on && !await (PlatformServices.current.media as MacFiles).prepareExport()) return;
    await updateSettings((s) => s.ftpAutoExport = on);
    if (on) unawaited(_pumpFtpExports());
  }

  void retryFtpExport(Photo ph) {
    ph.ftpExport = 'queued';
    ph.ftpExportError = null;
    if (ph.status == PhotoStatus.failed) retry(ph, quiet: true);
    changed();
    unawaited(_pumpFtpExports());
  }

  Future<void> _pumpFtpExports() async {
    if (_ftpExporting || !usesDesktopFiles) return;
    _ftpExporting = true;
    try {
      while (settings.ftpAutoExport) {
        final ph = ftpExportJobs.reversed.where((p) => p.ftpExport == 'queued' && (!nativeOk || !p.processing)).firstOrNull;
        if (ph == null) break;
        final timer = Stopwatch()..start();
        ph.ftpExport = 'saving';
        changed();
        Directory? scratch;
        var issue = FtpIssue.exportPhoto;
        try {
          if (!nativeOk || ph.status != PhotoStatus.done) throw StateError(ph.error ?? nativeError ?? '无法处理原片');
          // The camera render owns its output while the editor can render the same photo concurrently.
          scratch = await exports.createTemp('camera-');
          final file = await exportStill(ph, backgroundFolder: scratch);
          issue = FtpIssue.destination;
          final saved = await PlatformServices.current.media.saveToLibrary(file, '${p.basenameWithoutExtension(ph.name)}_dapple.jpg');
          if (!saved) throw StateError('请重新选择导出文件夹');
          ph.exported = true;
          ph.ftpExport = 'done';
          ph.ftpExportMs = timer.elapsedMilliseconds;
        } catch (e) {
          ph.ftpExport = 'failed';
          if (e is FileSystemException && e.osError?.errorCode == 28) issue = FtpIssue.space;
          issue.log(e, file: ph.name);
          ph.ftpExportError = issue.message;
        } finally {
          if (scratch != null) {
            try {
              await scratch.delete(recursive: true);
            } on FileSystemException catch (_) {}
          }
        }
        changed();
      }
    } finally {
      _ftpExporting = false;
    }
  }
}
