import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'package:path/path.dart' as p;

import '../../services/ftp_ingest.dart';
import 'ftp_backend.dart';
import '../net/local_network.dart';
import '../net/network_platform.dart';
import 'ftp_issue.dart';
import '../../services/ingest.dart';
import '../net/socket_guard.dart';
import '../net/trace.dart';
import 'ftp_protocol.dart';

part 'camera_ftp_connection.dart';

/// Passive FTP receiver for camera stills. Only a completed data transfer
/// publishes an original. A disconnected upload stays in its sibling partial.
class CameraFtpServer implements FtpBackend {
  CameraFtpServer(
    this.inbox, {
    required this.receipts,
    this.bindAddress,
    LocalNetwork? network,
  }) : network = network ?? LocalNetwork(const DartNetworkPlatform());
  final LocalNetwork network;
  final File receipts;
  Future<void> _journal = Future.value();
  final Future<Directory> Function() inbox;
  final InternetAddress? bindAddress;
  final _events = StreamController<FtpEvent>.broadcast();
  final _clients = <_CameraConnection>{};
  final _writers = <String>{};
  ServerSocket? _listener;
  Directory? _root;
  String? _error;
  String? _errorPath;
  String _user = '', _pass = '';
  static const partialPrefix = '.dapple-upload-';

  @override
  Stream<FtpEvent> get events => _events.stream;
  void _emit(FtpEvent e) => _events.add(e);
  void _failed(FtpIssue issue, Object detail, {String? path}) {
    issue.log(detail, file: path == null ? null : p.basename(path));
    _error = issue.message;
    _errorPath = path;
    _emit(FtpEvent('state', running: _listener != null, error: _error));
  }

  @override
  void clearError() {
    if (_error == null) return;
    _error = null;
    _errorPath = null;
    _emit(FtpEvent('state', running: _listener != null));
  }

  void _completed(FtpEvent event) {
    if (_errorPath != null && _errorPath == event.path) clearError();
    _emit(event);
  }

  @override
  Future<void> start({required int port, required String user, required String pass}) async {
    await stop();
    try {
      if (user.isEmpty || pass.isEmpty) throw const FormatException('请填写用户名和密码');
      _root = await inbox();
      await _root!.create(recursive: true);
      _root = Directory(await _root!.resolveSymbolicLinks());
      _user = user;
      _pass = pass;
      final listener = await ServerSocket.bind(bindAddress ?? InternetAddress.anyIPv4, port);
      _listener = listener;
      _error = null;
      _errorPath = null;
      listener.listen((socket) {
        guardSocket(socket, 'camera_ftp');
        final client = _CameraConnection(this, socket, _root!);
        _clients.add(client);
        _emit(FtpEvent('clients', count: _clients.length));
        client.listen();
      }, onError: (Object e) => _failed(FtpIssue.connection, e));
      _emit(FtpEvent('state', running: true));
    } catch (e) {
      _failed(FtpIssue.start(e), e);
      rethrow;
    }
  }

  @override
  Future<void> stop() async {
    final old = _listener;
    _listener = null;
    await old?.close();
    for (final client in _clients.toList()) {
      client.close();
    }
    _emit(FtpEvent('state', running: false, error: _error));
  }

  @override
  Future<FtpStatus> status() async {
    return FtpStatus(
      running: _listener != null,
      clients: _clients.length,
      port: _listener?.port ?? 0,
      error: _error,
      root: _root?.path,
      addresses: await network.addresses(),
    );
  }

  Future<void> record(String full) {
    if (!isRawName(full) && !isJpegName(full)) return Future.value();
    final write = _journal.then((_) async {
      await receipts.parent.create(recursive: true);
      await receipts.writeAsString('${jsonEncode(full)}\n', mode: FileMode.append, flush: true);
    });
    _journal = write.catchError((Object e, StackTrace st) => traceSwallowed('camera_ftp_server#1', e, st));
    return write;
  }

  static Future<IncomingFile?> incomingPhoto(String name) async {
    if (!isRawName(name) && !isJpegName(name)) return null;
    final st = await File(name).stat();
    if (st.type != FileSystemEntityType.file) return null;
    return IncomingFile(id: 'ftp:$name', name: p.basename(name), path: name, addedMs: st.modified.millisecondsSinceEpoch, size: st.size);
  }

  @override
  Future<List<IncomingFile>> listInbox() async {
    await _journal;
    if (!await receipts.exists()) return [];
    final names = <String>{};
    for (final line in await receipts.readAsLines()) {
      try {
        names.add(jsonDecode(line) as String);
      } on FormatException {
        continue;
      }
    }
    final result = <IncomingFile>[];
    for (final name in names) {
      final photo = await incomingPhoto(name);
      if (photo != null) result.add(photo);
    }
    return result;
  }
}

// Darwin's exclusive rename atomically preserves an existing original, including
// one created by Finder or another client between validation and publication.
