import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import 'ftp_ingest.dart';
import 'ingest.dart';

/// Foreground-only FTP receiver. Partial uploads are never visible to ingest.
class LocalFtpBackend implements FtpBackend {
  LocalFtpBackend({
    required this.root,
    this.addressProvider,
    this.timeout = const Duration(seconds: 30),
    this.maxUploadBytes = 2 * 1024 * 1024 * 1024,
  });
  final Directory root;
  final Future<List<FtpAddress>> Function()? addressProvider;
  final Duration timeout;
  final int maxUploadBytes;
  final _events = StreamController<FtpEvent>.broadcast();
  final Set<_Client> _clients = {};
  ServerSocket? _server;
  String _user = '', _pass = '';
  @override
  Stream<FtpEvent> get events => _events.stream;
  void _emit(FtpEvent e) => _events.add(e);
  @override
  Future<void> start({
    required int port,
    required String user,
    required String pass,
  }) async {
    if (user.isEmpty ||
        ftpPasswordError(user) != null ||
        ftpPasswordError(pass) != null) {
      throw ArgumentError('Invalid FTP credentials');
    }
    await stop();
    await root.create(recursive: true);
    _user = user;
    _pass = pass;
    _server = await ServerSocket.bind(InternetAddress.anyIPv4, port);
    _server!.listen((socket) {
      if (_clients.length >= 4) {
        socket.destroy();
        return;
      }
      final c = _Client(this, socket);
      _clients.add(c);
      _emit(FtpEvent('clients', count: _clients.length));
      unawaited(c.run());
    });
    _emit(FtpEvent('state', running: true));
  }

  @override
  Future<void> stop() async {
    final s = _server;
    _server = null;
    await s?.close();
    for (final c in _clients.toList()) {
      await c.close();
    }
    _emit(FtpEvent('state', running: false));
  }

  @override
  Future<FtpStatus> status() async => FtpStatus(
    running: _server != null,
    clients: _clients.length,
    authenticated: _clients.where((e) => e.authenticated).length,
    peers: _clients.where((e) => e.authenticated).map((e) => e.peer).toList(),
    port: _server?.port ?? 0,
    root: root.path,
    addresses: await addressProvider?.call() ?? [],
  );
  @override
  Future<List<IncomingFile>> listInbox() async {
    if (!await root.exists()) return [];
    final out = <IncomingFile>[];
    await for (final f in root.list(followLinks: false)) {
      if (f is! File || p.basename(f.path).startsWith('.')) continue;
      final s = await f.stat();
      out.add(
        IncomingFile(
          id: 'ftp:${p.basename(f.path)}',
          name: p.basename(f.path),
          addedMs: s.modified.millisecondsSinceEpoch,
          path: f.path,
          size: s.size,
        ),
      );
    }
    return out;
  }
}

class _Client {
  _Client(this.owner, this.socket) : peer = socket.remoteAddress.address;
  final LocalFtpBackend owner;
  final Socket socket;
  final String peer;
  bool authenticated = false, _userOk = false, _closed = false;
  ServerSocket? _passive;
  Socket? _data;
  Completer<Socket>? _accepted;
  File? _partial;
  void reply(String s) {
    if (!_closed) socket.write('$s\r\n');
  }

  Future<void> run() async {
    reply('220 Dapple foreground receiver');
    try {
      var buffer = <int>[];
      await for (final chunk in socket.timeout(owner.timeout)) {
        for (final b in chunk) {
          buffer.add(b);
          if (buffer.length > 4096) {
            throw const FormatException('FTP line too long');
          }
          if (b == 10) {
            final line = utf8
                .decode(buffer)
                .replaceFirst(RegExp(r'\r?\n$'), '');
            buffer = [];
            await command(line);
            if (_closed) return;
          }
        }
      }
    } catch (_) {
    } finally {
      await close();
    }
  }

