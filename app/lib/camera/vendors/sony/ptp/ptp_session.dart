import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'ptp_decode.dart';
import 'ptp_transport.dart';
import 'sony_control.dart';
import 'sony_properties.dart';
import '../../../net/trace.dart';

part 'ptp_session_control.dart';

class SonyPtpSession {
  SonyPtpSession({
    this.timeout = const Duration(seconds: 10),
    Uint8List? initiatorGuid,
  }) : _initiatorGuid = initiatorGuid == null
           ? null
           : Uint8List.fromList(initiatorGuid) {
    if (_initiatorGuid != null && _initiatorGuid.length != 16) {
      throw ArgumentError('PTP initiator must contain 16 bytes');
    }
  }
  final Duration timeout;
  final Uint8List? _initiatorGuid;
  Socket? _command, _event;
  PtpByteReader? _reader, _eventReader;
  int _tx = 0;
  bool _closing = false;
  bool _operationActive = false;
  bool _sessionOpened = false;
  Future<void>? _closeFuture;
  bool _connectStarted = false;
  Set<int> _controlCodes = {};
  int? _vendorCodeVersion1;
  List<int> _responseParameters = [];
  Completer<int?>? _controlEvent;
  int? _waitingControlCode;
  SonyPropertyDataset? _properties;
  Future<SonyPropertyDataset>? _propertiesRequest;
  Uint8List? _propertyBytes;
  bool get connected => !_closing && _command != null && _event != null;
  final _closed = StreamController<void>.broadcast();
  Stream<void> get disconnected => _closed.stream;
  Future<void> connect(String host, {int port = 15740}) async {
    if (_connectStarted) throw StateError('PTP session is single use');
    _connectStarted = true;
    try {
      _closing = false;
      final command = await Socket.connect(host, port, timeout: timeout);
      if (_closing) {
        command.destroy();
        throw StateError('Live view cancelled');
      }
      _command = command;
      _reader = PtpByteReader(_command!, timeout: timeout);
      final random = Random.secure();
      final name = [
        for (final c in 'Dapple'.codeUnits) ...[c, 0],
        0,
        0,
      ];
      _command!.add(
        PtpPacket(
          1,
          Uint8List.fromList([
            ...(_initiatorGuid ??
                List.generate(16, (_) => random.nextInt(256))),
            ...name,
            0,
            0,
            1,
            0,
          ]),
        ).encode(),
      );
      final ack = await _reader!.packet();
      if (ack.type == 5) {
        if (ack.payload.length != 4) {
          throw const FormatException('Malformed PTP initiator rejection');
        }
        final reason = ByteData.sublistView(ack.payload)
            .getUint32(0, Endian.little);
        debugPrint(
          'SonyLiveView stage=wifi_pairing result=rejected reason=$reason',
        );
        throw SonyPtpPairingException(reason);
      }
      if (ack.type != 2 || ack.payload.length < 24) {
        throw const FormatException('PTP command initialization rejected');
      }
      debugPrint('SonyLiveView stage=wifi_pairing result=acknowledged');
      final connection = ack.payload.sublist(0, 4);
      final event = await Socket.connect(host, port, timeout: timeout);
      if (_closing) {
        event.destroy();
        throw StateError('Live view cancelled');
      }
      _event = event;
      _eventReader = PtpByteReader(_event!, timeout: timeout);
      _event!.add(PtpPacket(3, Uint8List.fromList(connection)).encode());
      if ((await _eventReader!.packet()).type != 4) {
        throw const FormatException('PTP event initialization rejected');
      }
      unawaited(_events());
      final info = await operation(0x1001, []);
      final supported = _operations(info);
      await operation(
        supported.contains(0x9210) ? 0x9210 : 0x1002,
        supported.contains(0x9210) ? [1, 0] : [1],
      );
      _sessionOpened = true;
      await operation(0x9201, [1, 0, 0]);
      await operation(0x9201, [2, 0, 0]);
      if (supported.contains(0x9216)) {
        await operation(0x9216, []);
        if (_responseParameters.isNotEmpty) {
          _vendorCodeVersion1 = _responseParameters.first;
        }
      }
      debugPrint(
        'SonyLiveView stage=vendor_version version=${_vendorCodeVersion1 ?? 'unknown'} enable=${(_vendorCodeVersion1 ?? 0) >= 310}',
      );
      final ext = await operation(0x9202, [300, if ((_vendorCodeVersion1 ?? 0) >= 310) 1]);
      if (ext.isEmpty) {
        throw const FormatException('Missing Sony extended device information');
      }
      SonyPtpDecode.validateExtendedInfo(ext);
      final extData = ByteData.sublistView(ext);
      final controlOffset = 6 + extData.getUint32(2, Endian.little) * 2;
      _controlCodes = {
        for (
          var i = 0;
          i < extData.getUint32(controlOffset, Endian.little);
          i++
        )
          extData.getUint16(controlOffset + 4 + i * 2, Endian.little),
      };
      await operation(0x9201, [3, 0, 0]);
      unawaited(
        _reader!.closed.future.then((_) {
          if (!_closing) unawaited(close());
        }),
      );
    } catch (e, st) {
      traceSwallowed('ptp_session#1', e, st);
      await close();
      rethrow;
    }
  }

