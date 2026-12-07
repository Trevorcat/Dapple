import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/camera/vendors/sony/ble/sony_gatt.dart';
import 'package:dapple/camera/vendors/sony/ptp/sony_ssh.dart';

Uint8List credentials({int status = 2}) {
  final fields = [
    'camera',
    'secret',
    base64Encode(List<int>.generate(32, (i) => i)).replaceAll('=', ''),
  ];
  final bytes = <int>[0, 0, 0, status];
  for (final field in fields) {
    bytes.add(field.length);
    bytes.addAll(ascii.encode(field));
  }
  bytes[0] = bytes.length - 1;
  return Uint8List.fromList(bytes);
}

class Gatt extends SonyGatt {
  final eventsController = StreamController<Map<dynamic, dynamic>>.broadcast();
  @override
  Stream<Map<dynamic, dynamic>> get events => eventsController.stream;
  @override
  Future<Uint8List> read(String uuid) async {
    expect(uuid, '0000cc17-0000-1000-8000-00805f9b34fb');
    return credentials();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class Client implements SonySshClient {
  Client(this.destination, {bool authenticate = true}) {
    if (authenticate) authentication.complete();
  }
  final int destination;
  final closed = Completer<void>();
  final authentication = Completer<void>();
  final ports = <int>[];
  bool wasClosed = false;
  @override
  Future<void> get authenticated => authentication.future;
  @override
  Future<void> get done => closed.future;
  @override
  Future<SSHSocket> forward(int port) {
    ports.add(port);
    return SSHSocket.connect('127.0.0.1', destination);
  }

  @override
  Future<void> close() async {
    wasClosed = true;
    if (!closed.isCompleted) closed.complete();
  }
}

class BrokenChannel implements SSHSocket {
  BrokenChannel() {
    output.stream.listen((_) {});
  }
  final output = StreamController<List<int>>();
  @override
  Stream<Uint8List> get stream =>
      Stream.error(StateError('Remote channel failed'));
  @override
  StreamSink<List<int>> get sink => output.sink;
  @override
  Future<void> get done => Future.value();
  @override
  Future<void> close() async {
    destroy();
  }

  @override
  void destroy() {
    unawaited(output.close());
  }

  @override
  Future<void> flush() async {}
}

class BrokenClient extends Client {
  BrokenClient() : super(1);
  @override
  Future<SSHSocket> forward(int port) async => BrokenChannel();
}

void main() {
  test('CC17 parses bounded ASCII fields and never exposes credentials in diagnostics', () {
    final info = SonySshCredentials.parse(credentials());
    expect(info.username, 'camera');
    expect(info.password, 'secret');
    expect(info.toString(), isNot(contains('secret')));
    for (var length = 0; length < credentials().length; length++) {
      expect(
        () => SonySshCredentials.parse(credentials().sublist(0, length)),
        throwsFormatException,
      );
    }
    final extra = Uint8List.fromList([...credentials(), 0]);
    expect(() => SonySshCredentials.parse(extra), throwsFormatException);
    final nonAscii = credentials()..[5] = 255;
    expect(() => SonySshCredentials.parse(nonAscii), throwsFormatException);
    expect(
      () => SonySshCredentials.parse(credentials(status: 1)),
      throwsStateError,
    );
  });
  test('host key pin compares the complete BLE SHA256 digest and rejects malformed or mismatched pins', () {
    final info = SonySshCredentials.parse(credentials());
    final sha = 'SHA256:${info.fingerprint}';
    expect(
      info.verifyFingerprint(Uint8List.fromList(utf8.encode(sha))),
      isTrue,
    );
    expect(
      info.verifyFingerprint(Uint8List.fromList(utf8.encode('${sha}A'))),
      isFalse,
    );
    expect(
      info.verifyFingerprint(
        Uint8List.fromList(
          utf8.encode(
            'SHA256:${base64Encode(List.filled(32, 1)).replaceAll('=', '')}',
          ),
        ),
      ),
      isFalse,
    );
    expect(
      info.verifyFingerprint(Uint8List.fromList(List.filled(16, 0))),
      isFalse,
    );
  });
  test('all three loopback listeners forward bytes and release ports on route close', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final remotes = <Socket>[];
    final sub = server.listen((socket) {
      remotes.add(socket);
      socket.listen(socket.add);
    });
    final client = Client(server.port);
    final gatt = Gatt();
    final route = await openSonySecureRoute(
      '192.168.1.2',
      gatt,
      connector: (host, creds, timeout) async => client,
    );
    expect(route.host, '127.0.0.1');
    expect(route.forwardedPorts.keys.toSet(), {8080, 15740, 60152});
    expect(route.ptpPort, route.forwardedPorts[15740]);
    try {
      for (final port in route.forwardedPorts.values) {
        final socket = await Socket.connect(route.host, port);
        final received = socket.first;
        socket.add([1, 2, 3, 4]);
        await socket.flush();
        expect(await received.timeout(const Duration(seconds: 2)), [
          1,
          2,
          3,
          4,
        ]);
        socket.destroy();
      }
      expect(client.ports.toSet(), {8080, 15740, 60152});
      await route.close();
      await route.close();
      expect(client.wasClosed, isTrue);
      for (final port in route.forwardedPorts.values) {
        await expectLater(
          Socket.connect(route.host, port),
          throwsA(isA<SocketException>()),
        );
      }
    } finally {
      await route.close();
      for (final socket in remotes) {
        socket.destroy();
      }
      await sub.cancel();
      await server.close();
      await gatt.eventsController.close();
    }
  });
  test('BLE disconnect cancels an in-flight connector and closes a late SSH client', () async {
    final gatt = Gatt();
    final pending = Completer<SonySshClient>();
    final client = Client(1);
    final opening = openSonySecureRoute(
      '192.168.1.2',
      gatt,
      connector: (host, creds, timeout) => pending.future,
    );
    final expectation = expectLater(opening, throwsStateError);
    await Future<void>.delayed(Duration.zero);
    gatt.eventsController.add({'type': 'disconnected', 'reason': 'cancelled'});
    await expectation;
    pending.complete(client);
    await Future<void>.delayed(Duration.zero);
    expect(client.wasClosed, isTrue);
    await gatt.eventsController.close();
  });
  test(
    'authentication deadline closes SSH without exposing local listeners',
    () async {
      final gatt = Gatt();
      final client = Client(1, authenticate: false);
      await expectLater(
        openSonySecureRoute(
          '192.168.1.2',
          gatt,
          timeout: const Duration(milliseconds: 30),
          connector: (host, creds, timeout) async => client,
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(client.wasClosed, isTrue);
      expect(client.ports, isEmpty);
      await gatt.eventsController.close();
    },
  );
  test('SSH termination and explicit cancellation release listeners', () async {
    for (final terminateSsh in [true, false]) {
      final gatt = Gatt();
      final client = Client(1);
      final cancelled = Completer<void>();
      final route = await openSonySecureRoute(
        '192.168.1.2',
        gatt,
        cancelled: cancelled.future,
        connector: (host, creds, timeout) async => client,
      );
      if (terminateSsh) {
        await client.close();
      } else {
        cancelled.complete();
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      for (final port in route.forwardedPorts.values) {
        await expectLater(
          Socket.connect(route.host, port),
          throwsA(isA<SocketException>()),
        );
      }
      expect(client.wasClosed, isTrue);
      await route.close();
      await gatt.eventsController.close();
    }
  });
  test('a forwarding stream error closes the whole route without waiting for the other direction', () async {
    final gatt = Gatt();
    final client = BrokenClient();
    final route = await openSonySecureRoute(
      '192.168.1.2',
      gatt,
      connector: (host, creds, timeout) async => client,
    );
    final socket = await Socket.connect(route.host, route.ptpPort);
    socket.listen((_) {}, onError: (Object _) {});
    try {
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(client.wasClosed, isTrue);
    } finally {
      socket.destroy();
      await route.close();
      await gatt.eventsController.close();
    }
  });
}
