import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dapple/camera/ptpip/ptpip_transport.dart';
import 'package:dapple/camera/vendors/sony/ptp/sony_control.dart';

import 'faults.dart';
import 'sim_state.dart';

typedef SimTrace = void Function(String line);

/// What the camera does when it takes a picture.
typedef ShotHandler = void Function(int number);

/// PTP/IP responder with the Sony operations the driver uses. One instance
/// serves any number of connections; each has a command and an event channel.
class SimPtpServer {
  SimPtpServer(this.state, this.faults, {required this.liveViewUrl, this.onShot, SimTrace? trace})
    : trace = trace ?? ((_) {});

  final SimCameraState state;
  final SimFaults faults;

  /// The live-view URL for a client that reached us on [localHost].
  final String Function(String localHost) liveViewUrl;
  final ShotHandler? onShot;
  final SimTrace trace;

  ServerSocket? _server;
  final _sessions = <int, _Session>{};
  final _guids = <String>{};
  int _nextConnection = 1;
  Timer? _dropTimer;
  bool _dropArmed = false;

  /// Number of PTP sessions opened so far (tests wait on reconnects).
  int connections = 0;
  int get port => _server!.port;
  final opLog = <int>[];

  Future<void> start(InternetAddress address, int port) async {
    _server = await ServerSocket.bind(address, port, shared: false);
    _server!.listen(_accept, onError: (Object e) => trace('ptp accept error $e'));
  }

  Future<void> stop() async {
    _dropTimer?.cancel();
    await _server?.close();
    dropConnections();
  }

  /// Closes every client now (a Wi-Fi drop).
  void dropConnections() {
    for (final s in _sessions.values.toList()) {
      s.destroy();
    }
    _sessions.clear();
  }

  void emitEvent(int code, List<int> params) {
    final payload = ByteData(6 + params.length * 4)
      ..setUint16(0, code, Endian.little)
      ..setUint32(2, 0xffffffff, Endian.little);
    for (var i = 0; i < params.length; i++) {
      payload.setUint32(6 + i * 4, params[i], Endian.little);
    }
    final bytes = PtpPacket(8, payload.buffer.asUint8List()).encode();
    for (final s in _sessions.values) {
      s.event?.add(bytes);
    }
  }

  void _armDrop() {
    final after = faults.dropAfter;
    if (after == null || (_dropArmed && !faults.dropRepeat)) return;
    _dropArmed = true;
    _dropTimer?.cancel();
    _dropTimer = Timer(after, () {
      trace('fault: dropping connections');
      dropConnections();
    });
  }

  Future<void> _accept(Socket socket) async {
    socket.setOption(SocketOption.tcpNoDelay, true);
    final reader = PtpByteReader(socket, timeout: const Duration(hours: 1), maxBytes: 16 * 1024 * 1024);
    try {
      final first = await reader.packet();
      if (first.type == 1) {
        await _commandChannel(socket, reader, first);
      } else if (first.type == 3) {
        await _eventChannel(socket, reader, first);
      } else {
        socket.destroy();
      }
    } catch (e) {
      trace('ptp connection ended: ${e.runtimeType}');
      socket.destroy();
    }
  }

  Future<void> _commandChannel(Socket socket, PtpByteReader reader, PtpPacket init) async {
    final payload = init.payload;
    final guid = payload.length >= 16 ? payload.sublist(0, 16).join(',') : '';
    if (faults.requirePairing && !_guids.contains(guid)) {
      if (!faults.pairingOpen) {
        socket.add(PtpPacket(5, Uint8List(4)..buffer.asByteData().setUint32(0, 2, Endian.little)).encode());
        await socket.flush();
        socket.destroy();
        return;
      }
    }
    _guids.add(guid);
    final id = _nextConnection++;
    connections++;
    final session = _Session(id, socket, guid);
    _sessions[id] = session;
    _armDrop();
    final ack = BytesBuilder()
      ..add((ByteData(4)..setUint32(0, id, Endian.little)).buffer.asUint8List())
      ..add(Uint8List(16))
      ..add(SimCameraState.utf16(state.model))
      ..add([0, 0, 0, 0, 1, 0]);
    socket.add(PtpPacket(2, ack.takeBytes()).encode());
    try {
      while (true) {
        final p = await reader.packet();
        if (p.type != 6) throw const FormatException('expected an operation request');
        await _operation(session, reader, p);
      }
    } finally {
      _sessions.remove(id);
      session.destroy();
    }
  }

