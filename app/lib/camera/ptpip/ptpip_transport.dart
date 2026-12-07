import 'dart:async';
import 'dart:typed_data';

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

/// Bounded reader with close propagation, independent of socket fragmentation.
class PtpByteReader {
  PtpByteReader(
    Stream<List<int>> stream, {
    this.timeout = const Duration(seconds: 10),
    this.maxBytes = 8 * 1024 * 1024,
  }) {
    _sub = stream.listen(
      (b) {
        if (error != null || ended) return;
        if (_buffer.length + b.length > maxBytes) {
          error = const FormatException('Receive buffer limit');
          _buffer.clear();
          if (!closed.isCompleted) closed.complete();
          unawaited(_sub.cancel());
        } else {
          _buffer.addAll(b);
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
  final List<int> _buffer = [];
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
    final b = Uint8List.fromList(_buffer.sublist(0, n));
    _buffer.removeRange(0, n);
    return b;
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
