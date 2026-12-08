import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;import './ftp_backend.dart';
import '../net/local_network.dart';
import '../../services/ingest.dart';
import '../net/trace.dart';

/// Foreground-only FTP receiver. Partial uploads are never visible to ingest.
class LocalFtpBackend implements FtpBackend {
  LocalFtpBackend({
    required this.root,
    this.network,
    this.timeout = const Duration(seconds: 30),
    this.maxUploadBytes = 2 * 1024 * 1024 * 1024,
  });
  final Directory root;
  final LocalNetwork? network;
  final Duration timeout;
  final int maxUploadBytes;
  final _events = StreamController<FtpEvent>.broadcast();
  final Set<_Client> _clients = {};
  ServerSocket? _server;
  String _user = '', _pass = '';
  Future<void> _lifecycle = Future<void>.value();
  Future<void> _publishBarrier = Future<void>.value();
  Future<File> _publish(
    _Client client,
    File partial,
    String name,
    String token,
  ) {
    final result = _publishBarrier.then((_) async {
      if (client._closed) throw StateError('Receiver stopped');
      var target = p.join(root.path, name);
      var index = 0;
      while (await File(target).exists()) {
        target = p.join(
          root.path,
          '${p.basenameWithoutExtension(name)}_${token}_${index++}${p.extension(name)}',
        );
      }
      if (client._closed) throw StateError('Receiver stopped');
      return partial.rename(target);
    });
    _publishBarrier = result.then<void>((_) {}, onError: (Object e, StackTrace st) => traceSwallowed('local_ftp_backend#3', e, st));
    return result;
  }

  Future<void> _serialize(Future<void> Function() action) {
    final next = _lifecycle.then((_) => action());
    _lifecycle = next.then<void>((_) {}, onError: (Object e, StackTrace st) => traceSwallowed('local_ftp_backend#4', e, st));
    return next;
  }

  @override
  void clearError() {}
  @override
  Stream<FtpEvent> get events => _events.stream;
  void _emit(FtpEvent e) => _events.add(e);
  @override
  Future<void> start({
    required int port,
    required String user,
    required String pass,
  }) => _serialize(() async {
    if (user.isEmpty ||
        ftpPasswordError(user) != null ||
        ftpPasswordError(pass) != null) {
      throw ArgumentError('Invalid FTP credentials');
    }
    await _stop();
    await root.create(recursive: true);
    await for (final entry in root.list(followLinks: false)) {
      if (entry is File &&
          RegExp(r'^\.dapple-ftp-[0-9a-f]+\.part$')
              .hasMatch(p.basename(entry.path))) {
        await entry.delete();
      }
    }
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
  });

  @override
  Future<void> stop() => _serialize(_stop);
  Future<void> _stop() async {
    final s = _server;
    _server = null;
    await s?.close();
    final clients = _clients.toList();
    for (final c in clients) {
      await c.close();
    }
    await Future.wait(clients.map((c) => c.finished.future)).timeout(timeout);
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
    addresses: await network?.addresses() ?? [],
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
  final finished = Completer<void>();
  Timer? _lineDeadline;
  void reply(String s) {
    if (!_closed) socket.write('$s\r\n');
  }

  Future<void> run() async {
    reply('220 Dapple foreground receiver');
    try {
      var buffer = <int>[];
      await for (final chunk in socket.timeout(owner.timeout)) {
        for (final b in chunk) {
          if (buffer.isEmpty) {
            _lineDeadline = Timer(owner.timeout, () {
              unawaited(close());
            });
          }
          buffer.add(b);
          if (buffer.length > 4096) {
            throw const FormatException('FTP line too long');
          }
          if (b == 10) {
            _lineDeadline?.cancel();
            _lineDeadline = null;
            final line = utf8
                .decode(buffer)
                .replaceFirst(RegExp(r'\r?\n$'), '');
            buffer = [];
            await command(line);
            if (_closed) return;
          }
        }
      }
    } catch (e, st) {
    traceSwallowed('local_ftp_backend#1', e, st);
    } finally {
      await close();
      if (!finished.isCompleted) finished.complete();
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
      await _resetPassive();
      _userOk = arg == owner._user;
      _revokeAuthentication();
      reply('331 Password required');
      return;
    }
    if (cmd == 'PASS') {
      final wasAuthenticated = authenticated;
      final valid = _userOk && arg == owner._pass;
      if (!valid) {
        _revokeAuthentication();
        await _resetPassive();
      }
      authenticated = valid;
      reply(authenticated ? '230 Logged in' : '530 Login incorrect');
      if (authenticated && !wasAuthenticated) {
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
        unawaited(_accepted!.future.then<void>((_) {}, onError: (Object e, StackTrace st) => traceSwallowed('local_ftp_backend#5', e, st)));
        final accepted = _accepted!;
        final passive = await ServerSocket.bind(socket.address, 0);
        if (_closed) {
          await passive.close();
          return;
        }
        _passive = passive;
        passive.listen((s) {
          if (_closed ||
              _accepted != accepted ||
              _data != null ||
              s.remoteAddress.address != peer) {
            s.destroy();
            return;
          }
          _data = s;
          accepted.complete(s);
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
          _partial = File(p.join(owner.root.path, '.dapple-ftp-$token.part'));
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
          final complete = await owner._publish(this, _partial!, arg, token);
          final target = complete.path;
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
        } catch (e, st) {
          traceSwallowed('local_ftp_backend#2', e, st);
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

  void _revokeAuthentication() {
    if (!authenticated) return;
    authenticated = false;
    owner._emit(
      FtpEvent(
        'clientDisconnected',
        peer: peer,
        count: owner._clients.where((c) => c.authenticated).length,
      ),
    );
    owner._emit(FtpEvent('clients', count: owner._clients.length));
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _lineDeadline?.cancel();
    _revokeAuthentication();
    socket.destroy();
    await _resetPassive();
    // The transfer's finally block removes its partial after closing the file.
    owner._clients.remove(this);
    owner._emit(FtpEvent('clients', count: owner._clients.length));
  }
}
