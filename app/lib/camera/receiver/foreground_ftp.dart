import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../services/ftp_ingest.dart';
import 'ftp_backend.dart';
import '../net/local_network.dart';
import '../net/network_platform.dart';
import '../../services/ingest.dart';
import '../net/trace.dart';

/// Foreground camera receiver for iOS. Each data connection is passive and tied to its control peer.
class ForegroundFtp implements FtpBackend {
  ForegroundFtp(this.folder, {LocalNetwork? network})
    : network = network ?? LocalNetwork(const DartNetworkPlatform());
  final LocalNetwork network;
  final Future<Directory> Function() folder;
  final _events = StreamController<FtpEvent>.broadcast();
  final _clients = <_Session>{};
  ServerSocket? _server;
  Directory? _root;
  String? _error;
  int _generation = 0;

  @override
  void clearError() {}
  @override
  Stream<FtpEvent> get events => _events.stream;
  @override
  Future<void> start({
    required int port,
    required String user,
    required String pass,
  }) async {
    final generation = ++_generation;
    await _shutdown();
    if (user.isEmpty || pass.isEmpty) throw ArgumentError('需要 FTP 用户名和密码');
    try {
      _root = await folder();
      if (generation != _generation) return;
      final server = await ServerSocket.bind(InternetAddress.anyIPv4, port);
      if (generation != _generation) {
        await server.close();
        return;
      }
      _server = server;
      _error = null;
      server.listen((socket) {
        if (_clients.length >= 8) {
          socket.destroy();
          return;
        }
        final session = _Session(socket, _root!, user, pass, _events.add);
        _clients.add(session);
        _events.add(FtpEvent('clients', count: _clients.length));
        unawaited(
          session.run().whenComplete(() {
            _clients.remove(session);
            _events.add(FtpEvent('clients', count: _clients.length));
          }),
        );
      });
      _events.add(FtpEvent('state', running: true));
    } catch (e) {
      _error = e.toString();
      rethrow;
    }
  }

  @override
  Future<void> stop() {
    _generation++;
    return _shutdown();
  }

  Future<void> _shutdown() async {
    final server = _server;
    _server = null;
    for (final c in _clients.toList()) {
      c.close();
    }
    await server?.close();
    if (server != null) _events.add(FtpEvent('state', running: false));
  }

  @override
  Future<FtpStatus> status() async => FtpStatus(
    running: _server != null,
    port: _server?.port ?? 0,
    error: _error,
    clients: _clients.length,
    root: (_root ??= await folder()).path,
    addresses: await network.addresses(),
  );

  @override
  Future<List<IncomingFile>> listInbox() async {
    final root = _root ??= await folder();
    final out = <IncomingFile>[];
    await for (final item in root.list(recursive: true, followLinks: false)) {
      final relative = p.relative(item.path, from: root.path);
      if (item is! File ||
          p.split(relative).any((s) => s.startsWith('.')) ||
          !isCameraOriginal(item.path)) {
        continue;
      }
      final stat = await item.stat();
      out.add(
        IncomingFile(
          id: 'ftp:$relative',
          name: p.basename(item.path),
          path: item.path,
          addedMs: stat.modified.millisecondsSinceEpoch,
          size: stat.size,
        ),
      );
    }
    return out..sort((a, b) => a.addedMs.compareTo(b.addedMs));
  }
}

bool isCameraOriginal(String name) =>
    isRawName(name) ||
    isJpegName(name) ||
    {
      '.heif',
      '.heic',
      '.tif',
      '.tiff',
      '.avif',
      '.webp',
    }.contains(p.extension(name).toLowerCase());

class _Session {
  _Session(this.control, this.root, this.user, this.pass, this.emit);
  final Socket control;
  final Directory root;
  final String user, pass;
  final void Function(FtpEvent) emit;
  ServerSocket? _listener;
  Socket? _data;
  Completer<Socket?>? _waiting;
  bool _closed = false;
  String _cwd = '/';
  void _reply(String s) => control.write('$s\r\n');

