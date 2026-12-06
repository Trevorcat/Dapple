import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/services/sony/sony_liveview.dart';

void main() {
  test('property failures expose only structural offset code type and form diagnostics', () {
    final bytes = Uint8List.fromList([
      1,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      1,
      0x50,
      4,
      0,
      0,
      1,
      0,
      0,
      0,
      0,
      9,
    ]);
    try {
      SonyPtpSession.propertyLiveViewUrl(bytes);
      fail('Unknown form must fail');
    } on FormatException catch (error) {
      expect(error.toString(), contains('reason=unknown_form'));
      expect(error.toString(), contains('offset=19'));
      expect(error.toString(), contains('code=20481'));
      expect(error.toString(), contains('type=4'));
      expect(error.toString(), contains('form=9'));
    }
  });
  test('D278 property parsing bounds strings, skips control and enum records, and rejects disabled or duplicate URLs', () {
    const url = 'http://192.168.1.5:60152/announced-path';
    List<int> urlRecord({int enabled = 1, bool terminated = true}) => [
      0x78,
      0xd2,
      0xff,
      0xff,
      0,
      enabled,
      0,
      url.length + (terminated ? 1 : 0),
      for (final unit in url.codeUnits) ...[unit & 255, unit >> 8],
      if (terminated) ...[0, 0],
      0,
    ];
    Uint8List dataset(List<List<int>> records) => Uint8List.fromList([
      records.length,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      for (final record in records) ...record,
    ]);
    final valid = dataset([urlRecord()]);
    expect(SonyPtpSession.propertyLiveViewUrl(valid), url);
    // Actual alpha7R V firmware 4.00 D278 uses a counted UTF-16 URL without a
    // trailing NUL. The next property starts immediately after that count.
    expect(
      SonyPtpSession.propertyLiveViewUrl(dataset([
        urlRecord(terminated: false),
        [1, 0x50, 4, 0, 1, 1, 0, 0, 1, 0, 0],
      ])),
      url,
    );
    expect(
      SonyPtpSession.propertyLiveViewUrl(
        dataset([
          // A known shutter control can be present even if the supported
          // control list is incomplete; its four reserved bytes are not values.
          [0xc1, 0xd2, 2, 0, 0, 1, 0, 0, 0, 0, 0],
          urlRecord(),
        ]),
      ),
      url,
    );
    for (var end = 0; end < valid.length; end++) {
      expect(
        () => SonyPtpSession.propertyLiveViewUrl(
          Uint8List.sublistView(valid, 0, end),
        ),
        throwsFormatException,
      );
    }
    expect(
      SonyPtpSession.propertyLiveViewUrl(
        dataset([
          [0xfa, 0xd2, 2, 0, 0, 1, 0, 0, 0, 0, 0],
          [1, 0x50, 4, 0, 1, 1, 0, 0, 1, 0, 2, 1, 0, 1, 0, 1, 0, 1, 0],
          urlRecord(enabled: 2),
        ]),
        controlCodes: {0xd2fa},
      ),
      url,
    );
    expect(
      () =>
          SonyPtpSession.propertyLiveViewUrl(dataset([urlRecord(enabled: 0)])),
      throwsUnsupportedError,
    );
    expect(
      () => SonyPtpSession.propertyLiveViewUrl(
        dataset([urlRecord(), urlRecord()]),
      ),
      throwsFormatException,
    );
  });
  test('DigitalImaging description may omit the optional DD live-view URL', () {
    final dd = SonyDescription.parse(
      Uri.parse('http://192.168.1.5/dd.xml'),
      '<root><service><serviceType>urn:schemas-sony-com:service:DigitalImaging:1</serviceType><SCPDURL>/did.xml</SCPDURL></service></root>',
    );
    expect(dd.liveView, isNull);
    expect(dd.did, Uri.parse('http://192.168.1.5/did.xml'));
  });
  test('secure route only remaps announced forwarded ports', () {
    final route = SonyTransportRoute(
      host: '127.0.0.1',
      ptpPort: 10001,
      forwardedPorts: {8080: 10002},
      close: () async {},
    );
    expect(
      route.mapUrl(Uri.parse('http://192.168.1.2:8080/live?q=1')).toString(),
      'http://127.0.0.1:10002/live?q=1',
    );
    expect(
      () => route.mapUrl(Uri.parse('http://192.168.1.2:8000/live')),
      throwsUnsupportedError,
    );
  });
  test(
    'reject truncated Sony capability dataset and required secure transports',
    () {
      expect(
        () => SonyPtpSession.validateExtendedInfo(Uint8List.fromList([1])),
        throwsFormatException,
      );
      expect(
        () => SonyDescription.validateDid(
          '<X_SSH_Support>Enable</X_SSH_Support>',
        ),
        throwsUnsupportedError,
      );
    },
  );
  test('closing pending fragmented read cancels immediately', () async {
    final bus = StreamController<List<int>>();
    final reader = SonyByteReader(bus.stream);
    final pending = reader.read(16);
    final check = expectLater(pending, throwsFormatException);
    bus.add([1, 2]);
    await reader.close();
    await check;
    await bus.close();
  });
  test('truncated frame errors rather than publishing partial image', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      final h = ByteData(16)
        ..setUint32(0, 16, Endian.little)
        ..setUint32(4, 9, Endian.little);
      r.response.add([...h.buffer.asUint8List(), 1]);
      await r.response.close();
    });
    await expectLater(
      SonyFrameStream()
          .read(Uri.parse('http://127.0.0.1:${server.port}/live'))
          .toList(),
      throwsFormatException,
    );
    await server.close(force: true);
  });
  test('fragmented HTTP frames obey little endian offsets', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final header = ByteData(16)
      ..setUint32(0, 16, Endian.little)
      ..setUint32(4, 3, Endian.little)
      ..setUint32(8, 19, Endian.little)
      ..setUint32(12, 0, Endian.little);
    server.listen((r) async {
      for (final b in [...header.buffer.asUint8List(), 1, 2, 3]) {
        r.response.add([b]);
        await r.response.flush();
      }
      await r.response.close();
    });
    final frames = await SonyFrameStream()
        .read(Uri.parse('http://127.0.0.1:${server.port}/live'))
        .toList();
    expect(frames.single, [1, 2, 3]);
    await server.close(force: true);
  });
  test('rejects malformed offsets and foreign advertised URLs', () async {
    expect(
      () => SonyDescription.localUrl(
        Uri.parse('http://192.168.1.2/dd.xml'),
        'http://example.com/live',
      ),
      throwsFormatException,
    );
    expect(
      () => SonyFrameStream.frameLength(Uint8List(16)),
      throwsFormatException,
    );
  });
  test(
    'PTP command/event init and Sony handshake use validated transaction IDs',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final seen = <int>[];
      int index = 0;
      server.listen((s) {
        final reader = SonyByteReader(s);
        unawaited(() async {
          try {
            final init = await reader.packet();
            if (index++ == 0) {
              expect(init.type, 1);
              s.add(
                SonyPtpPacket(
                  2,
                  Uint8List.fromList([
                    1,
                    0,
                    0,
                    0,
                    ...List.filled(16, 0),
                    0,
                    0,
                    0,
                    0,
                    1,
                    0,
                  ]),
                ).encode(),
              );
              while (true) {
                final p = await reader.packet();
                final b = ByteData.sublistView(p.payload);
                final op = b.getUint16(4, Endian.little),
                    tx = b.getUint32(6, Endian.little);
                seen.add(op);
                if (op == 0x1001 || op == 0x9202) {
                  final payload = op == 0x1001
                      ? [
                          100,
                          0,
                          0,
                          0,
                          0,
                          0,
                          0,
                          0,
                          0,
                          0,
                          0,
                          3,
                          0,
                          0,
                          0,
                          1,
                          146,
                          2,
                          146,
                          16,
                          146,
                        ]
                      : [100, 0, 0, 0, 0, 0, 0, 0, 0, 0];
                  final start = ByteData(12)
                    ..setUint32(0, tx, Endian.little)
                    ..setUint64(4, payload.length, Endian.little);
                  s.add(SonyPtpPacket(9, start.buffer.asUint8List()).encode());
                  final end = ByteData(4)..setUint32(0, tx, Endian.little);
                  s.add(
                    SonyPtpPacket(
                      12,
                      Uint8List.fromList([
                        ...end.buffer.asUint8List(),
                        ...payload,
                      ]),
                    ).encode(),
                  );
                }
                final res = ByteData(6)
                  ..setUint16(0, 0x2001, Endian.little)
                  ..setUint32(2, tx, Endian.little);
                s.add(SonyPtpPacket(7, res.buffer.asUint8List()).encode());
              }
            } else {
              expect(init.type, 3);
              s.add(SonyPtpPacket(4, Uint8List(0)).encode());
            }
          } catch (_) {}
        }());
      });
      final session = SonyPtpSession();
      await session.connect('127.0.0.1', port: server.port);
      expect(seen, [0x1001, 0x9210, 0x9201, 0x9201, 0x9202, 0x9201]);
      await session.close();
      await server.close();
    },
  );
}
