import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import '../ble/sony_gatt.dart';
import 'sony_liveview.dart';
import '../../../net/socket_guard.dart';
import '../../../net/trace.dart';

/// Ephemeral credentials obtained over the already paired BLE connection.
/// Deliberately has no value-bearing diagnostic representation or persistence.
class SonySshCredentials {
  SonySshCredentials._(
    this.username,
    this.password,
    this.fingerprint,
    this._pin,
  );
  final String username;
  final String password;
  final String fingerprint;
  final Uint8List _pin;

  factory SonySshCredentials.parse(List<int> bytes) {
    if (bytes.length < 4 ||
        bytes.length > 256 ||
        bytes[0] != bytes.length - 1 ||
        bytes[1] != 0 ||
        bytes[2] != 0) {
      throw const FormatException('Invalid camera SSH information header');
    }
    if (bytes[3] != 2) throw StateError('Camera SSH is not enabled');
    var offset = 4;
    String field() {
      if (offset >= bytes.length) {
        throw const FormatException('Missing camera SSH field');
      }
      final size = bytes[offset++];
      if (size < 1 || size > 127 || offset + size > bytes.length) {
        throw const FormatException('Invalid camera SSH field length');
      }
      final data = bytes.sublist(offset, offset + size);
      offset += size;
      if (data.any((b) => b < 0x20 || b > 0x7e)) {
        throw const FormatException('Invalid camera SSH ASCII field');
      }
      return ascii.decode(data);
    }

    final username = field(), password = field(), fingerprint = field();
    if (offset != bytes.length) {
      throw const FormatException('Trailing camera SSH information');
    }
    final pin = _digest(fingerprint);
    if (pin == null) {
      throw const FormatException(
        'Camera SSH fingerprint must be a SHA256 digest',
      );
    }
    return SonySshCredentials._(username, password, fingerprint, pin);
  }

  // Sony libssh_module calls libssh2_hostkey_hash(type=3), returns 32 bytes,
  // and its Java caller uses Base64 NO_PADDING | NO_WRAP. dartssh2 4.x supplies
  // the same digest as UTF8 "SHA256:<base64>". Never substitute a learned pin.
  static Uint8List? _digest(String encoded) {
    if (!RegExp(r'^[A-Za-z0-9+/]{43}=?$').hasMatch(encoded)) return null;
    try {
      final value = base64.decode(base64.normalize(encoded));
      if (value.length != 32 ||
          base64.encode(value).replaceAll('=', '') !=
              encoded.replaceAll('=', '')) {
        return null;
      }
      return value;
    } on FormatException {
      return null;
    }
  }

  bool verifyFingerprint(Uint8List fingerprint) {
    String text;
    try {
      text = utf8.decode(fingerprint);
    } on FormatException {
      return false;
    }
    if (!text.startsWith('SHA256:')) return false;
    final candidate = _digest(text.substring(7));
    if (candidate == null) return false;
    var difference = 0;
    for (var i = 0; i < 32; i++) {
      difference |= candidate[i] ^ _pin[i];
    }
    return difference == 0;
  }

  @override
  String toString() => 'SonySshCredentials(redacted)';
}

/// Small injectable boundary; the production implementation delegates all SSH
/// protocol, cryptography, and host signature validation to dartssh2.
abstract class SonySshClient {
  Future<void> get authenticated;
  Future<void> get done;
  Future<SSHSocket> forward(int port);
  Future<void> close();
}

typedef SonySshConnector = Future<SonySshClient> Function(
  String host,
  SonySshCredentials credentials,
  Duration timeout,
);

class _DartSshClient implements SonySshClient {
  _DartSshClient(this.client);
  final SSHClient client;
  @override
  Future<void> get authenticated => client.authenticated;
  @override
  Future<void> get done => client.done;
  @override
  Future<SSHSocket> forward(int port) => client.forwardLocal('localhost', port);
  @override
  Future<void> close() async {
    final closing = client.close();
    client.socket.destroy();
    try {
      await closing;
    } catch (e, st) {
      traceSwallowed('sony_ssh#1', e, st);
      /* Transport is already destroyed. */
    }
  }
}

Future<SonySshClient> _connect(
  String host,
  SonySshCredentials credentials,
  Duration timeout,
) async {
  final socket = await SSHSocket.connect(host, 22, timeout: timeout);
  try {
    return _DartSshClient(
      SSHClient(
        socket,
        username: credentials.username,
        onPasswordRequest: () => credentials.password,
        onVerifyHostKey: (_, fingerprint) =>
            credentials.verifyFingerprint(fingerprint),
        handshakeTimeout: timeout,
        authTimeout: timeout,
      ),
    );
  } catch (e, st) {
    traceSwallowed('sony_ssh#2', e, st);
    socket.destroy();
    rethrow;
  }
}

