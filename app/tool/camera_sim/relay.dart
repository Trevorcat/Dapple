import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dapple/camera/ptpip/ptpip_transport.dart';

import 'faults.dart';
import 'http_server.dart';
import 'ptp_server.dart';
import 'sim_jpeg_source.dart';
import 'sim_state.dart';
import 'ssdp_responder.dart';


/// Replaces the camera's address inside the live-view URL of a
/// GetAllExtDevicePropInfo dataset (D278 is a counted UTF-16 string, so its
/// count byte moves with the text). Returns [data] unchanged when the camera's
/// URL is not in it, or when the new text would not fit the count byte.
Uint8List rewriteLiveViewHost(Uint8List data, String from, String to) {
  final needle = SimCameraState.utf16('http://$from');
  final replacement = SimCameraState.utf16('http://$to');
  var out = data;
  var i = 1;
  while (i + needle.length <= out.length) {
    var match = true;
    for (var k = 0; k < needle.length; k++) {
      if (out[i + k] != needle[k]) {
        match = false;
        break;
      }
    }
    if (!match) {
      i++;
      continue;
    }
    // The property carries the URL twice (default and current value), each with its own count.
    final count = out[i - 1] + (to.length - from.length);
    if (count < 1 || count > 255) return data;
    out = Uint8List.fromList([...out.sublist(0, i - 1), count, ...replacement, ...out.sublist(i + needle.length)]);
    i += replacement.length;
  }
  return out;
}

class _TraceWriter {
  _TraceWriter(File file) : _sink = file.openWrite();
  final IOSink _sink;
  final _clock = Stopwatch()..start();
  void add(Map<String, Object?> record) =>
      _sink.writeln(jsonEncode({'t': _clock.elapsedMilliseconds, ...record}));
  Future<void> close() => _sink.close();
}

class _Txn {
  _Txn(this.op, this.params, this.t);
  final int op, t;
  final List<int> params;
  final out = BytesBuilder(copy: false), inn = BytesBuilder(copy: false);
}

/// Sits between a phone and a real camera: relays PTP/IP (15740), HTTP (64321)
/// and answers SSDP by asking the camera, rewriting the camera's address to
/// this machine's in what it relays, and writes everything to a JSONL trace
/// that [CameraReplay] can answer from later.
class CameraRelay {
  CameraRelay({
    required this.cameraHost,
    required this.bind,
    required File trace,
    this.ssdpAddresses = const [],
    this.ptpPort = 15740,
    this.httpPort = 64321,
    this.maxFrames = 200,
    void Function(String)? log,
  }) : _traceFile = trace,
       log = log ?? ((_) {});

  final String cameraHost;
  final InternetAddress bind;
  final List<InternetAddress> ssdpAddresses;
  final int ptpPort, httpPort, maxFrames;
  final void Function(String) log;
  final File _traceFile;
  late final _TraceWriter _trace;
  ServerSocket? _ptp;
  HttpServer? _http;
  final _ssdp = <RawDatagramSocket>[];
  final _sockets = <Socket>{};
  int _frames = 0;

  Future<void> start() async {
    _trace = _TraceWriter(_traceFile)..add({'k': 'meta', 'cameraHost': cameraHost, 'ptpPort': ptpPort, 'httpPort': httpPort});
    _ptp = await ServerSocket.bind(bind, ptpPort);
    _ptp!.listen(_acceptPtp);
    _http = await HttpServer.bind(bind, httpPort);
    _http!.listen(_relayHttp);
    for (final address in ssdpAddresses) {
      final socket = await RawDatagramSocket.bind(address, 1900, reuseAddress: true, reusePort: !Platform.isWindows);
      try {
        socket.joinMulticast(InternetAddress('239.255.255.250'), await interfaceOf(address));
      } catch (_) {}
      socket.listen((e) {
        if (e != RawSocketEvent.read) return;
        Datagram? d;
        while ((d = socket.receive()) != null) {
          unawaited(_relaySsdp(socket, address, d!));
        }
      });
      _ssdp.add(socket);
    }
    log('relay up: phone should use this machine instead of $cameraHost; trace -> ${_traceFile.path}');
  }

