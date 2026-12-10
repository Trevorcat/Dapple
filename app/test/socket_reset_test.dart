import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dapple/camera/net/socket_guard.dart';
import 'package:dapple/camera/ptpip/ptpip_transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// Makes [socket] close with an RST (not a FIN) on every OS: SO_LINGER with a
/// zero timeout, then destroy. This is what a camera that loses power or a
/// Wi-Fi link that drops does to our next write.
void resetOnClose(Socket socket) {
  final linger = Platform.isLinux || Platform.isAndroid
      ? RawSocketOption(1, 13, Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0]))
      : Platform.isWindows
      ? RawSocketOption(0xffff, 0x80, Uint8List.fromList([1, 0, 0, 0]))
      : RawSocketOption(0xffff, 0x80, Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0]));
  socket.setRawOption(linger);
  socket.destroy();
}

Future<List<Object>> uncaughtDuring(Future<void> Function() body) async {
  final errors = <Object>[];
  final done = Completer<void>();
  runZonedGuarded(() async {
    try {
      await body();
    } finally {
      // Let any late socket error reach the zone before we count.
      await Future<void>.delayed(const Duration(milliseconds: 150));
      done.complete();
    }
  }, (e, _) => errors.add(e));
  await done.future;
  return errors;
}

void main() {
  Future<(ServerSocket, Future<Socket>)> resetServer() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    server.listen((s) {
      accepted.complete(s);
      // Reset only once the client has written: a reset that lands before the
      // client's connect completes fails Socket.connect itself on Linux (a bare
      // OSError), which is a different case from the one under test.
      var reset = false;
      s.listen((_) {
        if (reset) return;
        reset = true;
        resetOnClose(s);
      }, onError: (_) {});
    });
    return (server, accepted.future);
  }

  test('a write to a peer that reset is not an uncaught error (PTP reader)', () async {
    final (server, _) = await resetServer();
    final errors = await uncaughtDuring(() async {
      final socket = await Socket.connect(server.address, server.port);
      final reader = PtpByteReader(socket);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      for (var i = 0; i < 5; i++) {
        try {
          socket.add(PtpPacket(6, Uint8List(64)).encode());
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await expectLater(reader.packet(), throwsA(anything));
      await reader.close();
      socket.destroy();
    });
    await server.close();
    expect(errors, isEmpty);
  });

  test('guardSocket records the reset instead of throwing it into the zone', () async {
    final (server, _) = await resetServer();
    final errors = await uncaughtDuring(() async {
      final socket = guardSocket(await Socket.connect(server.address, server.port));
      socket.listen((_) {}, onError: (_) {});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      for (var i = 0; i < 5; i++) {
        try {
          socket.add(Uint8List(1024));
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      socket.destroy();
    });
    await server.close();
    expect(errors, isEmpty);
  });
}