  void _closeData() {
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) waiting.complete(null);
    _waiting = null;
    _data?.destroy();
    _data = null;
    unawaited(_listener?.close());
    _listener = null;
  }

  void close() {
    _closed = true;
    _closeData();
    control.destroy();
  }

  Future<void> run() async {
    var named = false, authenticated = false, attempts = 0;
    try {
      _reply('220 Dapple');
      var line = <int>[];
      await for (final chunk in control.timeout(const Duration(minutes: 5))) {
        for (final byte in chunk) {
          if (byte != 10) {
            if (line.length >= 2048) return;
            line.add(byte);
            continue;
          }
          final command = utf8.decode(line, allowMalformed: true).trimRight();
          line = [];
          final split = command.indexOf(' ');
          final verb = (split < 0 ? command : command.substring(0, split))
              .toUpperCase();
          final arg = split < 0 ? '' : command.substring(split + 1).trimLeft();
          switch (verb) {
            case 'QUIT':
              _reply('221 Bye');
              await control.flush();
              return;
            case 'USER':
              named = arg == user;
              authenticated = false;
              _reply('331 Password required');
            case 'PASS':
              authenticated = named && arg == pass;
              _reply(authenticated ? '230 Logged in' : '530 Login incorrect');
              if (!authenticated && ++attempts >= 5) {
                await control.flush();
                return;
              }
            case 'SYST':
              _reply('215 UNIX Type: L8');
            case 'FEAT':
              _reply('211-Features\r\n UTF8\r\n EPSV\r\n SIZE\r\n211 End');
            case 'NOOP':
            case 'OPTS':
              _reply('200 OK');
            default:
              if (!authenticated) {
                _reply('530 Login required');
                continue;
              }
              try {
                await _command(verb, arg);
              } catch (e, st) {
                traceSwallowed('foreground_ftp#1', e, st);
                _closeData();
                _reply('550 Request failed');
              }
          }
        }
      }
    } on Exception {
      /* peer disconnected or timed out */
    } finally {
      close();
    }
  }

  // Reject hidden names and symlinks, including links in ancestor directories supplied through Files.
  String _path(String arg) {
    if (arg.contains(RegExp(r'[\x00-\x1f\\]'))) throw const FormatException();
    final virtual = p.posix.normalize(p.posix.join(_cwd, arg));
    final parts = p.posix.split(virtual).where((s) => s != '/');
    var local = root.path;
    for (final part in parts) {
      if (part.startsWith('.')) throw const FormatException();
      local = p.join(local, part);
      if (FileSystemEntity.typeSync(local, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const FormatException();
      }
    }
    return local;
  }

  Future<void> _passive(bool extended) async {
    _closeData();
    final listener = await ServerSocket.bind(control.address, 0);
    if (_closed) {
      await listener.close();
      return;
    }
    _listener = listener;
    final waiting = _waiting = Completer<Socket?>();
    listener.listen(
      (socket) {
        if (socket.remoteAddress.address != control.remoteAddress.address ||
            waiting.isCompleted) {
          socket.destroy();
          return;
        }
        _data = socket;
        waiting.complete(socket);
      },
      onError: (Object _) {
        if (!waiting.isCompleted) waiting.complete(null);
      },
    );
    final port = listener.port;
    _reply(
      extended
          ? '229 Entering Extended Passive Mode (|||$port|)'
          : '227 Entering Passive Mode (${control.address.address.replaceAll('.', ',')},${port ~/ 256},${port % 256})',
    );
  }

  Future<void> _command(String verb, String arg) async {
    switch (verb) {
      case 'TYPE':
      case 'MODE':
      case 'STRU':
      case 'ALLO':
        _reply('200 OK');
      case 'PWD':
      case 'XPWD':
        _reply('257 "$_cwd"');
      case 'CWD':
      case 'CDUP':
        final path = _path(verb == 'CDUP' ? '..' : arg);
        if (!Directory(path).existsSync()) {
          _reply('550 No such directory');
          return;
        }
        _cwd = p.posix.normalize('/${p.relative(path, from: root.path)}');
        _reply('250 OK');
      case 'MKD':
      case 'XMKD':
        final dir = Directory(_path(arg));
        await dir.create(recursive: true);
        _reply('257 Directory ready');
      case 'PASV':
      case 'EPSV':
        await _passive(verb == 'EPSV');
      case 'SIZE':
        final file = File(_path(arg));
        _reply('213 ${await file.length()}');
      case 'REST':
        _reply(arg == '0' ? '350 Ready' : '504 Resume unavailable');
      case 'STOR':
      case 'LIST':
      case 'NLST':
      case 'MLSD':
        final waiting = _waiting;
        if (waiting == null) {
          _reply('425 Use passive mode first');
          return;
        }
        final path = _path(arg);
        _reply('150 Opening data connection');
        final socket = await waiting.future.timeout(
          const Duration(seconds: 30),
          onTimeout: () => null,
        );
        if (socket == null) {
          _closeData();
          _reply('425 No data connection');
          return;
        }
        try {
          if (verb == 'STOR') {
            await _upload(path, socket);
          } else {
            await for (final e in Directory(path).list(followLinks: false)) {
              final name = p.basename(e.path);
              if (name.startsWith('.') ||
                  name.contains(RegExp(r'[\r\n]')) ||
                  e is Link) {
                continue;
              }
              final stat = await e.stat();
              final dir = e is Directory;
              final entry = switch (verb) {
                'NLST' => name,
                'MLSD' =>
                  'type=${dir ? "dir" : "file"};size=${stat.size}; $name',
                _ =>
                  '${dir ? "d" : "-"}rw-r--r-- 1 ftp ftp ${stat.size} Jan 01 00:00 $name',
              };
              socket.write('$entry\r\n');
            }
            await socket.flush();
          }
          await socket.close();
          _reply('226 Transfer complete');
        } finally {
          _closeData();
        }
      default:
        _reply('502 Command unavailable');
    }
  }

  Future<void> _upload(String path, Socket socket) async {
    if (!isCameraOriginal(path)) throw const FormatException();
    final name = p.basename(path);
    final dir = Directory(p.dirname(path));
    await dir.create(recursive: true);
    // iOS temp and Documents are on the same data volume. A killed upload stays outside File Sharing.
    final staging = await Directory.systemTemp.createTemp('dapple-ftp-');
    final part = File(p.join(staging.path, 'data'));
    emit(FtpEvent('start', name: name));
    try {
      final output = await part.open(mode: FileMode.write);
      var bytes = 0, reported = 0;
      try {
        await for (final chunk in socket.timeout(const Duration(seconds: 60))) {
          await output.writeFrom(chunk);
          bytes += chunk.length;
          if (bytes - reported >= 512 * 1024) {
            reported = bytes;
            emit(FtpEvent('progress', name: name, bytes: bytes));
          }
        }
        await output.flush();
      } finally {
        await output.close();
      }
      if (_closed || bytes == 0) {
        throw const FileSystemException('Incomplete transfer');
      }
      // Synchronous selection and rename serialize collisions between camera sessions on this isolate.
      var target = path;
      for (
        var n = 1;
        FileSystemEntity.typeSync(target, followLinks: false) !=
            FileSystemEntityType.notFound;
        n++
      ) {
        target = '${p.withoutExtension(path)}_$n${p.extension(path)}';
      }
      part.renameSync(target);
      emit(FtpEvent('done', name: name, bytes: bytes, path: target));
    } catch (e, st) {
      traceSwallowed('foreground_ftp#2', e, st);
      emit(FtpEvent('failed', name: name));
      rethrow;
    } finally {
      if (await part.exists()) await part.delete();
      await staging.delete();
    }
  }
}
