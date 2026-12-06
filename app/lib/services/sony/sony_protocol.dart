import 'dart:convert';
import 'dart:typed_data';

class SonyProtocol {
  static String uuid(String short) =>
      '0000${short.toLowerCase()}-0000-1000-8000-00805f9b34fb';
  static Uint8List field(List<int> payload) {
    if (payload.length > 65533) throw ArgumentError('Field too long');
    final n = payload.length + 2;
    return Uint8List.fromList([n >> 8, n & 255, 0, 0, ...payload]);
  }

  static Uint8List text(String s) => field(utf8.encode(s));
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
      throw StateError(
        'Camera rejected Wi-Fi configuration (result ${b[3]}, reason ${ByteData.sublistView(b).getUint32(4)})',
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
