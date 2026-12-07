import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'ingest.dart';

const MethodChannel _ftp = MethodChannel('dapple/ftp');
const EventChannel _ftpEvents = EventChannel('dapple/ftp_events');

/// A usable local address of the phone (Wi-Fi client or hotspot interface).
class FtpAddress {
  FtpAddress(this.iface, this.ip, {this.hotspot});
  final String iface;
  final String ip;
  final bool? hotspot;

  /// Interfaces that are the phone's own hotspot.
  bool get isHotspot =>
      hotspot ??
      (iface.startsWith('ap') ||
          iface.startsWith('swlan') ||
          iface.startsWith('softap'));

  bool get isUsable {
    if (!isHotspot &&
        !iface.startsWith('wlan') &&
        !iface.startsWith('wifi') &&
        !iface.startsWith('eth') &&
        !iface.startsWith('en') &&
        !iface.startsWith('bridge')) {
      return false;
    }
    final address = InternetAddress.tryParse(ip);
    if (address == null ||
        address.type != InternetAddressType.IPv4 ||
        address.isLoopback ||
        address.isLinkLocal) {
      return false;
    }
    return address.rawAddress.first > 0 && address.rawAddress.first < 224;
  }
}

class FtpStatus {
  FtpStatus({
    this.running = false,
    this.clients = 0,
    this.authenticated = 0,
    this.peers = const [],
    this.port = 0,
    this.error,
    this.root,
    this.addresses = const [],
  });
  final bool running;
  final int clients;
  final int authenticated;
  final List<String> peers;
  final int port;
  final String? error;
  final String? root;
  final List<FtpAddress> addresses;
}

class FtpEvent {
  FtpEvent(
    this.type, {
    this.name,
    this.sourceName,
    this.path,
    this.bytes,
    this.size,
    this.count,
    this.running,
    this.error,
    this.modifiedMs,
    this.peer,
  });
  final String? peer;
  final String type; // clients | start | progress | done | failed | state
  final String? name;
  final String? sourceName;
  final String? path;
  final int? bytes;
  final int? size;
  final int? count;
  final bool? running;
  final String? error;
  final int? modifiedMs;

  String get filename => p.posix.basename(name ?? '');
  String? get folder {
    final parent = p.posix.dirname(name ?? '');
    return parent == '.' ? null : parent;
  }
  double? get fraction => (size ?? 0) > 0 ? ((bytes ?? 0) / size!).clamp(0.0, 1.0) : null;

  factory FtpEvent.fromMap(Map m) => FtpEvent(
    m['type'] as String,
    peer: m['peer'] as String?,
    name: m['name'] as String?,
    sourceName: m['sourceName'] as String?,
    path: m['path'] as String?,
    bytes: (m['bytes'] as num?)?.toInt(),
    size: (m['size'] as num?)?.toInt(),
    count: (m['count'] as num?)?.toInt(),
    running: m['running'] as bool?,
    error: m['error'] as String?,
    modifiedMs: (m['modifiedMs'] as num?)?.toInt(),
  );
}

/// Kotlin FtpService access.
abstract class FtpBackend {
  Future<void> start({
    required int port,
    required String user,
    required String pass,
  });
  Future<void> stop();
  Future<FtpStatus> status();
  Future<List<IncomingFile>> listInbox();
  Stream<FtpEvent> get events;
}

class ChannelFtpBackend implements FtpBackend {
  late final Stream<FtpEvent> _events = _ftpEvents.receiveBroadcastStream().map(
    (e) => FtpEvent.fromMap(e as Map),
  );
  @override
  Future<void> start({
    required int port,
    required String user,
    required String pass,
  }) async {
    await _ftp.invokeMethod<bool>('start', {
      'port': port,
      'user': user,
      'pass': pass,
    });
  }

  @override
  Future<void> stop() async {
    await _ftp.invokeMethod<bool>('stop');
  }

  @override
  Future<FtpStatus> status() async {
    final m = await _ftp.invokeMapMethod<String, dynamic>('status');
    if (m == null) return FtpStatus();
    return FtpStatus(
      running: m['running'] == true,
      clients: (m['clients'] as num?)?.toInt() ?? 0,
      authenticated: (m['authenticated'] as num?)?.toInt() ?? 0,
      peers: (m['peers'] as List? ?? []).cast<String>(),
      port: (m['port'] as num?)?.toInt() ?? 0,
      error: m['error'] as String?,
      root: m['root'] as String?,
      addresses: [
        for (final a in (m['addresses'] as List? ?? const []))
          FtpAddress(
            (a as Map)['iface'] as String,
            a['ip'] as String,
            hotspot: a['hotspot'] as bool?,
          ),
      ].where((a) => a.isUsable).toList(),
    );
  }

  @override
  Future<List<IncomingFile>> listInbox() async {
    final rows = await _ftp.invokeListMethod<Map>('listInbox');
    return [
      for (final r in rows ?? const <Map>[])
        IncomingFile(
          id: 'ftp:${r['uri'] ?? r['name']}',
          uri: r['uri'] as String?,
          name: r['name'] as String,
          addedMs: (r['modifiedMs'] as num).toInt(),
          path: r['path'] as String,
          size: (r['size'] as num).toInt(),
        ),
    ];
  }

  @override
  Stream<FtpEvent> get events => _events;

  Future<List<String>> legacyFiles() async => await _ftp.invokeListMethod<String>('legacyFiles') ?? [];
  Future<List<Map>> migrateLegacy(List<String> paths) async =>
      await _ftp.invokeListMethod<Map>('migrateLegacy', {'paths': paths}) ?? [];
}

/// Camera uploads over FTP: the foreground service writes finished files (never partial ones) into its inbox;
/// this source lists them and signals every completed upload.
class FtpIngestSource implements IngestSource {
  FtpIngestSource(this.backend);
  final FtpBackend backend;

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
      backend.events.where((e) => e.type == 'done').map((_) {});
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

/// Camera credentials: a short password without look-alike characters.
String generateFtpPassword([Random? rng]) {
  const alphabet = 'abcdefghjkmnpqrstuvwxyzACDEFGHJKLMNPQRTUVWXY346789';
  final r = rng ?? Random.secure();
  return String.fromCharCodes(
    List.generate(8, (_) => alphabet.codeUnitAt(r.nextInt(alphabet.length))),
  );
}

/// FTP commands are line-delimited. Otherwise the password is literal, including spaces and Unicode.
String? ftpPasswordError(String value) =>
    value.contains(RegExp(r'[\r\n\x00]')) ? '密码不能包含换行或空字符' : null;

/// Best address to show first: a hotspot interface when the phone is the access point, else Wi-Fi.
FtpAddress? preferredAddress(List<FtpAddress> l) {
  final usable = l.where((a) => a.isUsable).toList()
    ..sort((a, b) {
      final priority = (a.isHotspot ? 0 : 1).compareTo(b.isHotspot ? 0 : 1);
      if (priority != 0) return priority;
      final iface = a.iface.compareTo(b.iface);
      return iface != 0 ? iface : a.ip.compareTo(b.ip);
    });
  return usable.firstOrNull;
}

bool fileReadable(String path) {
  try {
    return File(path).existsSync();
  } catch (_) {
    return false;
  }
}
