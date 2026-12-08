import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../camera/receiver/ftp_backend.dart';
import 'ingest.dart';

/// Camera uploads over FTP: the foreground service writes finished files (never partial ones) into its inbox;
/// this source lists them and signals every completed upload.
class FtpIngestSource implements IngestSource {
  // ignore: prefer_initializing_formals
  FtpIngestSource(this.backend, {Stream<FtpEvent>? events}) : _events = events;
  final FtpBackend backend;

  /// The receiver's published events (the one subscriber of the backend);
  /// the backend's own stream is used only when none is given (tests).
  final Stream<FtpEvent>? _events;

  @override
  String get id => 'ftp';
  @override
  String get label => '相机无线接收';

  @override
  Future<List<IncomingFile>> scan({int? limit, int sinceSec = 0}) async {
    final all = await completedFiles();
    final files = all.where((f) => f.addedMs ~/ 1000 >= sinceSec);
    return (limit == null ? files : files.take(limit)).toList();
  }

  /// Reconciliation consumes the complete finished-file snapshot, independently of paged source scans.
  Future<List<IncomingFile>> completedFiles() async =>
      (await backend.listInbox())
          .where((file) => !p.basename(file.name).startsWith('.'))
          .toList();

  @override
  Stream<void> get changes =>
      (_events ?? backend.events).where((e) => e.type == 'done').map((_) {});
}

/// Where a RAW and a JPEG of the same exposure meet: same name without extension (DSC01234.ARW / DSC01234.JPG).
String pairStem(String name) => p.basenameWithoutExtension(name).toLowerCase();

const _rawExt = {
  '.arw',
  '.raf',
  '.dng',
  '.cr2',
  '.cr3',
  '.nef',
  '.orf',
  '.rw2',
};
const _jpgExt = {'.jpg', '.jpeg', '.png'}; // display-referred stills the engine reads itself (PNG: platform-converted HEIC arrives as 16-bit PNG)
bool isRawName(String name) =>
    _rawExt.contains(p.extension(name).toLowerCase());
bool isJpegName(String name) =>
    _jpgExt.contains(p.extension(name).toLowerCase());

bool fileReadable(String path) {
  try {
    return File(path).existsSync();
  } catch (_) {
    return false;
  }
}