  Future<void> stop() async {
    await _ptp?.close();
    await _http?.close(force: true);
    for (final s in _ssdp) {
      s.close();
    }
    for (final s in _sockets.toList()) {
      s.destroy();
    }
    await _trace.close();
  }

  // ------------------------------------------------------------------ SSDP
  Future<void> _relaySsdp(RawDatagramSocket socket, InternetAddress local, Datagram request) async {
    if (!utf8.decode(request.data, allowMalformed: true).toUpperCase().startsWith('M-SEARCH')) return;
    final probe = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    try {
      probe.send(request.data, InternetAddress(cameraHost), 1900);
      final reply = await probe.where((e) => e == RawSocketEvent.read).map((_) => probe.receive()).where((d) => d != null).first.timeout(const Duration(seconds: 2));
      final text = utf8.decode(reply!.data, allowMalformed: true);
      _trace.add({'k': 'ssdp', 'reply': text});
      final rewritten = text.replaceAll(cameraHost, local.address);
      socket.send(utf8.encode(rewritten), request.address, request.port);
    } on TimeoutException {
      log('camera did not answer the SSDP search');
    } finally {
      probe.close();
    }
  }

  // ------------------------------------------------------------------ HTTP
  Future<void> _relayHttp(HttpRequest request) async {
    final client = HttpClient();
    try {
      final upstream = await client.getUrl(Uri(scheme: 'http', host: cameraHost, port: httpPort, path: request.uri.path, query: request.uri.hasQuery ? request.uri.query : null));
      final response = await upstream.close();
      final type = response.headers.contentType;
      request.response.statusCode = response.statusCode;
      if (type != null) request.response.headers.contentType = type;
      final local = request.headers.host ?? bind.address;
      if (type != null && (type.primaryType == 'text' || type.subType.contains('xml'))) {
        final body = BytesBuilder();
        await for (final c in response) {
          body.add(c);
        }
        final bytes = body.takeBytes();
        _trace.add({'k': 'http', 'path': request.uri.path, 'ct': type.toString(), 'body': base64Encode(bytes)});
        request.response.add(utf8.encode(utf8.decode(bytes, allowMalformed: true).replaceAll(cameraHost, local)));
        await request.response.close();
        return;
      }
      _trace.add({'k': 'lvpath', 'path': request.uri.path, 'ct': type?.toString()});
      request.response.bufferOutput = false;
      final buffer = BytesBuilder(copy: false);
      var need = -1;
      await for (final chunk in response) {
        request.response.add(chunk);
        if (_frames >= maxFrames) continue;
        buffer.add(chunk);
        var all = buffer.takeBytes();
        while (true) {
          if (need < 0 && all.length >= 16) {
            final h = ByteData.sublistView(all);
            final image = h.getUint32(0, Endian.little) + h.getUint32(4, Endian.little);
            final focus = h.getUint32(8, Endian.little) + h.getUint32(12, Endian.little);
            need = image > focus ? image : focus;
          }
          if (need < 0 || all.length < need) break;
          _trace.add({'k': 'lv', 'frame': base64Encode(all.sublist(0, need))});
          _frames++;
          all = all.sublist(need);
          need = -1;
        }
        buffer.add(all);
      }
      await request.response.close();
    } catch (e) {
      log('http relay ${request.uri.path}: $e');
      try {
        request.response.statusCode = 502;
        await request.response.close();
      } catch (_) {}
    } finally {
      client.close(force: true);
    }
  }

