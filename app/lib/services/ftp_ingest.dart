import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../camera/receiver/camera_ftp_server.dart';
import '../camera/receiver/ftp_backend.dart';
import '../camera/receiver/ftp_issue.dart';
import '../camera/receiver/receiver.dart';
import '../models.dart';
import 'ingest.dart';
import 'ingest_log.dart';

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

/// What the ingest coordinator needs from the photo library; implemented by
/// the app state (it owns the photo map and its persistence).
abstract class FtpIngestHost {
  bool get isDemo;

  /// The platform has a camera receiver at all (phones and the Mac app).
  bool get receiverPlatform;

  /// Received files stay where the camera put them (macOS) instead of the app inbox.
  bool get desktopFiles;
  AppSettings get settings;
  String get cameraName;

  /// The library, by photo id.
  Map<String, Photo> get photos;

  /// The user removed or trashed this id; it must not come back by itself.
  bool isExcluded(String id);
  void clearExclusion(String id);

  /// Adds a received photo (default base, held while the grid is frozen).
  Photo register(Photo photo);

  /// Listeners only (no save), and listeners plus a save.
  void notify();
  void changed();

  /// New photos arrived: queue processing, desktop exports, detection.
  void photosAdded();
}

/// The receiving side of the library: turns the receiver's transfer events
/// into placeholder, progress and finished photos, reconciles the inbox
/// listing with the library, and pairs RAW + JPEG of one shot. The state it
/// keeps is what the screens read through the app state.
class FtpIngestCoordinator {
  FtpIngestCoordinator({required this.host, required this.receiver});
  final FtpIngestHost host;
  final PhotoReceiver receiver;

  /// Finished uploads since start-up.
  int received = 0;

  /// Transfers in flight, by the camera's file name.
  final Map<String, FtpEvent> transfers = {};
  final Map<String, String> _arriving = {}; // file name -> placeholder photo id
  StreamSubscription<FtpEvent>? _sub;
  Future<void>? _reconciliation;
  bool _again = false, _closed = false;

  /// The source over the receiver's current backend.
  FtpIngestSource get source => FtpIngestSource(receiver.backend, events: receiver.events);

  /// Subscribes to what the receiver publishes (it is the backend's one subscriber).
  void attach({required void Function(Object error) onError}) {
    receiver.attach(onError: onError);
    _sub ??= receiver.events.listen(onEvent);
  }

  /// Tests: fold [event] into the receiver and handle it, synchronously.
  void simulate(FtpEvent event) {
    receiver.applyEvent(event);
    onEvent(event);
  }

  void close() {
    _closed = true;
    unawaited(_sub?.cancel());
  }

  void onEvent(FtpEvent e) {
    if (_closed) return;
    final photos = host.photos;
    switch (e.type) {
      // Receiver state events: the receiver folds them in itself.
      case 'state':
      case 'clients':
      case 'authenticated':
      case 'clientDisconnected':
      case 'addresses':
        break;
      case 'start':
        final name = e.name!;
        transfers[name] = e;
        final id = 'ftp:arr:$name';
        _arriving[name] = id;
        photos[id] = Photo(
            id: id,
            name: host.desktopFiles ? e.filename : name,
            addedMs: DateTime.now().millisecondsSinceEpoch,
            status: PhotoStatus.arriving,
            camera: host.cameraName.isEmpty ? null : host.cameraName);
        host.notify();
        break;
      case 'progress':
        if (e.name != null) transfers[e.name!] = e;
        final ph = photos[_arriving[e.name] ?? ''];
        if (ph != null) {
          final expect = isJpegName(ph.name) ? 12e6 : 40e6;
          ph.progress = ((e.bytes ?? 0) / expect).clamp(0.02, 0.95).toDouble();
          host.notify();
        }
        break;
      case 'failed':
        transfers.remove(e.name);
        final ph = photos[_arriving.remove(e.name) ?? ''];
        if (ph != null) {
          ph.status = PhotoStatus.interrupted;
          host.changed();
        }
        break;
      case 'done':
        transfers.remove(e.name);
        // A completed camera send is an explicit new import, even if the earlier local copy was deleted.
        if (e.name != null) host.clearExclusion('ftp:${e.name}');
        final id = _arriving.remove(e.sourceName ?? e.name);
        if (id != null) photos.remove(id);
        received++;
        if (host.desktopFiles && e.path != null) {
          unawaited(_receivedDesktopFile(e.path!));
          host.notify();
        } else {
          final name = e.name, path = e.path, size = e.size;
          if (name != null && name.isNotEmpty && !p.basename(name).startsWith('.') && path != null && path.isNotEmpty && size != null && size > 0) {
            final added = ingestBatch([IncomingFile(id: 'ftp:$name', name: name, path: path, size: size,
              addedMs: e.modifiedMs != null && e.modifiedMs! > 0 ? e.modifiedMs! : DateTime.now().millisecondsSinceEpoch)]);
            if (!added) host.changed(); // Counter/placeholder/exclusion changes still need publishing for a known file.
          } else {
            host.changed();
            unawaited(scanInbox());
          }
        }
        break;
    }
  }

