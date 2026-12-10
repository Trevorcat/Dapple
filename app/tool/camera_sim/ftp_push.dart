import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dapple/camera/net/socket_guard.dart';

import 'faults.dart';

/// Where the camera pushes: the phone's FTP receiver.
class FtpTarget {
  const FtpTarget(this.host, this.port, this.user, this.password, {this.directory = ''});
  final String host, user, password, directory;
  final int port;
}

/// One uploaded file.
class FtpUpload {
  const FtpUpload(this.name, this.bytes);
  final String name;
  final Uint8List bytes;
}

/// The camera's FTP client: logs in, switches to binary, opens a passive data
/// connection and STORs each file (JPEG first, then the RAW, as a camera set
/// to RAW+JPEG does). All of it is sequential on one control connection.
class SimFtpClient {
  SimFtpClient(this.target, this.faults, {void Function(String line)? trace}) : _trace = trace ?? ((_) {});
  final FtpTarget target;
  final SimFaults faults;
  final void Function(String line) _trace;

  Socket? _control;
  bool get connected => _control != null;
  StreamIterator<String>? _lines;

  /// Finished and failed uploads, by file name.
  final completed = <String>[], failed = <String>[];

  Future<(int, String)> _reply() async {
    final lines = _lines!;
    String? first;
    while (await lines.moveNext().timeout(const Duration(seconds: 15))) {
      final line = lines.current;
      first ??= line;
      // multi-line replies end with "NNN text"; continuation lines use "NNN-"
      if (line.length >= 4 && line[3] == ' ') return (int.parse(line.substring(0, 3)), line);
      if (line.length < 4) continue;
    }
    throw SocketException('FTP control closed after ${first ?? 'nothing'}');
  }

  Future<(int, String)> _send(String command) {
    _trace('ftp > ${command.startsWith('PASS') ? 'PASS ***' : command}');
    _control!.write('$command\r\n');
    return _reply();
  }

  Future<void> connect() async {
    final socket = guardSocket(await Socket.connect(target.host, target.port, timeout: const Duration(seconds: 10)), 'sim_ftp');
    socket.setOption(SocketOption.tcpNoDelay, true);
    _control = socket;
    _lines = StreamIterator(socket.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()));
    final banner = await _reply();
    if (banner.$1 != 220) throw StateError('FTP banner ${banner.$2}');
    var r = await _send('USER ${target.user}');
    if (r.$1 == 331) r = await _send('PASS ${target.password}');
    if (r.$1 != 230) throw StateError('FTP login refused: ${r.$2}');
    r = await _send('TYPE I');
    if (r.$1 != 200) throw StateError('FTP TYPE: ${r.$2}');
    if (target.directory.isNotEmpty) {
      await _send('CWD ${target.directory}');
    }
  }

  Future<void> close() async {
    try {
      _control?.write('QUIT\r\n');
      await _control?.flush();
    } catch (_) {}
    _control?.destroy();
    _control = null;
  }

  void dropControl() {
    _control?.destroy();
    _control = null;
  }

  /// Uploads [file]; returns false when a fault cut it short.
  Future<bool> upload(FtpUpload file) async {
    final pasv = await _send('PASV');
    if (pasv.$1 != 227) throw StateError('PASV refused: ${pasv.$2}');
    final nums = RegExp(r'\d+').allMatches(pasv.$2.split('(').last).map((m) => int.parse(m.group(0)!)).toList();
    // The camera dials the address the receiver announced; behind NAT-less Wi-Fi that is the host itself.
    final data = guardSocket(await Socket.connect(target.host, nums[4] * 256 + nums[5], timeout: const Duration(seconds: 10)), 'sim_ftp_data');
    final stor = await _send('STOR ${file.name}');
    if (stor.$1 != 150 && stor.$1 != 125) {
      data.destroy();
      throw StateError('STOR refused: ${stor.$2}');
    }
    final limit = faults.ftpAbortAfterBytes;
    var sent = 0;
    const chunk = 16 * 1024;
    while (sent < file.bytes.length) {
      if (limit != null && sent >= limit) {
        _trace('fault: aborting ${file.name} after $sent bytes');
        if (faults.ftpAbortLosesLink) {
          // The link is gone without a goodbye: nothing arrives, nothing is closed, until the
          // camera finally gives up.
          await Future<void>.delayed(faults.ftpStall);
          dropControl();
          data.destroy();
        } else {
          await data.close();
        }
        failed.add(file.name);
        return false;
      }
      final end = min(min(sent + chunk, file.bytes.length), limit != null && sent < limit ? limit : file.bytes.length);
      data.add(Uint8List.sublistView(file.bytes, sent, end));
      sent = end;
      if (faults.ftpChunkDelay > Duration.zero) {
        await data.flush();
        await Future<void>.delayed(faults.ftpChunkDelay);
      }
    }
    await data.close();
    await data.drain<void>().catchError((Object _) {});
    final done = await _reply();
    if (done.$1 != 226 && done.$1 != 250) {
      failed.add(file.name);
      throw StateError('Transfer not confirmed: ${done.$2}');
    }
    completed.add(file.name);
    return true;
  }

  /// A whole shot: connect if needed, send every file, drop the connection
  /// afterwards when the fault asks for it.
  Future<void> uploadShot(List<FtpUpload> files) async {
    if (_control == null) await connect();
    var first = true;
    for (final f in files) {
      final ok = await upload(f);
      if (!ok) {
        await close();
        return;
      }
      if (first && faults.ftpDropControlAfterFirst) {
        _trace('fault: dropping the FTP control connection');
        dropControl();
        return;
      }
      first = false;
    }
  }
}

/// A repeatable stand-in for RAW data: it only needs a name, a size and bytes.
Uint8List simRawBytes(int shot, int size) {
  final random = Random(shot);
  return Uint8List.fromList([0x49, 0x49, 0x2a, 0x00, for (var i = 4; i < size; i++) random.nextInt(256)]);
}
