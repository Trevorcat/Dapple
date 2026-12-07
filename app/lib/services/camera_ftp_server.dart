import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'package:path/path.dart' as p;

import 'ftp_ingest.dart';
import 'ftp_issue.dart';
import 'ingest.dart';

/// Passive FTP receiver for camera stills. Only a completed data transfer
/// publishes an original. A disconnected upload stays in its sibling partial.
class CameraFtpServer implements FtpBackend {
  CameraFtpServer(this.inbox, {required this.receipts, this.bindAddress});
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
    final nics = await NetworkInterface.list(type: InternetAddressType.IPv4);
    return FtpStatus(
      running: _listener != null,
      clients: _clients.length,
      port: _listener?.port ?? 0,
      error: _error,
      root: _root?.path,
      addresses: [
        for (final nic in nics)
          for (final a in nic.addresses) FtpAddress(nic.name, a.address),
      ],
    );
  }

  Future<void> record(String full) {
    if (!isRawName(full) && !isJpegName(full)) return Future.value();
    final write = _journal.then((_) async {
      await receipts.parent.create(recursive: true);
      await receipts.writeAsString('${jsonEncode(full)}\n', mode: FileMode.append, flush: true);
    });
    _journal = write.catchError((Object _) {});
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
final _renameExclusive = DynamicLibrary.process()
    .lookupFunction<Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Uint32), int Function(Pointer<Utf8>, Pointer<Utf8>, int)>('renamex_np');
Future<void> _publish(File from, String to) async {
  if (Platform.isMacOS || Platform.isIOS) {
    using((arena) {
      const renameExcl = 4;
      if (_renameExclusive(from.path.toNativeUtf8(allocator: arena), to.toNativeUtf8(allocator: arena), renameExcl) != 0) {
        throw FileSystemException('Cannot publish original', to);
      }
    });
  } else {
    await from.rename(to);
  }
}

class _TransferFailure implements Exception {
  _TransferFailure(this.cause);
  final Object cause;
  @override
  String toString() => cause.toString();
}

class _CameraConnection {
  _CameraConnection(this.server, this.control, this.root);
  final CameraFtpServer server;
  final Socket control;
  final Directory root;
  String cwd = '/', username = '';
  String? renameFrom;
  final _temporaryUploads = <String>{};
  bool authenticated = false, closed = false, aborted = false;
  int? restart, expected;
  ServerSocket? passive;
  Socket? data;
  Completer<Socket?>? incoming;
  Future<void> chain = Future.value();

  void listen() {
    reply('220 Dapple camera receiver');
    var line = <int>[], pending = 0;
    control.listen(
      (bytes) {
        for (final b in bytes) {
          if (closed) return;
          if (b != 10) {
            if (line.length >= 4096) {
              close();
              return;
            }
            line.add(b);
            continue;
          }
          final command = utf8.decode(line.lastOrNull == 13 ? line.sublist(0, line.length - 1) : line, allowMalformed: true);
          line = [];
          if (command.toUpperCase() == 'ABOR') {
            aborted = true;
            clearData();
          }
          if (++pending > 32) {
            close();
            return;
          }
          chain = chain
              .then((_) async {
                if (!closed) await handle(command);
              })
              .catchError((Object e) {
                if (!closed && e is! _TransferFailure) reply('550 Request failed');
              })
              .whenComplete(() {
                pending--;
              });
        }
      },
      onDone: close,
      onError: (Object _) => close(),
    );
  }

  void reply(String s) {
    if (!closed) control.write('$s\r\n');
  }

  void clearData() {
    final accept = incoming;
    incoming = null;
    if (accept != null && !accept.isCompleted) accept.complete(null);
    passive?.close();
    passive = null;
    data?.destroy();
    data = null;
  }

  void close() {
    if (closed) return;
    closed = true;
    aborted = true;
    clearData();
    control.destroy();
    server._clients.remove(this);
    server._emit(FtpEvent('clients', count: server._clients.length));
  }

  Future<String> path(String arg) async {
    if (arg.contains(RegExp(r'[\x00-\x1f\\]'))) throw const FormatException();
    final parts = <String>[];
    for (final part in (arg.startsWith('/') ? arg : '$cwd/$arg').split('/')) {
      if (part.isEmpty || part == '.') continue;
      if (part == '..') {
        if (parts.isNotEmpty) parts.removeLast();
        continue;
      }
      if (part.startsWith('.')) throw const FormatException();
      parts.add(part);
      if (await FileSystemEntity.type(p.joinAll([root.path, ...parts]), followLinks: false) == FileSystemEntityType.link) {
        throw const FormatException();
      }
    }
    return p.joinAll([root.path, ...parts]);
  }

