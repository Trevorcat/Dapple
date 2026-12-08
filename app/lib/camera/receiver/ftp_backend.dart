import 'dart:async';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../../services/ingest.dart';
import '../net/channel_call.dart';
import '../net/local_network.dart';

const MethodChannel _ftp = MethodChannel('dapple/ftp');
const EventChannel _ftpEvents = EventChannel('dapple/ftp_events');
const _slow = Duration(seconds: 30); // service start/stop and inbox listing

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
  final List<LocalAddress> addresses;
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

  /// Forgets a sticky error the backend reports (default: none to forget).
  void clearError() {}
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
    await channelCall(
      'ftp.start',
      _slow,
      () => _ftp.invokeMethod<bool>('start', {'port': port, 'user': user, 'pass': pass}),
    );
  }

  @override
  Future<void> stop() async {
    await channelCall('ftp.stop', _slow, () => _ftp.invokeMethod<bool>('stop'));
  }

  @override
  Future<FtpStatus> status() async {
    final m = await channelCall(
      'ftp.status',
      ChannelDeadlines.quick,
      () => _ftp.invokeMapMethod<String, dynamic>('status'),
    );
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
          LocalAddress(
            (a as Map)['iface'] as String,
            a['ip'] as String,
            hotspot: a['hotspot'] as bool?,
          ),
      ].where((a) => a.isUsable).toList(),
    );
  }

  @override
  Future<List<IncomingFile>> listInbox() async {
    final rows = await channelCall('ftp.listInbox', _slow, () => _ftp.invokeListMethod<Map>('listInbox'));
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
  void clearError() {}
  @override
  Stream<FtpEvent> get events => _events;

  Future<List<String>> legacyFiles() async =>
      await channelCall<List<String>?>('ftp.legacyFiles', _slow, () => _ftp.invokeListMethod<String>('legacyFiles')) ?? [];
  Future<List<Map>> migrateLegacy(List<String> paths) async =>
      await channelCall<List<Map>?>(
        'ftp.migrateLegacy',
        _slow,
        () => _ftp.invokeListMethod<Map>('migrateLegacy', {'paths': paths}),
      ) ??
      [];
}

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