  Future<void> _eventChannel(Socket socket, PtpByteReader reader, PtpPacket init) async {
    final id = init.payload.length >= 4 ? ByteData.sublistView(init.payload).getUint32(0, Endian.little) : -1;
    final session = _sessions[id];
    if (session == null) {
      socket.destroy();
      return;
    }
    session.event = socket;
    socket.add(PtpPacket(4, Uint8List(0)).encode());
    try {
      while (true) {
        final p = await reader.packet();
        if (p.type == 13) socket.add(PtpPacket(14, Uint8List(0)).encode());
      }
    } finally {
      session.event = null;
    }
  }

  // ------------------------------------------------------------ operations
  Future<void> _operation(_Session s, PtpByteReader reader, PtpPacket request) async {
    final d = ByteData.sublistView(request.payload);
    final phase = d.getUint32(0, Endian.little);
    final op = d.getUint16(4, Endian.little);
    final tx = d.getUint32(6, Endian.little);
    final params = [for (var i = 10; i + 4 <= request.payload.length; i += 4) d.getUint32(i, Endian.little)];
    var data = Uint8List(0);
    if (phase == 2) {
      final out = BytesBuilder(copy: false);
      while (true) {
        final p = await reader.packet();
        if (p.type == 9) continue;
        if (p.type != 10 && p.type != 12) throw const FormatException('unexpected data packet');
        out.add(p.payload.sublist(4));
        if (p.type == 12) break;
      }
      data = out.takeBytes();
    }
    opLog.add(op);
    if (faults.responseDelay > Duration.zero) await Future<void>.delayed(faults.responseDelay);
    if (faults.busyOps > 0) {
      faults.busyOps--;
      return _reply(s, tx, 0x2019);
    }
    final result = _handle(s, op, params, data);
    return _reply(s, tx, result.code, params: result.params, data: result.data);
  }

  ({int code, List<int> params, Uint8List? data}) _ok({List<int> params = const [], Uint8List? data}) =>
      (code: 0x2001, params: params, data: data);
  ({int code, List<int> params, Uint8List? data}) _fail(int code) => (code: code, params: const [], data: null);

  /// Answers an operation before the built-in model does (replay of a recorded trace).
  ({int code, List<int> params, Uint8List? data})? Function(int op, List<int> params, Uint8List data, String localHost)? responder;

  ({int code, List<int> params, Uint8List? data}) _handle(_Session s, int op, List<int> params, Uint8List data) {
    final replayed = responder?.call(op, params, data, s.localHost);
    if (replayed != null) return replayed;
    switch (op) {
      case 0x1001:
        return _ok(data: state.deviceInfo());
      case 0x1002 || 0x9210 || 0x1003:
        return _ok();
      case 0x9201:
        return _ok(data: Uint8List(8));
      case 0x9202:
        return _ok(data: state.extDeviceInfo(version: params.isEmpty ? 300 : params[0]));
      case 0x9216:
        return _ok(params: [state.vendorVersion]);
      case 0x9209:
        return _ok(data: state.allProperties(liveViewUrl(s.localHost)));
      case 0x9205:
        return _writeProperty(params, data);
      case 0x9207:
        return _control(params, data);
      case 0x1008:
        return _ok(data: _objectInfo());
      case 0x1009:
        return _ok(data: _object(params.isEmpty ? 0 : params[0]));
      default:
        return _fail(0x2005);
    }
  }

  ({int code, List<int> params, Uint8List? data}) _writeProperty(List<int> params, Uint8List data) {
    if (params.isEmpty) return _fail(0x201d);
    final prop = state.prop(params[0]);
    if (prop == null) return _fail(0x200a);
    if (faults.busyProps.contains(prop.code)) return _fail(0x2019);
    if (faults.refuseProps.contains(prop.code) || !prop.settable) return _fail(0x200f);
    final width = PtpType.width(prop.type);
    if (data.length != width) return _fail(0x201d);
    var v = 0;
    for (var i = 0; i < width; i++) {
      v |= data[i] << (8 * i);
    }
    if (prop.type.isOdd && v & (1 << (width * 8 - 1)) != 0) v -= 1 << (width * 8);
    if (!prop.accepts(v)) return _fail(0x201d);
    prop.value = v;
    state.applyModeDependencies();
    emitEvent(0xc203, [prop.code]);
    trace('property 0x${prop.code.toRadixString(16)} = $v');
    return _ok();
  }

