import 'dart:typed_data';

import 'package:dapple/services/sony/sony_control.dart';
import 'package:dapple/services/sony/sony_liveview.dart';
import 'package:dapple/services/sony/sony_properties.dart';
import 'package:flutter_test/flutter_test.dart';

// In-memory property transport: no sockets or camera data.
class _PropertySession extends SonyPtpSession {
  int requests = 0;
  Uint8List bytes = Uint8List(8);

  @override
  Future<Uint8List> operation(int code, List<int> parameters) async {
    expect(code, 0x9209);
    expect(parameters, [0]);
    requests++;
    return bytes;
  }
}

Uint8List _syntheticFrame({bool metadata = true}) {
  final m = ByteData(120)
    ..setUint16(0, 102, Endian.little)
    ..setUint8(2, 2)
    ..setUint32(16, 2, Endian.little)
    ..setInt32(24, -12, Endian.little)
    ..setInt32(28, 34, Endian.little);
  for (var i = 40; i < 120; i += 16) {
    m.setInt32(i, 1000, Endian.little);
    m.setInt32(i + 4, 800, Endian.little);
  }
  final bytes = Uint8List(19 + (metadata ? m.lengthInBytes : 0));
  ByteData.sublistView(bytes)
    ..setUint32(0, 16, Endian.little)
    ..setUint32(4, 3, Endian.little)
    ..setUint32(8, 19, Endian.little)
    ..setUint32(12, metadata ? m.lengthInBytes : 0, Endian.little);
  bytes.setRange(16, 19, [0xff, 0xd8, 0xff]);
  if (metadata) bytes.setRange(19, bytes.length, m.buffer.asUint8List());
  return bytes;
}

void main() {
  test('control packets encode DataOut request, length, payload and end', () {
    const tx = 0x12345678;
    for (final command in [
      SonyControlCommand.pressS1(),
      SonyControlCommand.releaseS2(flag: 1),
      SonyControlCommand.remoteTouch(200, 100),
      SonyControlCommand.shoot(),
    ]) {
      final packets = SonyPtpSession.controlPackets(command, tx);
      expect(packets.length, 4);
      final data = packets.map(ByteData.sublistView).toList();
      for (var i = 0; i < packets.length; i++) {
        expect(data[i].getUint32(0, Endian.little), packets[i].length);
        expect(data[i].getUint32(4, Endian.little), [6, 9, 10, 11][i]);
      }
      expect(packets[0].length, 18 + command.parameters.length * 4);
      expect(data[0].getUint32(8, Endian.little), 2);
      expect(data[0].getUint16(12, Endian.little), 0x9207);
      expect(data[0].getUint32(14, Endian.little), tx);
      for (var i = 0; i < command.parameters.length; i++) {
        expect(
          data[0].getUint32(18 + i * 4, Endian.little),
          command.parameters[i],
        );
      }
      expect(packets[1].length, 20);
      expect(data[1].getUint32(8, Endian.little), tx);
      expect(data[1].getUint64(12, Endian.little), command.data.length);
      expect(data[2].getUint32(8, Endian.little), tx);
      expect(packets[2].sublist(12), command.data);
      expect(packets[3].length, 12);
      expect(data[3].getUint32(8, Endian.little), tx);
    }
  });

  test('frame helper delivers JPEG with metadata from one complete frame', () {
    final bytes = _syntheticFrame();
    final frame = SonyFrameStream.parseFrame(bytes);
    expect(SonyFrameStream.frameLength(bytes), bytes.length);
    expect(frame.jpeg, [0xff, 0xd8, 0xff]);
    expect(frame.metadata.header.coordinateType, 2);
    expect(frame.metadata.header.version, 102);
    expect(frame.metadata.level!.xAxisDegree, -12);
    expect(frame.metadata.level!.yAxisDegree, 34);
    expect(frame.metadata.afFrames, isEmpty);
    final empty = SonyFrameStream.parseFrame(_syntheticFrame(metadata: false));
    expect(empty.jpeg, frame.jpeg);
    expect(empty.metadata.level, isNull);
    expect(
      () => SonyFrameStream.parseFrame(bytes.sublist(0, bytes.length - 1)),
      throwsFormatException,
    );
  });

  test('property requests share a cache, including concurrent callers', () async {
    final session = _PropertySession();
    final results = await Future.wait([
      session.deviceProperties(),
      session.deviceProperties(),
    ]);
    expect(results.first, isA<SonyPropertyDataset>());
    expect(identical(results.first, results.last), isTrue);
    expect(identical(await session.deviceProperties(), results.first), isTrue);
    expect(session.requests, 1);
    await expectLater(session.liveViewUrl(), throwsUnsupportedError);
    expect(session.requests, 1);
    await session.deviceProperties(force: true);
    expect(session.requests, 2);
  });

  test('malformed properties fail and can be retried', () async {
    final session = _PropertySession()..bytes = Uint8List(1);
    await expectLater(session.deviceProperties(), throwsFormatException);
    session.bytes = Uint8List(8);
    expect((await session.deviceProperties()).properties, isEmpty);
    expect(session.requests, 2);
  });

  test('live-view URL reuses the parsed property dataset', () async {
    const url = 'http://192.168.1.2/live?value=%2F';
    final session = _PropertySession()
      ..bytes = Uint8List.fromList([
        1, 0, 0, 0, 0, 0, 0, 0, // uint64 descriptor count.
        0x78, 0xd2, 0xff, 0xff, 0, 1,
        0, // Empty default string.
        url.length,
        for (final unit in url.codeUnits) ...[unit & 255, unit >> 8],
        0, // Scalar form; the counted URL has no NUL terminator.
      ]);
    final properties = await session.deviceProperties();
    expect(await session.liveViewUrl(), url);
    expect(identical(await session.deviceProperties(), properties), isTrue);
    expect(session.requests, 1);
  });

  test('metadata stream closes with its frame transport', () async {
    final stream = SonyFrameStream();
    expect(stream.liveFrames.isBroadcast, isTrue);
    final done = stream.liveFrames.toList();
    await stream.close();
    expect(await done, isEmpty);
  });

  test('control requires a connected session or live view', () async {
    final command = SonyControlCommand.pressS1();
    final session = SonyPtpSession();
    await expectLater(session.control(command), throwsStateError);
    await session.close();
    final view = SonyLiveView();
    expect(view.properties, isNull);
    expect(view.liveFrames.isBroadcast, isTrue);
    await expectLater(view.control(command), throwsStateError);
    await view.dispose();
  });
}
