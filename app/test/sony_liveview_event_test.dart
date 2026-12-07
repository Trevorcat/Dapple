import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/camera/vendors/sony/ptp/sony_liveview.dart';
import 'package:dapple/camera/vendors/sony/ptp/sony_control.dart';

void main() {
  for (final mode in [
    'early',
    'late',
    's2Press',
    's2Release',
    'wrongOpcode',
    'staleSession',
    'unrelated',
    'missing',
    'release',
    'reject',
    'shoot',
    'oldVersion',
    'unknownVersion',
    'stalledResponse',
  ]) {
    test('vendor confirmation $mode and bounded cleanup', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <Socket>[];
      Socket? events;
      final requests = <List<int>>[];
      void send(Socket s, int type, List<int> bytes) =>
          s.add(PtpPacket(type, Uint8List.fromList(bytes)).encode());
      void event(int code, int result) {
        final b = ByteData(14)
          ..setUint16(0, 0xc222, Endian.little)
          ..setUint32(6, ((mode == 'wrongOpcode' ? 0x9205 : 0x9207) << 16) | code, Endian.little)
          ..setUint32(10, result, Endian.little);
        send(events!, 8, b.buffer.asUint8List());
      }

      final sub = server.listen((socket) async {
        sockets.add(socket);
        final reader = PtpByteReader(socket);
        try {
          final init = await reader.packet();
          if (init.type == 3) {
            events = socket;
            send(socket, 4, []);
            return;
          }
          send(socket, 2, List.filled(24, 0));
          while (true) {
            final p = await reader.packet();
            if (p.type != 6) continue;
            final d = ByteData.sublistView(p.payload);
            final op = d.getUint16(4, Endian.little);
            final tx = d.getUint32(6, Endian.little);
            if (op == 0x9202) {
              expect([
                for (var i = 10; i < p.payload.length; i += 4)
                  d.getUint32(i, Endian.little),
              ], [300, if (mode != 'oldVersion' && mode != 'unknownVersion') 1]);
            }
            if (op == 0x1001 || op == 0x9202) {
              final bytes = op == 0x1001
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
                      mode == 'unknownVersion' ? 0 : 1,
                      0,
                      0,
                      0,
                      if (mode != 'unknownVersion') ...[22, 146],
                    ]
                  : List<int>.filled(10, 0);
              final start = ByteData(12)
                ..setUint32(0, tx, Endian.little)
                ..setUint64(4, bytes.length, Endian.little);
              send(socket, 9, start.buffer.asUint8List());
              final end = ByteData(4)..setUint32(0, tx, Endian.little);
              send(socket, 12, [...end.buffer.asUint8List(), ...bytes]);
            }
            if (op == 0x9207) {
              requests.add(p.encode());
              if (d.getUint32(0, Endian.little) == 2) {
                expect((await reader.packet()).type, 9);
                expect((await reader.packet()).type, 12);
              }
              if (mode == 'stalledResponse') continue;
              if ([
                'early',
                's2Press',
                'wrongOpcode',
                'reject',
                'shoot',
                'oldVersion',
                'unknownVersion',
              ].contains(mode)) {
                event(
                  mode == 'shoot' ? 0xd2c7 : mode == 's2Press' ? 0xd2c2 : 0xd2c1,
                  mode == 'reject' ? 2 : 1,
                );
                await events!.flush();
                await Future<void>.delayed(const Duration(milliseconds: 20));
              } else if (mode == 'unrelated') {
                event(0xd2c2, 1);
              }
            }
            final response = ByteData(op == 0x9216 ? 10 : 6)
              ..setUint16(0, 0x2001, Endian.little)
              ..setUint32(2, tx, Endian.little);
            if (op == 0x9216) {
              response.setUint32(
                6,
                mode == 'oldVersion' ? 309 : 310,
                Endian.little,
              );
            }
            send(socket, 7, response.buffer.asUint8List());
            if (op == 0x9207 && mode == 'late') {
              await socket.flush();
              await Future<void>.delayed(const Duration(milliseconds: 30));
              event(0xd2c1, 1);
            }
          }
        } on Exception {
          socket.destroy();
        }
      });
      final session = SonyPtpSession();
      try {
        await session.connect('127.0.0.1', port: server.port);
        final watch = Stopwatch()..start();
        final command = mode == 's2Press'
            ? SonyControlCommand.pressS2()
            : mode == 's2Release'
            ? SonyControlCommand.releaseS2()
            : mode == 'release'
            ? SonyControlCommand.releaseS1()
            : mode == 'shoot'
            ? SonyControlCommand.shoot()
            : SonyControlCommand.pressS1(flag: 1);
        if ([
          'early',
          'late',
          's2Press',
          's2Release',
          'release',
          'shoot',
          'oldVersion',
          'unknownVersion',
        ].contains(mode)) {
          await session.control(command);
          expect(session.connected, isTrue);
        } else {
          await expectLater(
            session.control(command),
            mode == 'reject'
                ? throwsStateError
                : throwsA(isA<TimeoutException>()),
          );
          expect(session.connected, isFalse);
          await expectLater(session.control(command), throwsStateError);
          if (mode == 'staleSession') {
            final oldEvents = events!;
            final fresh = SonyPtpSession();
            try {
              await fresh.connect('127.0.0.1', port: server.port);
              final pending = fresh.control(SonyControlCommand.pressS1(flag: 1));
              // An old connection's delayed success must never acknowledge the
              // identically coded command in the new session.
              final stale = ByteData(14)
                ..setUint16(0, 0xc222, Endian.little)
                ..setUint32(6, (0x9207 << 16) | 0xd2c1, Endian.little)
                ..setUint32(10, 1, Endian.little);
              oldEvents.add(PtpPacket(8, stale.buffer.asUint8List()).encode());
              await expectLater(pending, throwsA(isA<TimeoutException>()));
              expect(fresh.connected, isFalse);
            } finally {
              await fresh.close();
            }
            // Both sessions sent exactly one press, never an automatic retry.
            expect(requests.length, 2);

          }
        }
        expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
        expect(requests.length, mode == 'staleSession' ? 2 : 1);
        expect(requests.first.sublist(18), [
          mode == 'shoot' ? 199 : ['s2Press', 's2Release'].contains(mode) ? 194 : 193,
          210,
          0,
          0,
          if (mode != 'oldVersion' && mode != 'unknownVersion') ...[1, 0, 0, 0],
        ]);
      } finally {
        await session.close();
        for (final socket in sockets) {
          socket.destroy();
        }
        await sub.cancel();
        await server.close();
      }
    });
  }
}
