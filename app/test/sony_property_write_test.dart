import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dapple/camera/sony/ptp/sony_control.dart';
import 'package:dapple/camera/sony/ptp/sony_liveview.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('SDIO_SetExtDevicePropValue (0x9205) encoding', () {
    test('uint32 shutter value: request, data start and data end', () {
      // ShutterSpeed (0xD20D) = 1/250 = 0x000100FA, version 3.10 flag set.
      final write = SonyPropertyWrite(0xd20d, 6, 0x000100fa, flag: 1);
      expect(write.opcode, 0x9205);
      expect(write.parameters, [0xd20d, 1]);
      expect(write.data, [0xfa, 0x00, 0x01, 0x00]);
      final packets = SonyPtpDecode.controlPackets(write, 0x12345678);
      expect(packets, [
        Uint8List.fromList([
          0x1a, 0, 0, 0, 6, 0, 0, 0, // length 26, command request
          2, 0, 0, 0, // data phase: data out
          0x05, 0x92, // opcode 0x9205
          0x78, 0x56, 0x34, 0x12, // transaction
          0x0d, 0xd2, 0, 0, // property code
          1, 0, 0, 0, // option flag
        ]),
        Uint8List.fromList([
          0x14, 0, 0, 0, 9, 0, 0, 0, // length 20, start data
          0x78, 0x56, 0x34, 0x12,
          4, 0, 0, 0, 0, 0, 0, 0, // total data length
        ]),
        Uint8List.fromList([
          0x10, 0, 0, 0, 12, 0, 0, 0, // length 16, end data
          0x78, 0x56, 0x34, 0x12,
          0xfa, 0x00, 0x01, 0x00,
        ]),
      ]);
    });

    test('value width follows the property type and signedness', () {
      expect(SonyPropertyWrite(0x5007, 4, 280).data, [0x18, 0x01]); // uint16
      expect(SonyPropertyWrite(0x5010, 3, -300 & 0xffff).data, [0xd4, 0xfe]);
      expect(SonyPropertyWrite(0x500a, 2, 0x04).data, [0x04]); // uint8
      expect(SonyPropertyWrite(0xd21e, 6, 0xffffff).data, [0xff, 0xff, 0xff, 0]);
      expect(SonyPropertyWrite(0x5007, 4, 280).parameters, [0x5007]);
      expect(() => SonyPropertyWrite(1, 0xffff, 0), throwsArgumentError);
      expect(() => SonyPropertyWrite(1, 4, 0, flag: 2), throwsArgumentError);
    });

    test('record button and touch cancel use the control command', () {
      expect(SonyControlCommand.recordDown().parameters, [53960]);
      expect(SonyControlCommand.recordDown().data, [2, 0]);
      expect(SonyControlCommand.recordUp().data, [1, 0]);
      expect(SonyControlCommand.cancelTouch().parameters, [53989]);
    });
  });

  group('over a fake camera', () {
    for (final mode in ['ok', 'refused', 'oldVersion']) {
      test('writeProperty $mode', () async {
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final sockets = <Socket>[];
        final requests = <Uint8List>[];
        final dataStart = <Uint8List>[], dataEnd = <Uint8List>[];
        void send(Socket s, int type, List<int> bytes) =>
            s.add(SonyPtpPacket(type, Uint8List.fromList(bytes)).encode());
        final sub = server.listen((socket) async {
          sockets.add(socket);
          final reader = SonyByteReader(socket);
          try {
            final init = await reader.packet();
            if (init.type == 3) {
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
              if (op == 0x1001 || op == 0x9202) {
                final bytes = op == 0x1001
                    ? [100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 22, 146]
                    : List<int>.filled(10, 0);
                final start = ByteData(12)
                  ..setUint32(0, tx, Endian.little)
                  ..setUint64(4, bytes.length, Endian.little);
                send(socket, 9, start.buffer.asUint8List());
                final end = ByteData(4)..setUint32(0, tx, Endian.little);
                send(socket, 12, [...end.buffer.asUint8List(), ...bytes]);
              }
              if (op == 0x9205) {
                requests.add(p.payload);
                dataStart.add((await reader.packet()).payload);
                dataEnd.add((await reader.packet()).payload);
              }
              final response = ByteData(op == 0x9216 ? 10 : 6)
                ..setUint16(
                  0,
                  op == 0x9205 && mode == 'refused' ? 0x2002 : 0x2001,
                  Endian.little,
                )
                ..setUint32(2, tx, Endian.little);
              if (op == 0x9216) {
                response.setUint32(6, mode == 'oldVersion' ? 309 : 310, Endian.little);
              }
              send(socket, 7, response.buffer.asUint8List());
            }
          } on Exception {
            socket.destroy();
          }
        });
        final session = SonyPtpSession();
        try {
          await session.connect('127.0.0.1', port: server.port);
          final write = SonyPropertyWrite(0xd21e, 6, 800);
          if (mode == 'refused') {
            await expectLater(
              session.writeProperty(write),
              throwsA(isA<SonyControlRejected>()),
            );
            // A refusal changes nothing: the session stays usable.
            expect(session.connected, isTrue);
          } else {
            await session.writeProperty(write);
          }
          final req = ByteData.sublistView(requests.single);
          expect(req.getUint32(0, Endian.little), 2); // data out
          expect(req.getUint16(4, Endian.little), 0x9205);
          expect(req.getUint32(10, Endian.little), 0xd21e);
          // The option flag appears only for vendor version 3.10 and later.
          expect(requests.single.length, mode == 'oldVersion' ? 14 : 18);
          expect(ByteData.sublistView(dataStart.single).getUint64(4, Endian.little), 4);
          expect(dataEnd.single.sublist(4), [0x20, 0x03, 0, 0]);
        } finally {
          await session.close();
          for (final s in sockets) {
            s.destroy();
          }
          await sub.cancel();
          await server.close();
        }
      });
    }
  });
}