  Future<void> command(String line) async {
    final pos = line.indexOf(' ');
    final cmd = (pos < 0 ? line : line.substring(0, pos)).toUpperCase(),
        arg = pos < 0 ? '' : line.substring(pos + 1);
    if (cmd == 'QUIT') {
      reply('221 Goodbye');
      await socket.flush();
      await close();
      return;
    }
    if (cmd == 'USER') {
      _userOk = arg == owner._user;
      authenticated = false;
      reply('331 Password required');
      return;
    }
    if (cmd == 'PASS') {
      authenticated = _userOk && arg == owner._pass;
      reply(authenticated ? '230 Logged in' : '530 Login incorrect');
      if (authenticated) {
        owner._emit(
          FtpEvent(
            'authenticated',
            peer: peer,
            count: owner._clients.where((c) => c.authenticated).length,
          ),
        );
      }
      return;
    }
    if (!authenticated) {
      reply('530 Login required');
      return;
    }
    switch (cmd) {
      case 'SYST':
        reply('215 UNIX Type: L8');
      case 'FEAT':
        reply('211-Features\r\n EPSV\r\n UTF8\r\n211 End');
      case 'TYPE':
        reply('200 Type set');
      case 'OPTS':
        reply('200 OK');
      case 'PWD':
        reply('257 "/"');
      case 'CWD':
        reply(
          arg == '/' || arg == '.'
              ? '250 Directory changed'
              : '550 Only inbox root supported',
        );
      case 'NOOP':
        reply('200 OK');
      case 'EPSV':
      case 'PASV':
        await _resetPassive();
        _accepted = Completer<Socket>();
        unawaited(_accepted!.future.then<void>((_) {}, onError: (Object _) {}));
        _passive = await ServerSocket.bind(socket.address, 0);
        _passive!.listen((s) {
          if (_data != null || s.remoteAddress.address != peer) {
            s.destroy();
            return;
          }
          _data = s;
          _accepted!.complete(s);
        });
        final port = _passive!.port;
        if (cmd == 'EPSV') {
          reply('229 Entering Extended Passive Mode (|||$port|)');
        } else {
          reply(
            '227 Entering Passive Mode (${socket.address.address.replaceAll('.', ',')},${port >> 8},${port & 255})',
          );
        }
      case 'STOR':
        if (arg.isEmpty ||
            arg == '.' ||
            arg == '..' ||
            arg.startsWith('.') ||
            arg.contains(RegExp(r'[/\\\x00-\x1f]')) ||
            utf8.encode(arg).length > 240) {
          reply('550 Invalid filename');
          return;
        }
        if (_accepted == null) {
          reply('425 Use EPSV or PASV');
          return;
        }
        reply('150 Opening data connection');
        try {
          final data = await _accepted!.future.timeout(owner.timeout);
          final token = Random.secure().nextInt(0x7fffffff).toRadixString(16);
          _partial = File(p.join(owner.root.path, '.$token.part'));
          final output = await _partial!.open(mode: FileMode.write);
          var size = 0;
          owner._emit(
            FtpEvent('start', name: arg, sourceName: arg, peer: peer),
          );
          try {
            await for (final bytes in data.timeout(owner.timeout)) {
              size += bytes.length;
              if (size > owner.maxUploadBytes) {
                throw StateError('Upload size limit');
              }
              await output.writeFrom(bytes);
              owner._emit(
                FtpEvent('progress', name: arg, bytes: size, peer: peer),
              );
            }
            await output.flush();
          } finally {
            await output.close();
          }
          if (_closed) throw StateError('Receiver stopped');
          var target = p.join(owner.root.path, arg);
          if (await File(target).exists()) {
            target = p.join(
              owner.root.path,
              '${p.basenameWithoutExtension(arg)}_$token${p.extension(arg)}',
            );
          }
          final complete = await _partial!.rename(target);
          _partial = null;
          final stat = await complete.stat();
          owner._emit(
            FtpEvent(
              'done',
              name: p.basename(target),
              sourceName: arg,
              path: target,
              bytes: size,
              size: size,
              modifiedMs: stat.modified.millisecondsSinceEpoch,
              peer: peer,
            ),
          );
          reply('226 Transfer complete');
        } catch (_) {
          reply('426 Transfer aborted');
          owner._emit(
            FtpEvent(
              'failed',
              name: arg,
              peer: peer,
              error: 'Upload incomplete',
            ),
          );
        } finally {
          await _partial?.delete().catchError((_) => _partial!);
          _partial = null;
          await _resetPassive();
        }
      default:
        reply('502 Command not supported');
    }
  }

  Future<void> _resetPassive() async {
    if (_accepted != null && !_accepted!.isCompleted) {
      _accepted!.completeError(StateError('Passive connection closed'));
    }
    _data?.destroy();
    _data = null;
    await _passive?.close();
    _passive = null;
    _accepted = null;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    socket.destroy();
    await _resetPassive();
    // The transfer's finally block removes its partial after closing the file.
    owner._clients.remove(this);
    owner._emit(FtpEvent('clientDisconnected', peer: peer));
    owner._emit(FtpEvent('clients', count: owner._clients.length));
  }
}
