import 'dart:async';
import 'dart:collection';
import 'dart:io' show Socket;
import 'dart:typed_data';

import '../net/socket_guard.dart';

/// Generic PTP/IP framing: packets and a bounded reader that survives any
/// socket fragmentation. Brand-neutral; vendors add their own operations on top.
class PtpPacket {
  PtpPacket(this.type, this.payload);
  final int type;
  final Uint8List payload;
  Uint8List encode() {
    final b = ByteData(8)
      ..setUint32(0, 8 + payload.length, Endian.little)
      ..setUint32(4, type, Endian.little);
    return Uint8List.fromList([...b.buffer.asUint8List(), ...payload]);
  }
}

/// Received bytes as the chunks the socket delivered: nothing is copied on
/// arrival (live-view frames are hundreds of KB, arriving in small pieces) and
/// [take] copies exactly the bytes asked for, once.
class _ChunkBuffer {
  final Queue<Uint8List> _chunks = Queue();
  int _offset = 0; // consumed bytes of the first chunk
  int length = 0;

  bool get isEmpty => length == 0;

  void add(List<int> data) {
    if (data.isEmpty) return;
    _chunks.add(data is Uint8List ? data : Uint8List.fromList(data));
    length += data.length;
  }

  Uint8List take(int n) {
    final out = Uint8List(n);
    var filled = 0;
    while (filled < n) {
      final head = _chunks.first;
      final available = head.length - _offset;
      final count = available < n - filled ? available : n - filled;
      out.setRange(filled, filled + count, head, _offset);
      filled += count;
      _offset += count;
      if (_offset == head.length) {
        _chunks.removeFirst();
        _offset = 0;
      }
    }
    length -= n;
    return out;
  }

  void clear() {
    _chunks.clear();
    _offset = 0;
    length = 0;
  }
}

/// Bounded reader with close propagation, independent of socket fragmentation.
class PtpByteReader {
  PtpByteReader(
    Stream<List<int>> stream, {
    this.timeout = const Duration(seconds: 10),
    this.maxBytes = 8 * 1024 * 1024,
  }) {
    // Every PTP/IP socket is read through here, so a write to a peer that
    // already reset cannot surface as an uncaught error (see guardSocket).
    if (stream is Socket) guardSocket(stream, 'ptpip');
    _sub = stream.listen(
      (b) {
        if (error != null || ended) return;
        if (_buffer.length + b.length > maxBytes) {
          error = const FormatException('Receive buffer limit');
          _buffer.clear();
          if (!closed.isCompleted) closed.complete();
          unawaited(_sub.cancel());
        } else {
          _buffer.add(b);
        }
        _wake();
      },
      onError: (Object e) {
        error = e;
        _buffer.clear();
        if (!closed.isCompleted) closed.complete();
        _wake();
      },
      onDone: () {
        ended = true;
        _wake();
        if (!closed.isCompleted) closed.complete();
      },
    );
  }
  final Duration timeout;
  final int maxBytes;
  late final StreamSubscription<List<int>> _sub;
  final _buffer = _ChunkBuffer();
  Completer<void>? _waiting;
  bool ended = false;
  Object? error;
  final closed = Completer<void>();
  void _wake() {
    final w = _waiting;
    _waiting = null;
    if (w != null && !w.isCompleted) w.complete();
  }

  Future<Uint8List?> read(int n, {bool cleanEof = false}) async {
    if (n < 0 || n > maxBytes) {
      throw const FormatException('Invalid read length');
    }
    final end = DateTime.now().add(timeout);
    if (error != null) throw error!;
    while (_buffer.length < n) {
      if (error != null) throw error!;
      if (ended) {
        if (cleanEof && _buffer.isEmpty) return null;
        throw const FormatException('Truncated stream');
      }
      final remaining = end.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw TimeoutException('Camera read timed out');
      }
      _waiting = Completer<void>();
      await _waiting!.future.timeout(remaining);
    }
    return _buffer.take(n);
  }

  Future<PtpPacket> packet() async {
    final h = ByteData.sublistView((await read(8))!);
    final n = h.getUint32(0, Endian.little);
    if (n < 8 || n > maxBytes) {
      throw const FormatException('Invalid PTP/IP packet size');
    }
    return PtpPacket(h.getUint32(4, Endian.little), (await read(n - 8))!);
  }

  Future<void> close() async {
    ended = true;
    _buffer.clear();
    _wake();
    await _sub.cancel();
    if (!closed.isCompleted) closed.complete();
  }
}