  // -------------------------------------------------------------- PTP/IP
  Future<void> _acceptPtp(Socket client) async {
    _sockets.add(client);
    final cr = PtpByteReader(client, timeout: const Duration(hours: 1), maxBytes: 32 * 1024 * 1024);
    Socket? up;
    try {
      final first = await cr.packet();
      up = await Socket.connect(cameraHost, ptpPort, timeout: const Duration(seconds: 10));
      _sockets.add(up);
      up.add(first.encode());
      final ur = PtpByteReader(up, timeout: const Duration(hours: 1), maxBytes: 32 * 1024 * 1024);
      final local = client.address.address;
      if (first.type == 1) {
        await _command(client, cr, up, ur, local);
      } else {
        await _events(client, cr, up, ur);
      }
    } catch (e) {
      log('ptp relay ended: ${e.runtimeType}');
    } finally {
      client.destroy();
      up?.destroy();
      _sockets.remove(client);
      if (up != null) _sockets.remove(up);
    }
  }

  Future<void> _events(Socket client, PtpByteReader cr, Socket up, PtpByteReader ur) async {
    Future<void> pump(PtpByteReader from, Socket to, {required bool fromCamera}) async {
      while (true) {
        final p = await from.packet();
        if (fromCamera && p.type == 8 && p.payload.length >= 6) {
          final d = ByteData.sublistView(p.payload);
          _trace.add({'k': 'evt', 'code': d.getUint16(0, Endian.little), 'b64': base64Encode(p.payload)});
        }
        to.add(p.encode());
      }
    }

    await Future.any([pump(cr, up, fromCamera: false), pump(ur, client, fromCamera: true)]);
  }

  Future<void> _command(Socket client, PtpByteReader cr, Socket up, PtpByteReader ur, String local) async {
    final pending = <int, _Txn>{};
    final held = <int, List<PtpPacket>>{};
    Future<void> toCamera() async {
      while (true) {
        final p = await cr.packet();
        final d = ByteData.sublistView(p.payload);
        if (p.type == 6 && p.payload.length >= 10) {
          final txn = _Txn(d.getUint16(4, Endian.little), [for (var i = 10; i + 4 <= p.payload.length; i += 4) d.getUint32(i, Endian.little)], 0);
          pending[d.getUint32(6, Endian.little)] = txn;
        } else if ((p.type == 10 || p.type == 12) && p.payload.length >= 4) {
          pending[d.getUint32(0, Endian.little)]?.out.add(p.payload.sublist(4));
        }
        up.add(p.encode());
      }
    }

    Future<void> toPhone() async {
      while (true) {
        final p = await ur.packet();
        final d = ByteData.sublistView(p.payload);
        final tx = p.payload.length >= 4 ? d.getUint32(0, Endian.little) : -1;
        final txn = p.type == 7 && p.payload.length >= 6 ? pending[d.getUint32(2, Endian.little)] : pending[tx];
        if ((p.type == 10 || p.type == 12) && txn != null) txn.inn.add(p.payload.sublist(4));
        // The property dataset carries the camera's address: hold it back, rewrite, resend.
        if (txn != null && txn.op == 0x9209 && (p.type == 9 || p.type == 10 || p.type == 12)) {
          held.putIfAbsent(tx, () => []).add(p);
          continue;
        }
        if (p.type == 7 && p.payload.length >= 6) {
          final rtx = d.getUint32(2, Endian.little);
          final t = pending.remove(rtx);
          if (t != null) {
            final data = t.inn.takeBytes();
            _trace.add({
              'k': 'ptp',
              'op': t.op,
              'params': t.params,
              if (t.out.length > 0) 'out': base64Encode(t.out.takeBytes()),
              if (data.isNotEmpty) 'in': base64Encode(data),
              'rc': d.getUint16(0, Endian.little),
              'rp': [for (var i = 6; i + 4 <= p.payload.length; i += 4) d.getUint32(i, Endian.little)],
            });
            if (held.containsKey(rtx)) {
              final fixed = rewriteLiveViewHost(data, cameraHost, local);
              held.remove(rtx);
              _sendData(client, rtx, fixed);
            }
          }
        }
        client.add(p.encode());
      }
    }

    await Future.any([toCamera(), toPhone()]);
  }
}

