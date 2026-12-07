import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../secret_store.dart';

/// The initiator belongs to this app installation, across cameras and pages.
/// Serialize first access so concurrent views cannot register different IDs.
class SonyPtpIdentityStore {
  SonyPtpIdentityStore({this.secrets = const ChannelSecretStore()});
  static final shared = SonyPtpIdentityStore();
  static const key = 'sony.ptpip.initiator.v1';
  final SecretStore secrets;
  Future<Uint8List>? _loading;
  Future<Uint8List> load() {
    if (_loading == null) {
      late final Future<Uint8List> attempt;
      attempt = _load().catchError((Object error, StackTrace stack) {
        if (identical(_loading, attempt)) _loading = null;
        Error.throwWithStackTrace(error, stack);
      });
      _loading = attempt;
    }
    return _loading!.then(Uint8List.fromList);
  }

  Future<Uint8List> _load() async {
    final existing = await secrets.readSecret(key);
    if (existing != null) {
      final identity = base64Decode(existing);
      if (identity.length != 16) {
        throw const FormatException('Invalid stored PTP identity');
      }
      return identity;
    }
    final random = Random.secure();
    final identity = Uint8List.fromList(
      List.generate(16, (_) => random.nextInt(256)),
    );
    // UUID v4 serialized as two uint64LE words, matching Sony InitCommand.
    identity[1] = (identity[1] & 0x0f) | 0x40;
    identity[15] = (identity[15] & 0x3f) | 0x80;
    await secrets.writeSecret(key, base64Encode(identity));
    return identity;
  }

  Future<Uint8List> loadExisting() async {
    final existing = await secrets.readSecret(key);
    if (existing == null) throw StateError('No saved PTP identity');
    final identity = base64Decode(existing);
    if (identity.length != 16) {
      throw const FormatException('Invalid stored PTP identity');
    }
    return identity;
  }
}

/// The camera's reply cannot be attributed to this command, so the physical
/// outcome (for example whether a shutter fired) is unknown. Never retry.
class SonyControlUnknownResult implements Exception {
  const SonyControlUnknownResult(this.reason);
  final String reason;
  @override
  String toString() => 'SonyControlUnknownResult($reason)';
}

/// The camera explicitly rejected this exact command; retrying is meaningful.
class SonyControlRejected implements Exception {
  const SonyControlRejected();
  @override
  String toString() => 'SonyControlRejected';
}

class SonyPtpPairingException implements Exception {
  const SonyPtpPairingException(this.reason);
  final int reason;
  @override
  String toString() => 'Sony PTP initiator rejected (reason $reason)';
}

class SonyPropertyParseException extends FormatException {
  SonyPropertyParseException(
    this.reason, {
    required int position,
    required this.code,
    required this.type,
    required this.form,
    required this.record,
  }) : super(reason, null, position);
  final String reason;
  final int code, type, form, record;
  String get diagnostic =>
      'reason=$reason offset=$offset code=$code type=$type form=$form record=$record';
  @override
  String toString() => 'Sony property parse error ($diagnostic)';
}

class SonyPtpPacket {
  SonyPtpPacket(this.type, this.payload);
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
class SonyByteReader {
  SonyByteReader(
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

  Future<SonyPtpPacket> packet() async {
    final h = ByteData.sublistView((await read(8))!);
    final n = h.getUint32(0, Endian.little);
    if (n < 8 || n > maxBytes) {
      throw const FormatException('Invalid PTP/IP packet size');
    }
    return SonyPtpPacket(h.getUint32(4, Endian.little), (await read(n - 8))!);
  }

  Future<void> close() async {
    ended = true;
    _buffer.clear();
    _wake();
    await _sub.cancel();
    if (!closed.isCompleted) closed.complete();
  }
}