  Set<int> _operations(Uint8List info) {
    if (info.length < 11) {
      throw const FormatException('Missing PTP device information');
    }
    final data = ByteData.sublistView(info);
    final off = 8 + 1 + info[8] * 2 + 2;
    if (off + 4 > info.length) {
      throw const FormatException('Truncated PTP device information');
    }
    final count = data.getUint32(off, Endian.little);
    if (count > 4096 || off + 4 + count * 2 > info.length) {
      throw const FormatException('Invalid supported operations');
    }
    return {
      for (var i = 0; i < count; i++)
        data.getUint16(off + 4 + i * 2, Endian.little),
    };
  }


  Future<Uint8List> operation(int code, List<int> parameters) async {
    if (_operationActive) {
      throw StateError('A PTP operation is already running');
    }
    if (_closing || _command == null) {
      throw StateError('PTP command session is closed');
    }
    _operationActive = true;
    try {
      return await _operation(code, parameters);
    } finally {
      _operationActive = false;
    }
  }

  Future<Uint8List> _operation(int code, List<int> parameters) async {
    final tx = ++_tx,
        b = ByteData(10 + parameters.length * 4)
          ..setUint32(0, 1, Endian.little)
          ..setUint16(4, code, Endian.little)
          ..setUint32(6, tx, Endian.little);
    for (var i = 0; i < parameters.length; i++) {
      b.setUint32(10 + i * 4, parameters[i], Endian.little);
    }
    _command!.add(PtpPacket(6, b.buffer.asUint8List()).encode());
    final output = BytesBuilder(copy: false);
    int? expected;
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw TimeoutException('PTP operation timed out');
      }
      final p = await _reader!.packet().timeout(remaining),
          d = ByteData.sublistView(p.payload);
      if (p.type == 7) {
        if (p.payload.length < 6 ||
            d.getUint32(2, Endian.little) != tx ||
            d.getUint16(0, Endian.little) != 0x2001) {
          throw StateError(
            'Camera rejected PTP operation 0x${code.toRadixString(16)}',
          );
        }
        if (expected != null && output.length != expected) {
          throw const FormatException('Incomplete PTP data');
        }
        if ((p.payload.length - 6) % 4 != 0) {
          throw const FormatException('Invalid PTP response parameters');
        }
        _responseParameters = [
          for (var i = 6; i < p.payload.length; i += 4)
            d.getUint32(i, Endian.little),
        ];
        return output.takeBytes();
      }
      if (p.type != 9 && p.type != 10 && p.type != 12) {
        throw const FormatException('Unexpected PTP packet');
      }
      if (p.payload.length < 4 || d.getUint32(0, Endian.little) != tx) {
        throw const FormatException('PTP transaction mismatch');
      }
      if (p.type == 9) {
        if (p.payload.length != 12 || expected != null) {
          throw const FormatException('Invalid PTP data start');
        }
        expected = d.getUint64(4, Endian.little);
        if (expected > 8 * 1024 * 1024) {
          throw const FormatException('PTP data limit');
        }
      } else {
        if (expected == null ||
            output.length + p.payload.length - 4 > expected) {
          throw const FormatException('Invalid PTP data size');
        }
        output.add(p.payload.sublist(4));
      }
    }
  }

  Future<void> _events() async {
    try {
      while (!_closing) {
        PtpPacket p;
        try {
          p = await _eventReader!.packet();
        } on TimeoutException {
          _event!.add(PtpPacket(13, Uint8List(0)).encode());
          p = await _eventReader!.packet();
          if (p.type != 14) {
            throw const FormatException('Camera keepalive failed');
          }
        }
        if (p.type == 13) {
          _event!.add(PtpPacket(14, Uint8List(0)).encode());
        } else if (p.type == 8) {
          if (p.payload.length < 6 || (p.payload.length - 6) % 4 != 0) {
            throw const FormatException('Malformed PTP event');
          }
          final data = ByteData.sublistView(p.payload);
          if (data.getUint16(0, Endian.little) == 0xc222 &&
              p.payload.length >= 14) {
            final packed = data.getUint32(6, Endian.little);
            final waiter = _controlEvent;
            if (packed >> 16 == 0x9207 &&
                (packed & 0xffff) == _waitingControlCode &&
                waiter != null &&
                !waiter.isCompleted) {
              waiter.complete(data.getUint32(10, Endian.little));
            }
          }
        } else if (p.type != 14) {
          throw const FormatException('Invalid PTP event');
        }
      }
    } catch (e, st) {
      traceSwallowed('ptp_session#2', e, st);
      if (!_closing) await close();
    }
  }

  Future<void> close() {
    if (_closeFuture != null) return _closeFuture!;
    if (_closing) return Future<void>.value();
    _closing = true;
    final waiter = _controlEvent;
    _controlEvent = null;
    _waitingControlCode = null;
    if (waiter != null && !waiter.isCompleted) waiter.complete(null);
    final graceful =
        _sessionOpened &&
        !_operationActive &&
        _command != null &&
        _reader != null &&
        !_reader!.ended &&
        _reader!.error == null;
    _sessionOpened = false;
    return _closeFuture = _close(graceful);
  }

  Future<void> _close(bool graceful) async {
    if (graceful) {
      _operationActive = true;
      try {
        await _operation(0x1003, []).timeout(const Duration(milliseconds: 750));
        debugPrint('SonyLiveView stage=ptp_close opcode=4099 result=accepted');
      } catch (error) {
        debugPrint(
          'SonyLiveView stage=ptp_close opcode=4099 error=${error.runtimeType}',
        );
      } finally {
        _operationActive = false;
      }
    }
    _command?.destroy();
    _event?.destroy();
    await _reader?.close();
    await _eventReader?.close();
    _closed.add(null);
  }
}
