import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:xml/xml.dart';
import 'package:path_provider/path_provider.dart';

import '../../platform/sony_camera.dart';
import 'sony_control.dart';
import 'sony_frame_metadata.dart';
import 'sony_properties.dart';

/// The initiator belongs to this app installation, across cameras and pages.
/// Serialize first access so concurrent views cannot register different IDs.
class SonyPtpIdentityStore {
  SonyPtpIdentityStore({this.platform = const ChannelSonyCameraPlatform()});
  static final shared = SonyPtpIdentityStore();
  static const key = 'sony.ptpip.initiator.v1';
  final ChannelSonyCameraPlatform platform;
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
    final existing = await platform.readSecret(key);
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
    await platform.writeSecret(key, base64Encode(identity));
    return identity;
  }

  Future<Uint8List> loadExisting() async {
    final existing = await platform.readSecret(key);
    if (existing == null) throw StateError('No saved PTP identity');
    final identity = base64Decode(existing);
    if (identity.length != 16) {
      throw const FormatException('Invalid stored PTP identity');
    }
    return identity;
  }
}

class SonyPtpPairingException implements Exception {
  const SonyPtpPairingException(this.reason);
  final int reason;
  @override
  String toString() => 'Sony PTP initiator rejected (reason $reason)';
}

class _SonyPropertyParseException extends FormatException {
  _SonyPropertyParseException(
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
        if (_error != null || _ended) return;
        if (_buffer.length + b.length > maxBytes) {
          _error = const FormatException('Receive buffer limit');
          _buffer.clear();
          if (!closed.isCompleted) closed.complete();
          unawaited(_sub.cancel());
        } else {
          _buffer.addAll(b);
        }
        _wake();
      },
      onError: (Object e) {
        _error = e;
        _buffer.clear();
        if (!closed.isCompleted) closed.complete();
        _wake();
      },
      onDone: () {
        _ended = true;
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
  bool _ended = false;
  Object? _error;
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
    if (_error != null) throw _error!;
    while (_buffer.length < n) {
      if (_error != null) throw _error!;
      if (_ended) {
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
    _ended = true;
    _buffer.clear();
    _wake();
    await _sub.cancel();
    if (!closed.isCompleted) closed.complete();
  }
}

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
  SonyByteReader? _reader, _eventReader;
  int _tx = 0;
  bool _closing = false;
  bool _operationActive = false;
  bool _sessionOpened = false;
  Future<void>? _closeFuture;
  bool _connectStarted = false;
  Set<int> _controlCodes = {};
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
      _reader = SonyByteReader(_command!, timeout: timeout);
      final random = Random.secure();
      final name = [
        for (final c in 'Dapple'.codeUnits) ...[c, 0],
        0,
        0,
      ];
      _command!.add(
        SonyPtpPacket(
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
      _eventReader = SonyByteReader(_event!, timeout: timeout);
      _event!.add(SonyPtpPacket(3, Uint8List.fromList(connection)).encode());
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
      final ext = await operation(0x9202, [300]);
      if (ext.isEmpty) {
        throw const FormatException('Missing Sony extended device information');
      }
      validateExtendedInfo(ext);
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
    } catch (_) {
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

  static Set<int> validateExtendedInfo(Uint8List bytes) {
    if (bytes.length < 10) {
      throw const FormatException('Truncated Sony extended information');
    }
    final d = ByteData.sublistView(bytes);
    final count = d.getUint32(2, Endian.little);
    if (count > 4096 || 6 + count * 2 + 4 > bytes.length) {
      throw const FormatException('Invalid Sony property count');
    }
    final off = 6 + count * 2,
        controls = d.getUint32(6 + count * 2, Endian.little);
    if (controls > 4096 || off + 4 + controls * 2 != bytes.length) {
      throw const FormatException('Invalid Sony control count');
    }
    return {
      for (var i = 0; i < count; i++) d.getUint16(6 + i * 2, Endian.little),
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

  /// Shares both the parsed dataset and any in-flight request per session.
  Future<SonyPropertyDataset> deviceProperties({bool force = false}) {
    final pending = _propertiesRequest;
    if (pending != null) return pending;
    final cached = _properties;
    if (!force && cached != null) return Future.value(cached);
    return _propertiesRequest = _loadDeviceProperties();
  }

  Future<SonyPropertyDataset> _loadDeviceProperties() async {
    try {
      final data = await operation(0x9209, [0]);
      debugPrint('SonyLiveView stage=property_dataset bytes=${data.length}');
      try {
        final properties = SonyPropertyDataset.parse(
          data,
          controlCodes: _controlCodes,
        );
        _propertyBytes = data;
        _properties = properties;
        debugPrint('SonyLiveView stage=property_parse result=accepted');
        if (kDebugMode) await _capturePropertyDataset(data);
        return properties;
      } on FormatException {
        debugPrint('SonyLiveView stage=property_parse error=FormatException');
        await _capturePropertyFailure(data, _controlCodes);
        rethrow;
      }
    } finally {
      _propertiesRequest = null;
    }
  }

  Future<String> liveViewUrl() async {
    final properties = await deviceProperties();
    final url = properties.liveViewUrl;
    if (url == null) {
      debugPrint(
        'SonyLiveView stage=property_parse error=UnsupportedError reason=missing_enabled_liveview_url',
      );
      await _capturePropertyFailure(_propertyBytes!, _controlCodes);
      throw UnsupportedError(
        'Camera does not expose an enabled live-view URL property',
      );
    }
    return url;
  }

  /// Encodes the complete DataOut phase without opening a transport.
  static List<Uint8List> controlPackets(SonyControlCommand command, int tx) {
    final parameters = command.parameters;
    final request = ByteData(10 + parameters.length * 4)
      ..setUint32(0, command.dataPhase, Endian.little)
      ..setUint16(4, command.opcode, Endian.little)
      ..setUint32(6, tx, Endian.little);
    for (var i = 0; i < parameters.length; i++) {
      request.setUint32(10 + i * 4, parameters[i], Endian.little);
    }
    final start = ByteData(12)
      ..setUint32(0, tx, Endian.little)
      ..setUint64(4, command.data.length, Endian.little);
    final end = ByteData(4)..setUint32(0, tx, Endian.little);
    final transaction = end.buffer.asUint8List();
    return [
      SonyPtpPacket(6, request.buffer.asUint8List()).encode(),
      SonyPtpPacket(9, start.buffer.asUint8List()).encode(),
      SonyPtpPacket(
        10,
        Uint8List.fromList([...transaction, ...command.data]),
      ).encode(),
      SonyPtpPacket(11, transaction).encode(),
    ];
  }

  Future<void> control(SonyControlCommand command) async {
    if (_operationActive) {
      throw StateError('A PTP operation is already running');
    }
    if (_closing || _command == null) {
      throw StateError('PTP command session is closed');
    }
    _operationActive = true;
    try {
      final tx = ++_tx;
      final packets = controlPackets(command, tx);
      debugPrint(
        'SonyLiveView stage=control_tx tx=$tx opcode=0x${command.opcode.toRadixString(16)} '
        'params=${command.parameters} data=${command.data} frames=${packets.length}',
      );
      for (final packet in packets) {
        _command!.add(packet);
      }
      final response = await _reader!.packet().timeout(timeout);
      debugPrint(
        'SonyLiveView stage=control_rx tx=$tx type=${response.type} '
        'bytes=${response.payload.length}',
      );
      if (response.type != 7 || response.payload.length < 6) {
        throw const FormatException('Unexpected PTP control response');
      }
      final data = ByteData.sublistView(response.payload);
      if (data.getUint32(2, Endian.little) != tx ||
          data.getUint16(0, Endian.little) != 0x2001) {
        throw StateError('Camera rejected PTP operation 0x9207');
      }
    } finally {
      _operationActive = false;
    }
  }

  // Temporary device diagnostic: private app cache only, never a log payload.
  // Capture failures after the existing transport bound, preserving the parser
  // error even if storage or the platform plugin is unavailable.
  static Future<void> _capturePropertyFailure(
    Uint8List data,
    Set<int> controlCodes,
  ) async {
    if (!kDebugMode || data.length > 8 * 1024 * 1024) return;
    try {
      final directory = await getTemporaryDirectory().timeout(
        const Duration(seconds: 2),
      );
      await File(
        '${directory.path}${Platform.pathSeparator}sony-device-properties.bin',
      ).writeAsBytes(data, flush: true).timeout(const Duration(seconds: 2));
      await File(
            '${directory.path}${Platform.pathSeparator}sony-device-property-controls.json',
          )
          .writeAsString(jsonEncode(controlCodes.toList()..sort()), flush: true)
          .timeout(const Duration(seconds: 2));
      debugPrint(
        'SonyLiveView stage=property_debug_cache result=saved bytes=${data.length}',
      );
    } catch (error) {
      debugPrint(
        'SonyLiveView stage=property_debug_cache result=failed error=${error.runtimeType}',
      );
    }
  }

  /// Debug-only property dataset capture for offline field mapping.
  static Future<void> _capturePropertyDataset(Uint8List data) async {
    if (!kDebugMode || data.length > 8 * 1024 * 1024) return;
    try {
      final directory = await getTemporaryDirectory().timeout(
        const Duration(seconds: 2),
      );
      await File(
        '${directory.path}${Platform.pathSeparator}sony-properties-dump.bin',
      ).writeAsBytes(data, flush: true).timeout(const Duration(seconds: 2));
      debugPrint(
        'SonyLiveView stage=property_dump result=saved bytes=${data.length}',
      );
    } catch (error) {
      debugPrint(
        'SonyLiveView stage=property_dump result=failed error=${error.runtimeType}',
      );
    }
  }

  // The Sony client recognizes built-in control descriptors as well as codes
  // announced by GetExtDeviceInfo. Those records have a reserved fixed payload,
  // not the default/current values used by device properties.
  static const _knownControlCodes = <int>{    53953,
    53954,
    53955,
    53956,
    53959,
    53960,
    53961,
    53965,
    53966,
    53967,
    53968,
    53969,
    53970,
    53971,
    53972,
    53973,
    53974,
    53975,
    53976,
    53977,
    53978,
    53979,
    53980,
    53981,
    53987,
    53988,
    53989,
    53992,
    54000,
    54001,
    54006,
    54024,
    54031,
    54032,
    54033,
    54034,
    54035,
  };

  /// Sony SDIO_GetAllExtDevicePropInfo: a uint64LE count followed by typed
  /// descriptors. LiveViewUrl is D278, not a fixed HTTP path.
  static String propertyLiveViewUrl(
    Uint8List bytes, {
    Set<int> controlCodes = const {},
  }) {
    final data = ByteData.sublistView(bytes);
    var offset = 0;
    var code = -1, activeType = -1, form = -1, record = -1;
    Never invalid(String reason) => throw _SonyPropertyParseException(
      reason,
      position: offset,
      code: code,
      type: activeType,
      form: form,
      record: record,
    );
    void require(int count) {
      if (count < 0 || offset + count > bytes.length) {
        invalid('truncated_dataset');
      }
    }

    void skip(int count) {
      require(count);
      offset += count;
    }

    int u8() {
      require(1);
      return data.getUint8(offset++);
    }

    int u16() {
      require(2);
      final v = data.getUint16(offset, Endian.little);
      offset += 2;
      return v;
    }

    String? value(int type, {bool countedUrl = false}) {
      if (type == 0xffff) {
        final count = u8();
        if (count == 0) return '';
        require(count * 2);
        final units = [
          for (var i = 0; i < count; i++)
            data.getUint16(offset + i * 2, Endian.little),
        ];
        offset += count * 2;
        if (units.last != 0 && !countedUrl) {
          invalid('unterminated_string');
        }
        return String.fromCharCodes(
          units.take(count - (units.last == 0 ? 1 : 0)),
        );
      }
      final width = switch (type) {
        1 || 2 => 1,
        3 || 4 => 2,
        5 || 6 => 4,
        7 || 8 => 8,
        9 || 10 => 16,
        _ => invalid('unsupported_type'),
      };
      skip(width);
      return null;
    }

    require(8);
    final count = data.getUint64(offset, Endian.little);
    offset += 8;
    if (count > 4096) invalid('property_count_limit');
    String? result;
    for (var i = 0; i < count; i++) {
      record = i;
      code = -1;
      activeType = -1;
      form = -1;
      code = u16();
      activeType = u16();
      u8(); // get/set flag or control type
      final enabled = u8();
      if (_knownControlCodes.contains(code) || controlCodes.contains(code)) {
        skip(4);
        form = u8();
        continue;
      }
      // Firmware 4.00 reports D278 as a counted URL without a NUL terminator.
      // Preserve its final character (including percent-encoded URL suffixes).
      value(activeType, countedUrl: code == 0xd278); // default
      final current = value(activeType, countedUrl: code == 0xd278);
      form = u8();
      if (form == 1) {
        for (var j = 0; j < 3; j++) {
          value(activeType);
        }
      } else if (form == 2) {
        for (var set = 0; set < 2; set++) {
          final n = u16();
          if (n > 4096) {
            invalid('enumeration_limit');
          }
          for (var j = 0; j < n; j++) {
            value(activeType);
          }
        }
      } else if (form != 0) {
        invalid('unknown_form');
      }
      if (code == 0xd278 && (enabled == 1 || enabled == 2)) {
        if (result != null ||
            current == null ||
            current.isEmpty ||
            RegExp(r'[\x00-\x1f\x7f]').hasMatch(current)) {
          invalid('invalid_liveview_url');
        }
        result = current;
      }
    }
    if (offset != bytes.length) {
      invalid('trailing_data');
    }
    if (result == null) {
      throw UnsupportedError(
        'Camera does not expose an enabled live-view URL property',
      );
    }
    return result;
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
    _command!.add(SonyPtpPacket(6, b.buffer.asUint8List()).encode());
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
        SonyPtpPacket p;
        try {
          p = await _eventReader!.packet();
        } on TimeoutException {
          _event!.add(SonyPtpPacket(13, Uint8List(0)).encode());
          p = await _eventReader!.packet();
          if (p.type != 14) {
            throw const FormatException('Camera keepalive failed');
          }
        }
        if (p.type == 13) {
          _event!.add(SonyPtpPacket(14, Uint8List(0)).encode());
        } else if (p.type != 8 && p.type != 14) {
          throw const FormatException('Invalid PTP event');
        }
      }
    } catch (_) {
      if (!_closing) await close();
    }
  }

  Future<void> close() {
    if (_closeFuture != null) return _closeFuture!;
    if (_closing) return Future<void>.value();
    _closing = true;
    final graceful =
        _sessionOpened &&
        !_operationActive &&
        _command != null &&
        _reader != null &&
        !_reader!._ended &&
        _reader!._error == null;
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

class SonyDescription {
  SonyDescription({required this.liveView, required this.did});
  final Uri? liveView;
  final Uri? did;
  static void validateDid(
    String xml, {
    bool secure = false,
    bool wifiPairing = false,
  }) {
    if (!secure && tag(xml, 'X_SSH_Support') == 'Enable') {
      throw UnsupportedError(
        'Camera advertises Sony SSH transport. Secure Wi-Fi session authentication is not implemented for this firmware.',
      );
    }
    if (!secure &&
        !wifiPairing &&
        tag(xml, 'X_PTP_PairingNecessity') == 'Necessary') {
      throw UnsupportedError(
        'Camera requires Wi-Fi PTP pairing. This authentication protocol is not implemented for this firmware.',
      );
    }
    if (tag(xml, 'X_PTP_RemoteControlSupport') == 'Disable') {
      throw UnsupportedError('Camera reports wireless remote control disabled');
    }
  }

  static Uri localUrl(Uri base, String value) {
    final u = base.resolve(value.trim()),
        ip = InternetAddress.tryParse(base.host);
    if (ip == null ||
        ip.type != InternetAddressType.IPv4 ||
        !(ip.isLoopback ||
            ip.rawAddress[0] == 10 ||
            (ip.rawAddress[0] == 192 && ip.rawAddress[1] == 168) ||
            (ip.rawAddress[0] == 172 &&
                ip.rawAddress[1] >= 16 &&
                ip.rawAddress[1] <= 31)) ||
        u.host != base.host ||
        u.scheme != 'http' ||
        u.userInfo.isNotEmpty ||
        u.hasFragment) {
      throw const FormatException(
        'Camera URL must target the same local IPv4 device',
      );
    }
    return u;
  }

  static String? tag(String xml, String name) {
    return _tag(_document(xml), name);
  }

  static String descriptionTags(String xml) => _document(xml).descendants
      .whereType<XmlElement>()
      .take(64)
      .map(
        (element) =>
            element.name.local.substring(0, min(64, element.name.local.length)),
      )
      .join(',');

  static String? _tag(XmlNode node, String name) {
    final matches = node.descendants
        .whereType<XmlElement>()
        .where((e) => e.name.local == name)
        .toList();
    if (matches.length > 1) {
      throw FormatException('Duplicate camera XML field $name');
    }
    if (matches.isEmpty) return null;
    if (matches.single.childElements.isNotEmpty) {
      throw const FormatException('Invalid nested camera XML field');
    }
    return matches.single.innerText.trim();
  }

  static XmlDocument _document(String xml) {
    cleanXml(xml);
    if (xml.length > 1024 * 1024) {
      throw const FormatException('Camera XML limit');
    }
    try {
      return XmlDocument.parse(xml);
    } on XmlParserException {
      throw const FormatException('Malformed camera XML');
    }
  }

  static String cleanXml(String xml) {
    if (RegExp(r'<!\s*(DOCTYPE|ENTITY)', caseSensitive: false).hasMatch(xml)) {
      throw const FormatException('XML declarations are unsupported');
    }
    return xml.replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');
  }

  static SonyDescription parse(Uri base, String xml) {
    final document = _document(xml);
    final live = _tag(document, 'X_ScalarWebAPI_LiveView_URL');
    String? did;
    for (final service in document.descendants.whereType<XmlElement>().where(
      (e) => e.name.local == 'service',
    )) {
      if (_tag(service, 'serviceType') ==
          'urn:schemas-sony-com:service:DigitalImaging:1') {
        if (did != null) {
          throw const FormatException('Duplicate DigitalImaging service');
        }
        did = _tag(service, 'SCPDURL');
      }
    }
    if (did == null) {
      throw const FormatException(
        'Camera does not advertise a DigitalImaging description',
      );
    }
    return SonyDescription(
      liveView: live == null ? null : localUrl(base, live),
      did: localUrl(base, did),
    );
  }
}

class SonyFrameStream {
  SonyFrameStream({this.timeout = const Duration(seconds: 10)});
  final Duration timeout;
  HttpClient? _client;
  SonyByteReader? _reader;
  bool _closed = false;
  final _liveFrames = StreamController<SonyLiveViewFrame>.broadcast();

  /// Emitted while [read] consumes the single HTTP frame stream.
  Stream<SonyLiveViewFrame> get liveFrames => _liveFrames.stream;

  static SonyLiveViewFrame parseFrame(Uint8List bytes) =>
      SonyFrameMetadataParser.parse(bytes);

  /// Debug-only capture so a real frame can be replayed offline. Cameras are
  /// never asked for credentials here; the payload stays in the ignored app
  /// documents directory.
  Future<void> _captureFrameFailure(Uint8List bytes) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final file = File('${dir.path}/sony-liveview-frame-failure.bin');
      await file.writeAsBytes(bytes, flush: true);
      debugPrint(
        'SonyLiveView stage=frame_metadata result=saved bytes=${bytes.length}',
      );
    } catch (error) {
      debugPrint(
        'SonyLiveView stage=frame_metadata result=save_failed error=${error.runtimeType}',
      );
    }
  }

  static int frameLength(Uint8List header) {
    final d = ByteData.sublistView(header);
    final image = d.getUint32(0, Endian.little),
        size = d.getUint32(4, Endian.little),
        focus = d.getUint32(8, Endian.little),
        focusSize = d.getUint32(12, Endian.little);
    if (image < 16 ||
        size == 0 ||
        size > 8 * 1024 * 1024 ||
        image + size > 8 * 1024 * 1024 ||
        focusSize > 1024 * 1024 ||
        (focusSize > 0 &&
            (focus < 16 ||
                focus + focusSize > 8 * 1024 * 1024 ||
                (focus < image + size && image < focus + focusSize)))) {
      throw const FormatException('Invalid live-view frame offsets');
    }
    return max(image + size, focusSize == 0 ? 0 : focus + focusSize);
  }

  Stream<Uint8List> read(Uri url) async* {
    if (_closed) return;
    SonyDescription.localUrl(url, url.toString());
    _client = HttpClient()..connectionTimeout = timeout;
    try {
      final request = await _client!.getUrl(url).timeout(timeout);
      request.followRedirects = false;
      final response = await request.close().timeout(timeout);
      debugPrint('SonyLiveView stage=liveview_http status=${response.statusCode}');
      if (response.statusCode != 200) {
        throw HttpException('Live-view HTTP ${response.statusCode}');
      }
      _reader = SonyByteReader(
        response,
        timeout: timeout,
        maxBytes: 16 * 1024 * 1024,
      );
      while (true) {
        final header = await _reader!.read(16, cleanEof: true);
        if (header == null) return;
        final length = frameLength(header);
        final rest = (await _reader!.read(length - 16))!;
        final frameBytes = Uint8List.fromList([...header, ...rest]);
        SonyLiveViewFrame frame;
        try {
          frame = parseFrame(frameBytes);
        } catch (error) {
          debugPrint(
            'SonyLiveView stage=frame_metadata error=$error bytes=${frameBytes.length}',
          );
          if (kDebugMode) await _captureFrameFailure(frameBytes);
          rethrow;
        }
        if (_closed) return;
        _liveFrames.add(frame);
        yield frame.jpeg;
      }
    } catch (error, stack) {
      if (!_closed) _liveFrames.addError(error, stack);
      rethrow;
    } finally {
      await close();
    }
  }

  Future<void> close() async {
    _closed = true;
    _client?.close(force: true);
    await _reader?.close();
    // A paused metadata listener must not block transport shutdown.
    if (!_liveFrames.isClosed) unawaited(_liveFrames.close());
  }
}

class SonyTransportRoute {
  SonyTransportRoute({
    required this.host,
    required this.ptpPort,
    required this.forwardedPorts,
    required this.close,
  });
  final String host;
  final int ptpPort;
  final Map<int, int> forwardedPorts;
  final Future<void> Function() close;
  Uri mapUrl(Uri cameraUrl) {
    final port = forwardedPorts[cameraUrl.port];
    final ip = InternetAddress.tryParse(host);
    if (ip == null ||
        !ip.isLoopback ||
        port == null ||
        port < 1 ||
        port > 65535) {
      throw UnsupportedError(
        'Secure route does not forward the advertised camera port',
      );
    }
    return cameraUrl.replace(host: host, port: port);
  }
}

class SonyLiveView {
  SonyLiveView({
    this.timeout = const Duration(seconds: 10),
    this.secureTransport,
    this.identityStore,
    this.onPairingRequired,
    this.requireSavedIdentity = false,
  });
  final Duration timeout;
  final Future<SonyTransportRoute> Function(String cameraHost)? secureTransport;
  final SonyPtpIdentityStore? identityStore;
  final void Function()? onPairingRequired;
  final bool requireSavedIdentity;
  SonyTransportRoute? _route;
  SonyPtpSession? _session;
  SonyFrameStream? _stream;
  StreamSubscription<void>? _sessionClosed;
  StreamSubscription<Uint8List>? _framesSub;
  StreamSubscription<SonyLiveViewFrame>? _liveFramesSub;
  SonyPropertyDataset? _properties;
  HttpClient? _discovery;
  int _generation = 0;
  final _frames = StreamController<Uint8List>.broadcast();
  final _liveFrames = StreamController<SonyLiveViewFrame>.broadcast();
  Stream<Uint8List> get frames => _frames.stream;
  Stream<SonyLiveViewFrame> get liveFrames => _liveFrames.stream;
  SonyPropertyDataset? get properties => _properties;

  Future<void> control(SonyControlCommand command) async {
    final session = _session;
    if (session == null || !session.connected) {
      throw StateError('Live view is not connected');
    }
    await session.control(command);
  }

  Future<void> start(Uri descriptionUrl) async {
    await stop();
    final generation = _generation;
    void checkCancelled() {
      if (generation != _generation) {
        throw StateError('Live view cancelled');
      }
    }

    SonyDescription.localUrl(descriptionUrl, descriptionUrl.toString());
    HttpClient? discovery;
    try {
      discovery = HttpClient()..connectionTimeout = timeout;
      _discovery = discovery;
      Future<String> fetch(Uri url) async {
        final r = await discovery!.getUrl(url).timeout(timeout);
        r.followRedirects = false;
        final response = await r.close().timeout(timeout);
        if (response.statusCode != 200) {
          throw HttpException('Camera description unavailable');
        }
        final bytes = BytesBuilder();
        await for (final b in response.timeout(timeout)) {
          if (bytes.length + b.length > 1024 * 1024) {
            throw const FormatException('Description too large');
          }
          bytes.add(b);
        }
        return utf8.decode(bytes.takeBytes());
      }

      final description = SonyDescription.parse(
        descriptionUrl,
        await fetch(descriptionUrl).timeout(timeout),
      );
      checkCancelled();
      Uint8List? initiatorGuid;
      if (requireSavedIdentity) {
        initiatorGuid = await (identityStore ?? SonyPtpIdentityStore.shared)
            .loadExisting()
            .timeout(timeout);
        checkCancelled();
      }
      if (description.did != null) {
        final did = await fetch(description.did!).timeout(timeout);
        checkCancelled();
        if (SonyDescription.tag(did, 'X_PTP_PairingNecessity') == 'Necessary') {
          debugPrint('SonyLiveView stage=wifi_pairing result=required');
          onPairingRequired?.call();
          initiatorGuid ??= await (identityStore ?? SonyPtpIdentityStore.shared)
              .load()
              .timeout(timeout);
          checkCancelled();
        }
        if (SonyDescription.tag(did, 'X_SSH_Support') == 'Enable' &&
            secureTransport != null) {
          final route = await secureTransport!(descriptionUrl.host)
              .then((route) async {
                if (generation != _generation) {
                  await route.close();
                  throw StateError('Live view cancelled');
                }
                return route;
              })
              .timeout(timeout);
          if (generation != _generation) {
            await route.close();
            checkCancelled();
          }
          _route = route;
        }
        SonyDescription.validateDid(
          did,
          secure: _route != null,
          wifiPairing: initiatorGuid != null,
        );
      }
      checkCancelled();
      _session = SonyPtpSession(timeout: timeout, initiatorGuid: initiatorGuid);
      debugPrint('SonyLiveView stage=ptp_handshake result=started');
      await _session!.connect(
        _route?.host ?? descriptionUrl.host,
        port: _route?.ptpPort ?? 15740,
      );
      checkCancelled();
      debugPrint('SonyLiveView stage=ptp_handshake result=accepted');
      if (!_session!.connected) {
        throw StateError('Camera control session closed during initialization');
      }
      _sessionClosed = _session!.disconnected.listen((_) {
        if (generation != _generation) return;
        _frames.addError(StateError('Camera control session closed'));
        _liveFrames.addError(StateError('Camera control session closed'));
        unawaited(stop());
      });
      final properties = await _session!.deviceProperties();
      checkCancelled();
      _properties = properties;
      _stream = SonyFrameStream(timeout: timeout);
      final liveView =
          description.liveView ??
          SonyDescription.localUrl(
            descriptionUrl,
            await _session!.liveViewUrl(),
          );
      checkCancelled();
      _liveFramesSub = _stream!.liveFrames.listen(
        (frame) {
          if (generation == _generation) _liveFrames.add(frame);
        },
        onError: (Object error, StackTrace stack) {
          if (generation == _generation) _liveFrames.addError(error, stack);
        },
      );
      _framesSub = _stream!
          .read(_route?.mapUrl(liveView) ?? liveView)
          .listen(
            (frame) {
              if (generation == _generation) _frames.add(frame);
            },
            onError: (Object e) {
              if (generation != _generation) return;
              _frames.addError(e);
              unawaited(stop());
            },
            onDone: () {
              if (generation != _generation) return;
              _frames.addError(StateError('Camera live-view stream ended'));
              _liveFrames.addError(StateError('Camera live-view stream ended'));
              unawaited(stop());
            },
          );
    } catch (_) {
      if (generation == _generation) await stop();
      rethrow;
    } finally {
      discovery?.close(force: true);
      if (identical(_discovery, discovery)) _discovery = null;
    }
  }

  Future<void> stop() async {
    _generation++;
    final sessionClosed = _sessionClosed,
        stream = _stream,
        framesSub = _framesSub,
        liveFramesSub = _liveFramesSub,
        session = _session,
        route = _route,
        discovery = _discovery;
    _sessionClosed = null;
    _stream = null;
    _framesSub = null;
    _liveFramesSub = null;
    _properties = null;
    _session = null;
    _route = null;
    _discovery = null;
    discovery?.close(force: true);
    await sessionClosed?.cancel();
    await liveFramesSub?.cancel();
    await stream?.close();
    // The HTTP transport is already closed. An async generator can still be
    // waiting for its pending request future; do not hold Stop behind that.
    final cancelled = framesSub?.cancel();
    if (cancelled != null) unawaited(cancelled.catchError((Object _) {}));
    await session?.close();
    await route?.close();
  }

  Future<void> dispose() async {
    await stop();
    await _frames.close();
    await _liveFrames.close();
  }
}

class SonyDiscovery {
  SonyDiscovery({
    this.timeout = const Duration(seconds: 5),
    this.port = 1900,
    this.onDiagnostic,
    this.interfaces,
  });
  final Duration timeout;
  final int port;
  final void Function(String message)? onDiagnostic;
  final Future<List<NetworkInterface>> Function()? interfaces;

  void _trace(String stage, [String detail = '']) {
    final message =
        'SonyDiscovery stage=$stage${detail.isEmpty ? '' : ' $detail'}';
    if (onDiagnostic != null) {
      onDiagnostic!(message);
    } else {
      debugPrint(message);
    }
  }

  static Future<List<NetworkInterface>> _wifiInterfaces() async => [
    for (final iface in await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    ))
      if ([
        'wlan',
        'wifi',
        'ap',
        'swlan',
        'softap',
        'eth',
        'en',
        'bridge',
      ].any(iface.name.toLowerCase().startsWith))
        iface,
  ];

  /// Non-loopback IPv4 addresses of this device, Wi-Fi/AP interfaces first.
  Future<List<String>> _localSourceAddresses() async {
    final addresses = <String>[];
    void add(InternetAddress address) {
      if (address.type != InternetAddressType.IPv4 ||
          address.isLoopback ||
          address.isLinkLocal ||
          address.address == '0.0.0.0' ||
          addresses.contains(address.address)) {
        return;
      }
      addresses.add(address.address);
    }

    try {
      for (final iface in await (interfaces?.call() ?? _wifiInterfaces())) {
        for (final address in iface.addresses) {
          add(address);
        }
      }
    } catch (_) {}
    if (addresses.isEmpty) {
      try {
        for (final iface
            in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
          if (iface.name.toLowerCase() == 'lo') continue;
          for (final address in iface.addresses) {
            add(address);
          }
        }
      } catch (_) {}
    }
    return addresses;
  }

  static String _parseReason(Object error) {
    if (error is! FormatException) return error.runtimeType.toString();
    return switch (error.message) {
      'Camera does not advertise a live-view URL' => 'missing_liveview_url',
      'Camera does not advertise a DigitalImaging description' =>
        'missing_digital_imaging',
      'Malformed camera XML' => 'malformed_xml',
      'Discovery description limit' => 'description_limit',
      _ => 'invalid_description',
    };
  }

  /// Picks the local address that belongs to the same IPv4 /24 as [peer].
  ///
  /// Only the OS interface list is consulted, and the camera's own address is
  /// never returned: the peer is not a local source. Ambiguous or missing
  /// matches return null so a wrong FTP server address is never sent.
  static String? preferredLocalAddress(List<String> candidates, String peer) {
    final remote = InternetAddress.tryParse(peer);
    if (remote == null || remote.type != InternetAddressType.IPv4) return null;
    final usable = <String>[];
    for (final candidate in candidates) {
      final local = InternetAddress.tryParse(candidate);
      if (local == null ||
          local.type != InternetAddressType.IPv4 ||
          local.isLoopback ||
          local.isLinkLocal ||
          local.address == '0.0.0.0' ||
          local.address == remote.address) {
        continue;
      }
      usable.add(local.address);
    }
    final sameSubnet = [
      for (final address in usable)
        if (_sameSubnet(InternetAddress(address), remote)) address,
    ];
    if (sameSubnet.length == 1) return sameSubnet.single;
    // Missing or ambiguous subnet match: reporting a guess could point the
    // camera's FTP client at an address that never answers.
    return null;
  }

  static bool _sameSubnet(InternetAddress a, InternetAddress b) {
    final x = a.rawAddress, y = b.rawAddress;
    return x.length == 4 &&
        y.length == 4 &&
        x[0] == y[0] &&
        x[1] == y[1] &&
        x[2] == y[2];
  }

  Future<Uri> find({String? cameraHost, String? sourceAddress, String? expectedUuid,
    void Function(String peer, String source)? onReachable}) async {
    if (cameraHost != null) {
      SonyDescription.localUrl(Uri.parse('http://$cameraHost/'), '');
    }
    InternetAddress? source;
    if (sourceAddress != null && sourceAddress.isNotEmpty) {
      SonyDescription.localUrl(Uri.parse('http://$sourceAddress/'), '');
      source = InternetAddress(sourceAddress);
    }
    final socket = await RawDatagramSocket.bind(
      source ?? InternetAddress.anyIPv4,
      0,
    );
    final client = HttpClient()..connectionTimeout = timeout;
    // Local interface addresses, resolved once per discovery.
    List<String>? localSources;
    Future<String?> localAddressFor(String peer) async {
      if (sourceAddress != null && sourceAddress.isNotEmpty) {
        return sourceAddress;
      }
      localSources ??= await _localSourceAddresses();
      return preferredLocalAddress(localSources!, peer);
    }
    final candidates = <Uri>{};
    final found = Completer<Uri>();
    var closed = false;
    var lastStage = 'udp_response';
    void trace(String stage, [String detail = '']) {
      if (!closed) _trace(stage, detail);
    }

    Future<void> probe(Uri uri) async {
      var stage = 'description_http';
      try {
        final request = await client.getUrl(uri).timeout(timeout);
        request.followRedirects = false;
        final response = await request.close().timeout(timeout);
        trace(stage, 'status=${response.statusCode}');
        if (response.statusCode != 200) return;
        stage = 'description_body';
        final bytes = BytesBuilder();
        await for (final chunk in response.timeout(timeout)) {
          if (bytes.length + chunk.length > 1024 * 1024) {
            throw const FormatException('Discovery description limit');
          }
          bytes.add(chunk);
        }
        trace(stage, 'bytes=${bytes.length}');
        stage = 'description_parse';
        final xml = utf8.decode(bytes.takeBytes());
        if (kDebugMode) {
          trace(
            'description_tags',
            'tags=${SonyDescription.descriptionTags(xml)}',
          );
        }
        SonyDescription.parse(uri, xml);
        if (expectedUuid != null && SonyDescription.tag(xml, 'UDN')?.toLowerCase() != expectedUuid.toLowerCase()) {
          trace(stage, 'result=other_camera');
          return;
        }
        trace(stage, 'result=accepted');
        final localAddress = await localAddressFor(uri.host);
        trace('local_address', 'source=${localAddress ?? 'unknown'}');
        if (!closed && !found.isCompleted && localAddress != null) {
          onReachable?.call(uri.host, localAddress);
          found.complete(uri);
        }
      } catch (error) {
        lastStage = stage;
        trace(
          stage,
          'error=${error.runtimeType} reason=${_parseReason(error)}',
        );
      }
    }

    void acceptDatagram(Datagram d) {
      if (cameraHost != null && d.address.address != cameraHost) {
        trace('udp_response', 'result=other_peer');
        return;
      }
      lastStage = 'location';
      trace('udp_response', 'bytes=${d.data.length}');
      try {
        final text = utf8.decode(d.data);
        final m = RegExp(
          r'^location:\s*(\S+)\s*$',
          caseSensitive: false,
          multiLine: true,
        ).firstMatch(text);
        if (m == null) {
          trace('location', 'result=absent');
          return;
        }
        final uri = Uri.parse(m.group(1)!);
        SonyDescription.localUrl(
          Uri.parse('http://${d.address.address}/'),
          uri.toString(),
        );
        if (kDebugMode) {
          final safe = Uri(
            scheme: uri.scheme,
            host: uri.host,
            port: uri.hasPort ? uri.port : null,
            path: uri.path,
          );
          trace('location_url', 'url=$safe');
        }
        trace('location', 'result=accepted');
        lastStage = 'description_http';
        if (!found.isCompleted &&
            candidates.length < 16 &&
            candidates.add(uri)) {
          unawaited(probe(uri));
        }
      } catch (error) {
        trace('location', 'result=rejected error=${error.runtimeType}');
      }
    }
    final sub = socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      Datagram? datagram;
      while ((datagram = socket.receive()) != null) {
        acceptDatagram(datagram!);
      }
    });
    try {
      final message =
          'M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"\r\nMX: 2\r\nST: ssdp:all\r\n\r\n';
      final bytes = utf8.encode(message);
      if (cameraHost != null) {
        final sent = socket.send(bytes, InternetAddress(cameraHost), port);
        trace('unicast_send', 'bytes=$sent');
      }
      // Multicast must leave through a local Wi-Fi/AP interface, rather than
      // Android's default cellular route. A known FTP peer remains the filter.
      try {
        final sources = source != null
            ? [source]
            : [
                for (final iface
                    in await (interfaces?.call() ?? _wifiInterfaces()))
                  ...iface.addresses.where(
                    (a) => a.type == InternetAddressType.IPv4,
                  ),
              ];
        for (final address in sources) {
          try {
            socket.setRawOption(
              RawSocketOption(
                RawSocketOption.levelIPv4,
                RawSocketOption.IPv4MulticastInterface,
                address.rawAddress,
              ),
            );
            final sent = socket.send(
              bytes,
              InternetAddress('239.255.255.250'),
              port,
            );
            trace(
              'multicast_send',
              'source=${source == null ? 'wifi_interface' : 'explicit'} bytes=$sent',
            );
          } catch (error) {
            trace('multicast_send', 'error=${error.runtimeType}');
          }
        }
      } catch (error) {
        trace('multicast_interfaces', 'error=${error.runtimeType}');
      }
      return await found.future.timeout(
        timeout,
        onTimeout: () {
          trace('timeout', 'last=$lastStage');
          throw TimeoutException('Camera discovery timed out at $lastStage');
        },
      );
    } finally {
      closed = true;
      await sub.cancel();
      socket.close();
      client.close(force: true);
    }
  }
}