  Future<void> _receivedDesktopFile(String path) async {
    try {
      final f = await CameraFtpServer.incomingPhoto(path);
      if (f != null) ingest([f]);
    } on FileSystemException catch (e) {
      FtpIssue.inbox.log(e);
      receiver.patch(error: FtpIssue.inbox.message);
      host.notify();
    }
  }

  /// Adds everything the receiver finished receiving that the library does not know yet.
  Future<void> scanInbox() {
    if (host.isDemo || !host.receiverPlatform || _closed) return Future.value();
    _again = true;
    final running = _reconciliation;
    if (running != null) return running;
    final completed = Completer<void>();
    _reconciliation = completed.future;
    unawaited(() async {
      try {
        do {
          _again = false;
          try {
            final files = await source.completedFiles();
            if (_closed) break;
            ingest(files);
          } catch (e) {
            ingestLog('FTP inbox reconciliation failed: $e');
          }
        } while (_again && !_closed);
      } finally {
        _reconciliation = null;
        completed.complete();
      }
    }());
    return completed.future;
  }

  /// RAW+JPEG pairing: a RAW and a JPEG with the same name are one photo (the RAW; the JPEG is kept as
  /// its in-camera look and instant thumbnail). Works whichever of the two arrives first.
  void ingest(List<IncomingFile> files) {
    ingestBatch(files);
  }

  bool ingestBatch(List<IncomingFile> files) {
    final photos = host.photos, settings = host.settings;
    var added = false;
    for (final f in files) {
      if (host.isExcluded(f.id)) continue;
      if (photos.values.any((e) => e.id == f.id || (f.path != null && (e.path == f.path || e.pairedJpeg == f.path)))) continue;
      final stem = pairStem(f.name);
      final desktopCamera = host.desktopFiles && f.id.startsWith('ftp:');
      bool sameShot(Photo other) => isWireless(other.id) && pairStem(other.name) == stem &&
          (!desktopCamera || (settings.ftpRawOnly && other.id.startsWith('ftp:') && other.path != null && f.path != null)) &&
          (other.uri == null) == (f.uri == null) &&
          (other.path == null || f.path == null || p.dirname(other.path!) == p.dirname(f.path!));
      if (isJpegName(f.name)) {
        final raw = photos.values.where((e) => sameShot(e) && isRawName(e.name) && e.pairedJpeg == null);
        if (raw.isNotEmpty) {
          final r = raw.first;
          r.pairedJpeg = f.path;
          r.pairedJpegUri = f.uri;
          if (r.status != PhotoStatus.done) r.previewPath = f.path;
          added = true;
          continue;
        }
      }
      String? pair;
      String? pairUri;
      if (isRawName(f.name)) {
        final jpg = photos.values.where((e) => sameShot(e) && isJpegName(e.name)).take(1).toList();
        for (final j in jpg) {
          pair = j.path;
          pairUri = j.uri;
          photos.remove(j.id);
        }
      }
      final ph = host.register(Photo(id: f.id, name: f.name, addedMs: f.addedMs, path: f.path, uri: f.uri,
          pairedJpeg: pair, pairedJpegUri: pairUri, previewPath: pair));
      if (desktopCamera && settings.ftpAutoExport) {
        if (settings.ftpRawOnly && isJpegName(f.name)) {
          // This is the camera's ready-made preview until the RAW arrives.
          ph.ftpExport = 'skipped';
          ph.previewPath = ph.path;
          ph.status = PhotoStatus.done;
        } else {
          if (settings.ftpStyle != null) ph.edit = ph.edit.copyWith(film: settings.ftpStyle);
          ph.ftpExport = 'queued';
        }
      }
      added = true;
    }
    if (!added) return false;
    host.changed();
    host.photosAdded();
    return true;
  }

  /// Photos that came from the camera (FTP or the USB cable) are paired RAW + JPEG the same way.
  static bool isWireless(String id) => id.startsWith('ftp:') || id.startsWith('usb:');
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
