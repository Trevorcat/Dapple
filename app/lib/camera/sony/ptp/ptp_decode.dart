import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'sony_control.dart';
import 'ptp_transport.dart';

/// Pure PTP/Sony wire encoding and decoding plus debug-only dataset capture.
class SonyPtpDecode {
  const SonyPtpDecode._();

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

  /// Encodes the complete DataOut phase without opening a transport.
  static List<Uint8List> controlPackets(SonyControlCommand command, int tx) {
    final parameters = command.parameters;
    final request = ByteData(10 + parameters.length * 4)
      ..setUint32(0, command.data.isEmpty ? 1 : 2, Endian.little)
      ..setUint16(4, command.opcode, Endian.little)
      ..setUint32(6, tx, Endian.little);
    for (var i = 0; i < parameters.length; i++) {
      request.setUint32(10 + i * 4, parameters[i], Endian.little);
    }
    if (command.data.isEmpty) {
      return [SonyPtpPacket(6, request.buffer.asUint8List()).encode()];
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
        12,
        Uint8List.fromList([...transaction, ...command.data]),
      ).encode(),
    ];
  }

  // Temporary device diagnostic: private app cache only, never a log payload.
  // Capture failures after the existing transport bound, preserving the parser
  // error even if storage or the platform plugin is unavailable.
  static Future<void> capturePropertyFailure(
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
  static Future<void> capturePropertyDataset(Uint8List data) async {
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
  static const _knownControlCodes = <int>{
    53953,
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
    Never invalid(String reason) => throw SonyPropertyParseException(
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
}