/// Reads fresh CC17 credentials after pairing and exposes only loopback routes.
/// Closing the route, BLE disconnect, cancellation, or SSH failure releases all
/// listeners and active connections. Camera credentials never enter a profile.
Future<SonyTransportRoute> openSonySecureRoute(
  String host,
  SonyGatt gatt, {
  Duration timeout = const Duration(seconds: 15),
  SonySshConnector? connector,
  Future<void>? cancelled,
}) async {
  final address = InternetAddress.tryParse(host);
  if (address == null ||
      address.type != InternetAddressType.IPv4 ||
      address.isLoopback ||
      !(address.rawAddress[0] == 10 ||
          (address.rawAddress[0] == 172 &&
              address.rawAddress[1] >= 16 &&
              address.rawAddress[1] <= 31) ||
          (address.rawAddress[0] == 192 && address.rawAddress[1] == 168) ||
          (address.rawAddress[0] == 169 && address.rawAddress[1] == 254))) {
    throw ArgumentError('Camera SSH requires a local IPv4 address');
  }
  final owner = _SonySshRouteOwner(timeout);
  owner.ble = gatt.events.listen(
    (event) {
      if (event['type'] == 'disconnected') unawaited(owner.close());
    },
    onError: (Object _) {
      unawaited(owner.close());
    },
    onDone: () {
      unawaited(owner.close());
    },
  );
  if (cancelled != null) {
    unawaited(
      cancelled.then(
        (_) => owner.close(),
        onError: (Object _) => owner.close(),
      ),
    );
  }
  try {
    final data = await owner.guard(
      gatt.read('0000cc17-0000-1000-8000-00805f9b34fb'),
    );
    if (owner.closed) throw StateError('Camera SSH route cancelled');
    final credentials = SonySshCredentials.parse(data);
    final connecting = (connector ?? _connect)(host, credentials, timeout).then(
      (client) {
        if (owner.closed) {
          unawaited(client.close());
        } else {
          owner.client = client;
        }
        return client;
      },
    );
    final client = await owner.guard(connecting);
    unawaited(
      client.done.then(
        (_) => owner.close(),
        onError: (Object _) => owner.close(),
      ),
    );
    await owner.guard(client.authenticated);
    final ports = <int, int>{};
    for (final port in [8080, 15740, 60152]) {
      final server = await owner.guard(
        ServerSocket.bind(InternetAddress.loopbackIPv4, 0).then((server) {
          if (owner.closed) {
            unawaited(server.close());
          } else {
            owner.listeners.add(server);
          }
          return server;
        }),
      );
      ports[port] = server.port;
      server.listen(
        (socket) {
          unawaited(owner.bridge(socket, port));
        },
        onError: (Object _) {
          unawaited(owner.close());
        },
        onDone: () {
          if (!owner.closed) unawaited(owner.close());
        },
      );
    }
    if (owner.closed) throw StateError('Camera SSH route cancelled');
    return SonyTransportRoute(
      host: '127.0.0.1',
      ptpPort: ports[15740]!,
      forwardedPorts: Map.unmodifiable(ports),
      close: owner.close,
    );
  } catch (e, st) {
    traceSwallowed('sony_ssh#3', e, st);
    await owner.close();
    rethrow;
  }
}

class _SonySshRouteOwner {
  _SonySshRouteOwner(this.timeout);
  final Duration timeout;
  SonySshClient? client;
  StreamSubscription<Map<dynamic, dynamic>>? ble;
  final listeners = <ServerSocket>[];
  final sockets = <Socket>{};
  final channels = <SSHSocket>{};
  final _cancelled = Completer<void>();
  bool closed = false;
  Future<void>? _closing;

  Future<T> guard<T>(Future<T> future) => Future.any<T>([
    future,
    _cancelled.future.then<T>(
      (_) => throw StateError('Camera SSH route cancelled'),
    ),
  ]).timeout(timeout);

  Future<void> bridge(Socket socket, int port) async {
    guardSocket(socket, 'sony_ssh');
    if (closed) {
      socket.destroy();
      return;
    }
    if (sockets.length >= 16) {
      socket.destroy();
      return;
    }
    sockets.add(socket);
    SSHSocket? channel;
    try {
      final forwarding = await guard(
        client!.forward(port).then((channel) {
          if (closed) {
            channel.destroy();
          } else {
            channels.add(channel);
          }
          return channel;
        }),
      );
      channel = forwarding;
      await Future.wait([
        socket.cast<List<int>>().pipe(forwarding.sink),
        forwarding.stream.cast<List<int>>().pipe(socket),
      ], eagerError: true);
    } catch (e, st) {
      traceSwallowed('sony_ssh#4', e, st);
      if (!closed) await close();
    } finally {
      sockets.remove(socket);
      socket.destroy();
      if (channel != null) {
        channels.remove(channel);
        channel.destroy();
      }
    }
  }

  Future<void> close() {
    if (_closing != null) return _closing!;
    closed = true;
    if (!_cancelled.isCompleted) _cancelled.complete();
    return _closing = _dispose();
  }

  Future<void> _dispose() async {
    for (final socket in sockets) {
      socket.destroy();
    }
    for (final channel in channels) {
      channel.destroy();
    }
    sockets.clear();
    channels.clear();
    await Future.wait(
      listeners.map((server) async {
        await server.close();
      }),
    );
    listeners.clear();
    await ble?.cancel();
    ble = null;
    await client?.close();
    client = null;
  }
}