  ({int code, List<int> params, Uint8List? data}) _control(List<int> params, Uint8List data) {
    if (params.isEmpty) return _fail(0x201d);
    final code = params[0];
    if (!SimCameraState.controls.contains(code)) return _fail(0x200a);
    var value = 0;
    for (var i = 0; i < data.length; i++) {
      value |= data[i] << (8 * i);
    }
    var needsEvent = false;
    switch (code) {
      case SonyControlCode.s1Button:
        if (value == 2) {
          state.s1 = true;
          startAutofocus();
          needsEvent = true;
        } else {
          state.s1 = false;
          state.afActive = false;
          state.afLocked = false;
        }
      case SonyControlCode.s2Button:
        if (value == 2) {
          state.s2 = true;
          shoot();
          needsEvent = true;
        } else {
          state.s2 = false;
        }
      case SonyControlCode.requestOneShooting:
        shoot();
        needsEvent = true;
      case SonyControlCode.movieRecButton:
        if (value == 2) {
          state.recording = !state.recording;
          state.prop(SimCode.recording)!.value = state.recording ? 1 : 0;
        }
      case SonyControlCode.remoteTouchOperation:
        state.afX = (value >> 16).clamp(0, 639);
        state.afY = (value & 0xffff).clamp(0, 479);
        startAutofocus();
      case SonyControlCode.cancelRemoteTouchOperation:
        state.afActive = false;
        state.afLocked = false;
    }
    if (needsEvent) {
      final packed = (0x9207 << 16) | code;
      final result = faults.shutterFails ? 2 : 1;
      scheduleMicrotask(() => emitEvent(0xc222, [packed, result]));
    }
    return _ok();
  }

  Timer? _afTimer;
  void startAutofocus() {
    state.afActive = true;
    state.afLocked = false;
    _afTimer?.cancel();
    final after = faults.afLockAfter;
    if (after != null) _afTimer = Timer(after, () => state.afLocked = true);
  }

  void shoot() {
    state.shots++;
    trace('shutter: shot ${state.shots}');
    onShot?.call(state.shots);
  }

  Uint8List _objectInfo() {
    final b = BytesBuilder();
    final size = _object(0xffffc002).length;
    void u16(int v) => b.add([v & 255, v >> 8]);
    void u32(int v) => b.add([v & 255, (v >> 8) & 255, (v >> 16) & 255, v >> 24]);
    u32(0x00010001);
    u16(0x3801);
    u16(0);
    u32(size);
    u16(0);
    for (var i = 0; i < 7; i++) {
      u32(0);
    }
    u16(0);
    u32(0);
    u32(0);
    b.addByte(0);
    b.addByte(0);
    b.addByte(0);
    b.addByte(0);
    return b.takeBytes();
  }

  /// The live-view object AlphaWire-style clients fetch over PTP (0xFFFFC002).
  Uint8List Function(int handle) objectSource = (_) => Uint8List(0);
  Uint8List _object(int handle) => objectSource(handle);

  // -------------------------------------------------------------- responses
  Future<void> _reply(_Session s, int tx, int code, {List<int> params = const [], Uint8List? data}) async {
    final socket = s.command;
    if (data != null && data.isNotEmpty) {
      socket.add(PtpPacket(9, (ByteData(12)..setUint32(0, tx, Endian.little)..setUint64(4, data.length, Endian.little)).buffer.asUint8List()).encode());
      const chunk = 32 * 1024;
      for (var at = 0; at < data.length; at += chunk) {
        final end = min(at + chunk, data.length);
        final last = end == data.length;
        final head = (ByteData(4)..setUint32(0, tx, Endian.little)).buffer.asUint8List();
        socket.add(PtpPacket(last ? 12 : 10, Uint8List.fromList([...head, ...data.sublist(at, end)])).encode());
      }
    }
    final r = ByteData(6 + params.length * 4)
      ..setUint16(0, code, Endian.little)
      ..setUint32(2, tx, Endian.little);
    for (var i = 0; i < params.length; i++) {
      r.setUint32(6 + i * 4, params[i], Endian.little);
    }
    socket.add(PtpPacket(7, r.buffer.asUint8List()).encode());
    await socket.flush();
  }
}

class _Session {
  _Session(this.id, this.command, this.guid) : localHost = command.address.address;
  final int id;
  final Socket command;
  final String guid, localHost;
  Socket? event;
  void destroy() {
    command.destroy();
    event?.destroy();
  }
}