  String virtual(String full) => full == root.path ? '/' : '/${p.relative(full, from: root.path)}';
  File partial(String full) => File(p.join(p.dirname(full), '${CameraFtpServer.partialPrefix}${p.basename(full)}'));
  Future<File> safePartial(String full) async {
    final file = partial(full);
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type != FileSystemEntityType.notFound && type != FileSystemEntityType.file) throw const FormatException();
    return file;
  }

  String stamp(DateTime t) => t.toUtc().toIso8601String().split('.').first.replaceAll(RegExp('[-T:]'), '');
  Future<void> passiveMode(bool extended) async {
    clearData();
    final listener = await ServerSocket.bind(control.address, 0);
    if (closed) {
      await listener.close();
      return;
    }
    passive = listener;
    final ready = incoming = Completer<Socket?>();
    listener.listen(
      (s) {
        if (closed || s.remoteAddress.address != control.remoteAddress.address || ready.isCompleted) {
          s.destroy();
          return;
        }
        data = s;
        ready.complete(s);
        listener.close();
      },
      onError: (Object _) {
        if (!ready.isCompleted) ready.complete(null);
      },
    );
    final port = listener.port;
    reply(
      extended
          ? '229 Entering Extended Passive Mode (|||$port|)'
          : '227 Entering Passive Mode (${control.address.address.replaceAll('.', ',')},${port ~/ 256},${port % 256})',
    );
  }

  Future<void> transfer(Future<void> Function(Socket s) action) async {
    final ready = incoming;
    if (ready == null) {
      reply('425 Use PASV or EPSV first');
      return;
    }
    aborted = false;
    reply('150 Opening data connection');
    try {
      final s = await ready.future.timeout(const Duration(seconds: 30));
      if (s == null || closed) throw const SocketException('Data connection closed');
      await action(s);
      await s.flush();
      await s.close();
      reply('226 Transfer complete');
    } catch (e) {
      if (!closed) reply('426 Transfer interrupted');
      throw _TransferFailure(e);
    } finally {
      clearData();
    }
  }

  Future<void> store(String full, bool append) async {
    final offset = restart, total = expected;
    restart = null;
    expected = null;
    final key = full.toLowerCase(), name = virtual(full).substring(1);
    if (full == root.path ||
        await FileSystemEntity.type(full, followLinks: false) != FileSystemEntityType.notFound ||
        !await Directory(p.dirname(full)).exists() ||
        !server._writers.add(key)) {
      reply('553 Name unavailable');
      return;
    }
    try {
      final tmp = await safePartial(full);
      final length = await tmp.exists() ? await tmp.length() : 0;
      final start = offset ?? (append ? length : 0);
      if (start > length) {
        reply('551 Invalid restart offset');
        return;
      }
      await transfer((s) async {
        final out = await tmp.open(mode: FileMode.append);
        var received = start;
        var last = DateTime.fromMillisecondsSinceEpoch(0);
        server._emit(FtpEvent('start', name: name, bytes: start, size: total));
        try {
          await out.truncate(start);
          await out.setPosition(start);
          await for (final chunk in s.timeout(const Duration(minutes: 3))) {
            if (closed || aborted) throw const SocketException('Disconnected');
            await out.writeFrom(chunk);
            received += chunk.length;
            final now = DateTime.now();
            if (now.difference(last).inMilliseconds >= 180) {
              server._emit(FtpEvent('progress', name: name, bytes: received, size: total));
              last = now;
            }
          }
          if (closed || aborted || total != null && total != received) throw const SocketException('Incomplete transfer');
          await out.flush();
        } finally {
          await out.close();
        }
        if (closed || aborted || await File(full).exists()) throw const SocketException('Transfer cancelled');
        await server.record(full);
        if (closed || aborted || await File(full).exists()) throw const SocketException('Transfer cancelled');
        await _publish(tmp, full);
        if (!isRawName(full) && !isJpegName(full)) _temporaryUploads.add(full);
        server._completed(FtpEvent('done', name: name, path: full, bytes: received));
      });
    } catch (e) {
      if (!closed && e is! _TransferFailure) reply('550 Cannot store file');
      final cause = e is _TransferFailure ? e.cause : e;
      final issue = FtpIssue.upload(cause);
      server._failed(issue, cause, path: full);
      server._emit(FtpEvent('failed', name: name, error: issue.message));
    } finally {
      server._writers.remove(key);
    }
  }

  Future<void> handle(String command) async {
    final space = command.indexOf(' ');
    final cmd = (space < 0 ? command : command.substring(0, space)).toUpperCase();
    final arg = space < 0 ? '' : command.substring(space + 1);
    switch (cmd) {
      case 'QUIT':
        reply('221 Goodbye');
        await control.flush();
        close();
        return;
      case 'USER':
        username = arg;
        authenticated = false;
        reply('331 Password required');
        return;
      case 'PASS':
        authenticated = username == server._user && arg == server._pass;
        if (!authenticated) server._failed(FtpIssue.login, '530 Login incorrect');
        reply(authenticated ? '230 Logged in' : '530 Login incorrect');
        return;
      case 'FEAT':
        reply('211-Features\r\n UTF8\r\n EPSV\r\n REST STREAM\r\n SIZE\r\n MDTM\r\n MLST type*;size*;modify*;\r\n211 End');
        return;
      case 'SYST':
        reply('215 UNIX Type: L8');
        return;
    }
    if (!authenticated) {
      reply('530 Please log in');
      return;
    }
    switch (cmd) {
      case 'NOOP':
      case 'ABOR':
        reply('200 OK');
      case 'OPTS':
        reply(arg.toUpperCase().startsWith('UTF8') ? '200 UTF8 enabled' : '504 Unsupported option');
      case 'TYPE':
        reply(['I', 'A', 'A N', 'L 8'].contains(arg.toUpperCase()) ? '200 Type set' : '504 Unsupported type');
      case 'MODE':
        reply(arg.toUpperCase() == 'S' ? '200 Stream mode' : '504 Unsupported mode');
      case 'STRU':
        reply(arg.toUpperCase() == 'F' ? '200 File structure' : '504 Unsupported structure');
      case 'PWD':
      case 'XPWD':
        reply('257 "${cwd.replaceAll('"', '""')}"');
      case 'CWD':
      case 'XCWD':
      case 'CDUP':
        final full = await path(cmd == 'CDUP' ? '..' : arg);
        if (await Directory(full).exists()) {
          cwd = virtual(full);
          reply('250 Directory changed');
        } else {
          reply('550 Directory unavailable');
        }
      case 'MKD':
      case 'XMKD':
        final dir = Directory(await path(arg));
        await dir.create(recursive: true);
        reply('257 "${virtual(dir.path).replaceAll('"', '""')}"');
      case 'PASV':
      case 'EPSV':
        await passiveMode(cmd == 'EPSV');
      case 'ALLO':
        final size = int.tryParse(arg);
        expected = size != null && size >= 0 ? size : null;
        reply(expected == null ? '501 Invalid size' : '200 Size noted');
      case 'REST':
        restart = int.tryParse(arg);
        if (restart == null || restart! < 0) {
          restart = null;
          reply('501 Invalid offset');
        } else {
          reply('350 Restart accepted');
        }
      case 'STOR':
      case 'APPE':
        await store(await path(arg), cmd == 'APPE');
      case 'SIZE':
      case 'MDTM':
        final full = await path(arg);
        var file = File(full);
        if (!await file.exists()) file = await safePartial(full);
        if (!await file.exists()) {
          reply('550 File unavailable');
          return;
        }
        reply('213 ${cmd == 'SIZE' ? await file.length() : stamp(await file.lastModified())}');
      case 'LIST':
      case 'NLST':
      case 'MLSD':
        final full = await path(arg.startsWith('-') ? '' : arg);
        await transfer((s) async {
          await for (final f in Directory(full).list(followLinks: false)) {
            final name = p.basename(f.path);
            if (name.startsWith('.') || name.contains(RegExp(r'[\r\n]')) || f is Link) continue;
            final st = await f.stat(), dir = f is Directory;
            final line = cmd == 'NLST'
                ? name
                : cmd == 'MLSD'
                ? 'type=${dir ? 'dir' : 'file'};size=${st.size};modify=${stamp(st.modified)}; $name'
                : '${dir ? 'd' : '-'}rw-r--r-- 1 camera camera ${st.size} Jan 01 00:00 $name';
            s.write('$line\r\n');
          }
        });
      case 'DELE':
        final full = await path(arg), tmp = await safePartial(full);
        if (await tmp.exists() && !server._writers.contains(full.toLowerCase())) {
          await tmp.delete();
          reply('250 Partial removed');
        } else {
          reply('550 Original protected');
        }
      case 'RNFR':
        final full = await path(arg);
        if (_temporaryUploads.contains(full) && await File(full).exists()) {
          renameFrom = full;
          reply('350 Send RNTO');
        } else {
          renameFrom = null;
          reply('550 Original protected');
        }
      case 'RNTO':
        final from = renameFrom;
        renameFrom = null;
        final to = await path(arg);
        if (from == null ||
            await FileSystemEntity.type(to, followLinks: false) != FileSystemEntityType.notFound ||
            server._writers.contains(to.toLowerCase())) {
          reply('550 Rename unavailable');
          return;
        }
        if (!server._writers.add(to.toLowerCase())) {
          reply('450 File busy');
          return;
        }
        try {
          await server.record(to);
          await _publish(File(await path(virtual(from))), to);
          _temporaryUploads.remove(from);
        } finally {
          server._writers.remove(to.toLowerCase());
        }
        reply('250 Renamed');
        server._completed(FtpEvent('done', name: virtual(to).substring(1), path: to));
      default:
        reply('502 Command unavailable');
    }
  }
}