void _sendData(Socket socket, int tx, Uint8List data) {
  socket.add(PtpPacket(9, (ByteData(12)..setUint32(0, tx, Endian.little)..setUint64(4, data.length, Endian.little)).buffer.asUint8List()).encode());
  final head = (ByteData(4)..setUint32(0, tx, Endian.little)).buffer.asUint8List();
  socket.add(PtpPacket(12, Uint8List.fromList([...head, ...data])).encode());
}

class _RecordedFrames implements SimFrameSource {
  _RecordedFrames(this.frames);
  final List<Uint8List> frames;
  @override
  Uint8List next(int index) => frames[index % frames.length];
}

/// Answers PTP/IP, HTTP and SSDP from a trace written by [CameraRelay].
/// Events are not replayed; operations are matched by opcode and parameters.
class CameraReplay {
  CameraReplay(this.file, {required this.bind, this.ssdpAddresses = const [], this.ptpPort = 15740, this.httpPort = 64321, void Function(String)? log})
    : log = log ?? ((_) {});
  final File file;
  final InternetAddress bind;
  final List<InternetAddress> ssdpAddresses;
  final int ptpPort, httpPort;
  final void Function(String) log;
  SimPtpServer? _ptp;
  SimHttpServer? _http;
  SimSsdpResponder? _ssdp;
  final _used = <String, int>{};

  Future<void> start() async {
    final records = [for (final l in await file.readAsLines()) if (l.trim().isNotEmpty) jsonDecode(l) as Map<String, dynamic>];
    final meta = records.firstWhere((r) => r['k'] == 'meta');
    final camera = meta['cameraHost'] as String;
    final ptpRecords = <String, List<Map<String, dynamic>>>{}, byOp = <int, List<Map<String, dynamic>>>{};
    for (final r in records.where((r) => r['k'] == 'ptp')) {
      ptpRecords.putIfAbsent('${r['op']}:${(r['params'] as List).join(',')}', () => []).add(r);
      byOp.putIfAbsent(r['op'] as int, () => []).add(r);
    }
    final state = SimCameraState();
    final server = SimPtpServer(state, SimFaults(), liveViewUrl: (_) => '', trace: log);
    server.responder = (op, params, data, local) {
      final key = '$op:${params.join(',')}';
      final list = ptpRecords[key] ?? byOp[op];
      if (list == null) return (code: 0x2005, params: const <int>[], data: null);
      final n = _used[key] = (_used[key] ?? -1) + 1;
      final r = list[n % list.length];
      var bytes = r['in'] == null ? null : base64Decode(r['in'] as String);
      if (bytes != null && op == 0x9209) bytes = rewriteLiveViewHost(bytes, camera, local);
      return (code: r['rc'] as int, params: List<int>.from(r['rp'] as List), data: bytes);
    };
    await server.start(bind, ptpPort);
    _ptp = server;

    final http = SimHttpServer(state, SimFaults(), frames: _RecordedFrames([for (final r in records.where((r) => r['k'] == 'lv')) base64Decode(r['frame'] as String)]));
    for (final r in records.where((r) => r['k'] == 'http')) {
      final body = utf8.decode(base64Decode(r['body'] as String), allowMalformed: true);
      http.bodies[r['path'] as String] = (ContentType.parse(r['ct'] as String), (host) => Uint8List.fromList(utf8.encode(body.replaceAll(camera, host))));
    }
    http.streamPaths = {for (final r in records.where((r) => r['k'] == 'lvpath')) r['path'] as String};
    await http.start(bind, httpPort);
    _http = http;
    if (ssdpAddresses.isNotEmpty) {
      _ssdp = SimSsdpResponder(state, httpPort: http.port);
      await _ssdp!.start(ssdpAddresses);
    }
    log('replaying ${file.path}: ${ptpRecords.length} distinct operations, ptp $ptpPort http $httpPort');
  }

  Future<void> stop() async {
    await _ssdp?.stop();
    await _ptp?.stop();
    await _http?.stop();
  }
}
