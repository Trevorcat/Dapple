import 'dart:async';
import 'dart:typed_data';

import 'package:dapple/camera/ptpip/ptpip_transport.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('reads across arbitrary chunk boundaries without reordering or losing bytes', () async {
    final source = StreamController<List<int>>();
    final reader = PtpByteReader(source.stream, timeout: const Duration(seconds: 2));
    final data = Uint8List.fromList([for (var i = 0; i < 1000; i++) i % 251]);
    // 7-byte chunks, then reads of unrelated sizes.
    unawaited(() async {
      for (var i = 0; i < data.length; i += 7) {
        source.add(data.sublist(i, i + 7 > data.length ? data.length : i + 7));
        if (i % 140 == 0) await Future<void>.delayed(Duration.zero);
      }
    }());
    final out = <int>[];
    for (final n in [1, 3, 100, 250, 646]) {
      out.addAll((await reader.read(n))!);
    }
    expect(out, data);
    await reader.close();
    await source.close();
  });

  test('a packet split into single bytes is reassembled', () async {
    final source = StreamController<List<int>>();
    final reader = PtpByteReader(source.stream);
    final packet = PtpPacket(9, Uint8List.fromList([1, 2, 3, 4, 5])).encode();
    for (final b in packet) {
      source.add([b]);
    }
    final got = await reader.packet();
    expect(got.type, 9);
    expect(got.payload, [1, 2, 3, 4, 5]);
    await reader.close();
    await source.close();
  });

  test('the buffer limit fails the reader instead of growing for ever', () async {
    final source = StreamController<List<int>>();
    final reader = PtpByteReader(source.stream, maxBytes: 64, timeout: const Duration(seconds: 1));
    source.add(Uint8List(40));
    source.add(Uint8List(40));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await expectLater(reader.read(10), throwsA(isA<FormatException>()));
    await source.close();
  });

  test('clean EOF returns null only on an empty buffer', () async {
    final source = StreamController<List<int>>();
    final reader = PtpByteReader(source.stream);
    source.add([1, 2]);
    await source.close();
    expect(await reader.read(2), [1, 2]);
    expect(await reader.read(1, cleanEof: true), isNull);
  });
}
