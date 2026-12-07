import '../../../core/user_failure.dart';

import 'dart:convert';
import 'dart:typed_data';

class SonyApConfigurationFailure extends StateError implements UserFacingFailure {
  SonyApConfigurationFailure(this.result, this.reason)
    : userMessage = _message(result, reason),
      super(_message(result, reason));
  final int result, reason;
  @override
  final String userMessage;
  static String _message(int result, int reason) {
    if (result == 3) {
      return switch (reason) {
        4 => '相机已登记的 Wi-Fi 接入点已满。请在相机接入点设置中删除不用的旧热点，再使用已保存的 Dapple 热点配置。',
        2 => '相机找不到指定热点。请确认手机热点已开启。',
        3 || 5 => '相机未能连接热点。请确认手机热点可用。',
        6 || 7 || 8 || 10 => '相机热点认证失败。请检查已保存热点的密码和安全设置。',
        _ => '相机未接受 Wi-Fi 连接设置。请检查相机的接入点设置。',
      };
    }
    return '相机未能保存 Wi-Fi 设置。请检查相机的接入点设置。';
  }
}

class SonyCameraWifiStatus {
  const SonyCameraWifiStatus(this.state, this.error);

  /// CC09 wire values: 0 off, 1 launching, 2 launched, 3 terminating.
  final int state, error;
}

class SonyProtocol {
  /// CC09 contains length-prefixed typed records, not a single Wi-Fi result.
  static SonyCameraWifiStatus? cameraWifiStatus(Uint8List bytes) {
    SonyCameraWifiStatus? wifi;
    for (var offset = 0; offset < bytes.length;) {
      final length = bytes[offset] + 1;
      if (length < 3 || offset + length > bytes.length) {
        throw const FormatException('Truncated camera status');
      }
      final type = (bytes[offset + 1] << 8) | bytes[offset + 2];
      if (type == 1) {
        if (length != 5 || bytes[offset + 3] > 3 || bytes[offset + 4] > 5) {
          throw const FormatException('Invalid camera Wi-Fi status');
        }
        final next = SonyCameraWifiStatus(bytes[offset + 3], bytes[offset + 4]);
        if (wifi != null &&
            (wifi.state != next.state || wifi.error != next.error)) {
          throw const FormatException('Ambiguous camera Wi-Fi status');
        }
        wifi = next;
      }
      offset += length;
    }
    return wifi;
  }

  /// CC06/07 use the three-byte typed-field header; CC0C has no header.
  /// Errors deliberately exclude the source bytes, which contain credentials.
  static String cameraWifiCredential(Uint8List bytes) {
    // The original only strips these three bytes; their length semantics are
    // not established for CC06/07, so do not infer them from CC09 records.
    if (bytes.length <= 3) {
      throw const FormatException('Truncated camera Wi-Fi credential');
    }
    final payload = bytes.sublist(3);
    if (payload.any((b) => b < 32 || b > 126)) {
      throw const FormatException('Invalid camera Wi-Fi credential');
    }
    return ascii.decode(payload);
  }

  static String? cameraWifiBssid(Uint8List bytes) {
    if (bytes.isEmpty) return null;
    if (bytes.any((b) => b > 127)) {
      throw const FormatException('Invalid camera Wi-Fi BSSID');
    }
    final value = ascii.decode(bytes);
    if (!RegExp(r'^(?:[0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$').hasMatch(value)) {
      throw const FormatException('Invalid camera Wi-Fi BSSID');
    }
    return value;
  }

  static String uuid(String short) =>
      '0000${short.toLowerCase()}-0000-1000-8000-00805f9b34fb';
  static Uint8List field(List<int> payload) {
    if (payload.length > 65533) throw ArgumentError('Field too long');
    final n = payload.length + 2;
    return Uint8List.fromList([n >> 8, n & 255, 0, 0, ...payload]);
  }

  static Uint8List text(String s) => field(utf8.encode(s));
  static List<String> _ftpSlotRows(Uint8List bytes) {
    if (bytes.length < 3) throw const FormatException('Invalid FTP slot list');
    return utf8.decode(bytes.sublist(3)).split('\n');
  }

  /// NUL-only trailing rows terminate CC40; they are not writable slots.
  /// Keep interior markers in place so following physical slot numbers never shift.
  static List<String> ftpSlots(Uint8List bytes) {
    final rows = _ftpSlotRows(bytes);
    while (rows.isNotEmpty && rows.last == '\u0000') {
      rows.removeLast();
    }
    return rows;
  }

  /// No server names or configuration values may enter diagnostics.
  static String ftpSlotStructure(Uint8List bytes) {
    final rows = _ftpSlotRows(bytes);
    return 'CC40 rows=${rows.length} ${[for (var i = 0; i < rows.length; i++) 'slot=${i + 1} chars=${rows[i].runes.length} nul=${rows[i].contains('\u0000')}'].join('; ')}';
  }

  static Uint8List number(int n, {int width = 0}) {
    if (n < 0) throw ArgumentError('Negative field');
    return field(
      n.toString().padLeft(width, '0').codeUnits.map((c) => c - 48).toList(),
    );
  }

  static void ftpResult(Uint8List b) {
    if (b.length < 5 || b[0] != 8) {
      throw const FormatException('Invalid FTP result');
    }
    if (b[4] == 2 && b.length < 9) {
      throw const FormatException('Truncated FTP error');
    }
    if (b[4] != 0) {
      throw StateError(
        'Camera rejected FTP configuration (result ${b[4]}${b.length >= 9 ? ', fields 0x${ByteData.sublistView(b).getUint32(5).toRadixString(16)}' : ''})',
      );
    }
  }

  static void apResult(Uint8List b) {
    if (b.length < 8 || b[0] != 7 || b[1] != 0 || b[2] != 0) {
      throw const FormatException('Invalid AP result');
    }
    if (b[3] != 0) {
      throw SonyApConfigurationFailure(
        b[3],
        ByteData.sublistView(b).getUint32(4),
      );
    }
  }

  static String cameraModel(Uint8List b) {
    if (b.length < 5 || b[1] != 0 || b[2] != 0) {
      throw const FormatException('Invalid camera information');
    }
    final off = 4 + b[3];
    if (off >= b.length || off + 1 + b[off] > b.length) {
      throw const FormatException('Truncated camera information');
    }
    return ascii.decode(b.sublist(off + 1, off + 1 + b[off]));
  }
}
