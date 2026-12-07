import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/camera/net/ssdp.dart';
import 'package:flutter/services.dart';
import 'package:dapple/camera/sony/ptp/sony_liveview.dart';
import 'package:dapple/camera/receiver/local_ftp_backend.dart';

void main() {
  test(
    'normal stop and property parse failure close an opened PTP session',
    () async {
      for (final malformed in [false, true]) {
        final camera = await LoopbackCamera.open(
          stall: !malformed,
          propertyLiveview: malformed,
        );
        if (malformed) camera.propertiesOverride = [1];
        final view = SonyLiveView(secureTransport: camera.route);
        try {
          if (malformed) {
            await expectLater(
              view.start(camera.description),
              throwsFormatException,
            );
          } else {
            await view.start(camera.description);
            await view.stop();
          }
          expect(camera.operations.where((op) => op == 0x1003).length, 1);
        } finally {
          await view.dispose();
          await camera.close();
        }
      }
    },
  );
  test(
    'close cancels an active read immediately without concurrent CloseSession',
    () async {
      final camera = await LoopbackCamera.open()
        ..stalledOperation = 0x9999;
      final session = SonyPtpSession();
      try {
        await session.connect('127.0.0.1', port: camera.ptp.port);
        final pending = expectLater(
          session.operation(0x9999, []),
          throwsFormatException,
        );
        await Future<void>.delayed(Duration.zero);
        await session.close().timeout(const Duration(seconds: 1));
        await pending;
        expect(camera.operations, isNot(contains(0x1003)));
      } finally {
        await session.close();
        await camera.close();
      }
    },
  );
  test('graceful close is bounded and a closed session cannot reopen leaked sockets', () async {
    final camera = await LoopbackCamera.open()
      ..stalledOperation = 0x1003;
    final session = SonyPtpSession();
    try {
      await session.connect('127.0.0.1', port: camera.ptp.port);
      await session.close().timeout(const Duration(seconds: 2));
      expect(camera.operations.where((op) => op == 0x1003).length, 1);
      await expectLater(
        session.connect('127.0.0.1', port: camera.ptp.port),
        throwsStateError,
      );
      expect(camera.guids.length, 1);
    } finally {
      await session.close();
      await camera.close();
    }
  });
  test(
    'an old start failure cannot close the replacement control session',
    () async {
      final camera = await LoopbackCamera.open(stall: true);
      final firstRoute = Completer<SonyTransportRoute>();
      final routeStarted = Completer<void>();
      var calls = 0;
      final view = SonyLiveView(
        secureTransport: (host) {
          if (calls++ == 0) {
            routeStarted.complete();
            return firstRoute.future;
          }
          return camera.route(host);
        },
      );
      try {
        final old = expectLater(
          view.start(camera.description),
          throwsStateError,
        );
        await routeStarted.future;
        await view.stop();
        await view.start(camera.description);
        firstRoute.complete(await camera.route('127.0.0.1'));
        await old;
        expect(camera.operations, isNot(contains(0x1003)));
        await view.stop();
        expect(camera.operations.where((op) => op == 0x1003).length, 1);
      } finally {
        await view.dispose();
        await camera.close();
      }
    },
  );
  test('pairing-required connections reuse the securely stored initiator across view instances', () async {
    final previousHttpOverride = HttpOverrides.current;
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = previousHttpOverride;
    final secrets = <String, String>{};
    var writes = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('dapple/sony'), (
          call,
        ) async {
          final args = call.arguments as Map;
          if (call.method == 'readSecret') return secrets[args['key']];
          if (call.method == 'writeSecret') {
            writes++;
            secrets[args['key'] as String] = args['value'] as String;
            return null;
          }
          return null;
        });
    final camera = await LoopbackCamera.open(
      propertyLiveview: true,
      pairingNecessary: true,
    );
    try {
      for (var i = 0; i < 2; i++) {
        final view = SonyLiveView(secureTransport: camera.route);
        final frame = view.frames.first;
        await view.start(camera.description);
        await frame;
        await view.dispose();
      }
      expect(camera.guids.length, 2);
      expect(camera.guids[0], camera.guids[1]);
      expect(writes, 1);
    } finally {
      await camera.close();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('dapple/sony'), null);
    }
  });
  test('live view obtains the advertised URL from Sony property D278 after PTP initialization', () async {
    final camera = await LoopbackCamera.open(propertyLiveview: true);
    final view = SonyLiveView(secureTransport: camera.route);
    final frame = view.frames.first;
    try {
      await view.start(camera.description);
      expect(await frame, [1, 2, 3]);
      expect(camera.propertiesRequested, isTrue);
    } finally {
      await view.dispose();
      await camera.close();
    }
  });
  test(
    'concurrent same-name FTP uploads preserve every completed photo',
    () async {
      final root = await Directory.systemTemp.createTemp('sony-duplicates');
      final ftp = LocalFtpBackend(root: root);
      await ftp.start(port: 0, user: 'u', pass: 'p');
      final port = (await ftp.status()).port;
      final ready = Completer<void>();
      var arrivals = 0;
      Future<void> upload(int value) async {
        final control = await Socket.connect('127.0.0.1', port);
        final replies = StreamIterator(
          control
              .cast<List<int>>()
              .transform(utf8.decoder)
              .transform(const LineSplitter()),
        );
        Future<String> next() async {
          await replies.moveNext();
          return replies.current;
        }

        Future<String> command(String text) async {
          control.write('$text\r\n');
          return next();
        }

        try {
          await next();
          await command('USER u');
          await command('PASS p');
          final epsv = await command('EPSV');
          final data = await Socket.connect(
            '127.0.0.1',
            int.parse(RegExp(r'\|\|\|(\d+)\|').firstMatch(epsv)!.group(1)!),
          );
          await command('STOR DSC.JPG');
          if (++arrivals == 4) ready.complete();
          await ready.future;
          data.add(List.filled(10000, value));
          await data.flush();
          await data.close();
          expect(await next(), startsWith('226'));
        } finally {
          control.destroy();
          await replies.cancel();
        }
      }

      try {
        await Future.wait(List.generate(4, upload));
        final files = await ftp.listInbox();
        expect(files.length, 4);
        final contents = await Future.wait(
          files.map((f) => File(f.path!).readAsBytes()),
        );
        expect(contents.map((b) => b.first).toSet(), {0, 1, 2, 3});
      } finally {
        await ftp.stop();
        await root.delete(recursive: true);
      }
    },
  );
  test('unicast SSDP all-search validates camera DD before choosing a candidate', () async {
    final camera = await LoopbackCamera.open();
    final udp = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    String? search;
    String? source;
    final sub = udp.listen((event) {
      if (event != RawSocketEvent.read) return;
      final d = udp.receive();
      if (d == null) return;
      search = utf8.decode(d.data);
      source = d.address.address;
      udp.send(
        utf8.encode(
          'HTTP/1.1 200 OK\r\nLOCATION: http://127.0.0.1:${camera.http.port}/not-a-camera\r\n\r\n',
        ),
        d.address,
        d.port,
      );
      udp.send(
        utf8.encode(
          'HTTP/1.1 200 OK\r\nLOCATION: ${camera.description}\r\n\r\n',
        ),
        d.address,
        d.port,
      );
    });
    try {
      expect(
        await SsdpDiscovery(
          port: udp.port,
          allowLoopback: true,
          validate: SonyDescription.check,
        ).locate(cameraHost: '127.0.0.1', sourceAddress: '127.0.0.1'),
        camera.description,
      );
      expect(search, contains('ST: ssdp:all'));
      expect(search, contains('HOST: 239.255.255.250:1900\r\n'));
      expect(source, '127.0.0.1');
    } finally {
      await sub.cancel();
      udp.close();
      await camera.close();
    }
  });
  test(
    'discovery reports HTTP 503 without disclosing its location',
    () => checkDiscoveryFailure(
      status: 503,
      diagnostic: 'stage=description_http status=503',
    ),
  );
  test(
    'discovery reports invalid XML schema without disclosing its contents',
    () => checkDiscoveryFailure(
      diagnostic: 'stage=description_parse error=FormatException reason=missing_digital_imaging',
    ),
  );
  test(
    'discovery bounds the HTTP description body at 1 MiB',
    () => checkDiscoveryFailure(
      large: true,
      diagnostic: 'stage=description_body error=FormatException reason=description_limit',
    ),
  );
  test(
    'discovery rejects a foreign LOCATION before opening HTTP',
    () => checkDiscoveryFailure(
      location: 'http://203.0.113.2/dd?password=secret-credential',
      diagnostic: 'stage=location result=rejected',
    ),
  );
  test(
    'discovery rejects credentials in LOCATION before opening HTTP',
    () => checkDiscoveryFailure(
      location: 'http://u:secret-credential@127.0.0.1/dd',
      diagnostic: 'stage=location result=rejected',
    ),
  );
  test(
    'trickled description bytes cannot reset the overall HTTP deadline',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((r) async {
        try {
          for (var i = 0; i < 12; i++) {
            r.response.write(' ');
            await r.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          await r.response.close();
        } catch (_) {}
      });
      final view = SonyLiveView(timeout: const Duration(milliseconds: 80));
      try {
        await expectLater(
          view.start(Uri.parse('http://127.0.0.1:${server.port}/dd')),
          throwsA(isA<TimeoutException>()),
        );
      } finally {
        await view.dispose();
        await server.close(force: true);
      }
    },
  );
  test(
    'PTP serializes operation ownership instead of racing socket readers',
    () async {
      final camera = await LoopbackCamera.open();
      final session = SonyPtpSession();
      try {
        await session.connect('127.0.0.1', port: camera.ptp.port);
        final first = session.operation(0x1001, []);
        await expectLater(session.operation(0x1001, []), throwsStateError);
        await first;
      } finally {
        await session.close();
        await camera.close();
      }
    },
  );
  test('XML rejects duplicate security flags and malformed structure', () {
    expect(
      () => SonyDescription.validateDid(
        '<root><X_SSH_Support>Disable</X_SSH_Support><X_SSH_Support>Enable</X_SSH_Support></root>',
      ),
      throwsFormatException,
    );
    expect(
      () => SonyDescription.validateDid(
        '<root><X_SSH_Support>Disable</X_SSH_Support></bad>',
      ),
      throwsFormatException,
    );
  });
  test('PTP rejects a mismatched response transaction and propagates command closure', () async {
    final camera = await LoopbackCamera.open(wrongTransaction: true);
    final session = SonyPtpSession();
    try {
      await expectLater(
        session.connect('127.0.0.1', port: camera.ptp.port),
        throwsStateError,
      );
    } finally {
      await session.close();
      await camera.close();
    }
    final healthy = await LoopbackCamera.open();
    final connected = SonyPtpSession();
    await connected.connect('127.0.0.1', port: healthy.ptp.port);
    final closed = connected.disconnected.first;
    healthy.command!.destroy();
    await closed.timeout(const Duration(seconds: 1));
    await connected.close();
    await healthy.close();
  });
  test('clean live HTTP EOF is reported to frame subscribers', () async {
    final camera = await LoopbackCamera.open();
    final view = SonyLiveView(secureTransport: camera.route);
    final terminal = Completer<Object>();
    final sub = view.frames.listen(
      (_) {},
      onError: (Object e) {
        if (!terminal.isCompleted) terminal.complete(e);
      },
    );
    try {
      await view.start(camera.description);
      expect(
        await terminal.future.timeout(const Duration(milliseconds: 500)),
        isA<StateError>(),
      );
    } finally {
      await view.dispose();
      await sub.cancel();
      await camera.close();
    }
  });
  test('live HTTP headers without a frame hit the read deadline', () async {
    final camera = await LoopbackCamera.open(stall: true);
    final view = SonyLiveView(
      timeout: const Duration(milliseconds: 100),
      secureTransport: camera.route,
    );
    final terminal = Completer<Object>();
    final sub = view.frames.listen(
      (_) {},
      onError: (Object e) {
        if (!terminal.isCompleted) terminal.complete(e);
      },
    );
    try {
      await view.start(camera.description);
      expect(
        await terminal.future.timeout(const Duration(seconds: 1)),
        isA<TimeoutException>(),
      );
    } finally {
      await view.dispose();
      await sub.cancel();
      await camera.close();
    }
  });
  test(
    'reader errors stay terminal even with buffered or subsequent bytes',
    () async {
      final bus = StreamController<List<int>>(sync: true);
      final reader = SonyByteReader(bus.stream);
      bus.add([1, 2]);
      bus.addError(const FormatException('bad'));
      bus.add([3, 4]);
      await expectLater(reader.read(1), throwsFormatException);
      await reader.close();
      await bus.close();
    },
  );
  test('XML rejects declarations and decodes secure flags without comment spoofing', () {
    expect(
      () => SonyDescription.validateDid(
        '<!DOCTYPE x [<!ENTITY s "Disable">]><X_SSH_Support>&s;</X_SSH_Support>',
      ),
      throwsFormatException,
    );
    expect(
      () => SonyDescription.validateDid(
        '<!-- <X_SSH_Support>Disable</X_SSH_Support> --><X_SSH_Support>&#69;nable</X_SSH_Support>',
      ),
      throwsUnsupportedError,
    );
  });
  test(
    'FTP stop awaits partial cleanup and invalid reauth resets passive session',
    () async {
      final root = await Directory.systemTemp.createTemp('sony-stop');
      final ftp = LocalFtpBackend(
        root: root,
        timeout: const Duration(seconds: 1),
      );
      final events = [];
      final eventSub = ftp.events.listen(events.add);
      await ftp.start(port: 0, user: 'u', pass: 'p');
      final control = await Socket.connect(
        '127.0.0.1',
        (await ftp.status()).port,
      );
      final replies = StreamIterator(
        control
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter()),
      );
      Future<String> next() async {
        await replies.moveNext();
        return replies.current;
      }

      Future<String> command(String s) async {
        control.write('$s\r\n');
        return next();
      }

      await next();
      await command('USER u');
      await command('PASS p');
      final epsv = await command('EPSV');
      final data = await Socket.connect(
        '127.0.0.1',
        int.parse(RegExp(r'\|\|\|(\d+)\|').firstMatch(epsv)!.group(1)!),
      );
      expect(await command('USER other'), startsWith('331'));
      expect((await ftp.status()).authenticated, 0);
      await command('USER u');
      await command('PASS p');
      expect(await command('STOR reauth.JPG'), startsWith('425'));
      data.destroy();
      final second = await command('PASV');
      final values = RegExp(r'\(([^)]+)\)')
          .firstMatch(second)!
          .group(1)!
          .split(',')
          .map(int.parse)
          .toList();
      final upload = await Socket.connect(
        '127.0.0.1',
        values[4] * 256 + values[5],
      );
      expect(await command('STOR interrupted.JPG'), startsWith('150'));
      upload.add([1, 2, 3]);
      await upload.flush();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await ftp.stop();
      expect(await root.list().toList(), isEmpty);
      expect(events.where((e) => e.type == 'clientDisconnected').length, 2);
      upload.destroy();
      control.destroy();
      await replies.cancel();
      await eventSub.cancel();
      await root.delete(recursive: true);
    },
  );
  test(
    'slow FTP line cannot bypass command deadline with one-byte chunks',
    () async {
      final root = await Directory.systemTemp.createTemp('sony-slow');
      final ftp = LocalFtpBackend(
        root: root,
        timeout: const Duration(milliseconds: 80),
      );
      await ftp.start(port: 0, user: 'u', pass: 'p');
      final socket = await Socket.connect(
        '127.0.0.1',
        (await ftp.status()).port,
      );
      bool ended = false;
      socket.listen(
        (_) {},
        onDone: () {
          ended = true;
        },
        onError: (Object _) {
          ended = true;
        },
      );
      for (var i = 0; i < 8 && !ended; i++) {
        try {
          socket.write('A');
          await socket.flush();
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect((await ftp.status()).clients, 0);
      socket.destroy();
      await ftp.stop();
      await root.delete(recursive: true);
    },
  );
}

/// Each negative probe has one LOCATION, independently acknowledged by HTTP.
/// Re-announce until the fake camera sees that request: UDP delivery is not an
/// assumption of the HTTP/XML/security tests, and URI dedup keeps one probe.
Future<void> checkDiscoveryFailure({
  required String diagnostic,
  int status = 200,
  bool large = false,
  String? location,
}) async {
  final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final udp = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  final diagnostics = <String>[];
  Timer? repeats;
  var requests = 0;
  http.listen((request) async {
    requests++;
    repeats?.cancel();
    request.response.statusCode = status;
    if (status == 200) {
      if (large) {
        request.response.add(List.filled(1024 * 1024 + 1, 32));
      } else {
        request.response.write(
          '<root><password>secret-credential</password></root>',
        );
      }
    }
    await request.response.close();
  });
  final advertised =
      location ??
      'http://127.0.0.1:${http.port}/description?password=secret-credential';
  final response = utf8.encode(
    'HTTP/1.1 200 OK\r\nLOCATION: $advertised\r\n\r\n',
  );
  final sub = udp.listen((event) {
    if (event != RawSocketEvent.read) return;
    final packet = udp.receive();
    if (packet == null) return;
    void announce() {
      udp.send(response, packet.address, packet.port);
    }

    announce();
    repeats?.cancel();
    repeats = Timer.periodic(
      const Duration(milliseconds: 50),
      (_) => announce(),
    );
  });
  try {
    await expectLater(
      SsdpDiscovery(
        allowLoopback: true,
        retries: 0,
        port: udp.port,
        timeout: const Duration(seconds: 2),
        validate: SonyDescription.check,
        trace: (stage, [detail = '']) => diagnostics.add(
          'SonyDiscovery stage=$stage${detail.isEmpty ? '' : ' $detail'}',
        ),
      ).locate(cameraHost: '127.0.0.1', sourceAddress: '127.0.0.1'),
      throwsA(isA<TimeoutException>()),
    );
    final log = diagnostics.join('\n');
    expect(requests, location == null ? 1 : 0, reason: log);
    expect(log, contains(diagnostic));
    expect(log, isNot(contains('secret-credential')));
    expect(log, isNot(contains('?password=')));
    expect(log, isNot(contains('http://u:')));
    expect(log, isNot(contains('<root>')));
  } finally {
    repeats?.cancel();
    await sub.cancel();
    udp.close();
    await http.close(force: true);
  }
}

class LoopbackCamera {
  LoopbackCamera(
    this.http,
    this.ptp,
    this.stall,
    this.wrongTransaction,
    this.propertyLiveview,
    this.pairingNecessary,
  );
  final HttpServer http;
  final ServerSocket ptp;
  final bool stall, wrongTransaction;
  final bool propertyLiveview;
  final bool pairingNecessary;
  final List<List<int>> guids = [];
  bool propertiesRequested = false;
  List<int>? propertiesOverride;
  int? stalledOperation;
  final operations = <int>[];
  Socket? command;
  final sockets = <Socket>{};
  Uri get description => Uri.parse('http://127.0.0.1:${http.port}/dd');
  Future<SonyTransportRoute> route(String _) async => SonyTransportRoute(
    host: '127.0.0.1',
    ptpPort: ptp.port,
    forwardedPorts: {http.port: http.port},
    close: () async {},
  );
  static Future<LoopbackCamera> open({
    bool stall = false,
    bool wrongTransaction = false,
    bool propertyLiveview = false,
    bool pairingNecessary = false,
  }) async {
    final c = LoopbackCamera(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      stall,
      wrongTransaction,
      propertyLiveview,
      pairingNecessary,
    );
    c.http.listen((r) async {
      if (r.uri.path == '/dd') {
        r.response.write(
          '<root>${propertyLiveview ? '' : '<X_ScalarWebAPI_LiveView_URL>http://127.0.0.1:${c.http.port}/live</X_ScalarWebAPI_LiveView_URL>'}<service><serviceType>urn:schemas-sony-com:service:DigitalImaging:1</serviceType><SCPDURL>/did</SCPDURL></service></root>',
        );
      }
      if (r.uri.path == '/did') {
        r.response.write(
          '<did><X_SSH_Support>Enable</X_SSH_Support>${pairingNecessary ? '<X_PTP_PairingNecessity>Necessary</X_PTP_PairingNecessity>' : ''}</did>',
        );
      }
      if (r.uri.path == '/live' && stall) {
        await r.response.flush();
        return;
      }
      if (r.uri.path == '/live' && propertyLiveview) {
        final header = ByteData(16)
          ..setUint32(0, 16, Endian.little)
          ..setUint32(4, 3, Endian.little);
        r.response.add([...header.buffer.asUint8List(), 1, 2, 3]);
      }
      await r.response.close();
    });
    c.ptp.listen((s) {
      c.sockets.add(s);
      unawaited(c.peer(s));
    });
    return c;
  }

  Future<void> peer(Socket s) async {
    final reader = SonyByteReader(s);
    try {
      final init = await reader.packet();
      if (init.type == 3) {
        s.add(SonyPtpPacket(4, Uint8List(0)).encode());
        while (true) {
          final p = await reader.packet();
          if (p.type == 13) s.add(SonyPtpPacket(14, Uint8List(0)).encode());
        }
      }
      if (init.type != 1) throw StateError('Unexpected init packet');
      guids.add(init.payload.sublist(0, 16));
      command = s;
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
        final d = ByteData.sublistView(p.payload);
        final op = d.getUint16(4, Endian.little),
            tx = d.getUint32(6, Endian.little);
        operations.add(op);
        if (op == stalledOperation) continue;
        if (op == 0x1001 || op == 0x9202 || op == 0x9209) {
          List<int> bytes;
          if (op == 0x9209) {
            propertiesRequested = true;
            expect(d.getUint32(10, Endian.little), 0);
            final url = 'http://127.0.0.1:${http.port}/live';
            bytes = [
              1,
              0,
              0,
              0,
              0,
              0,
              0,
              0,
              0x78,
              0xd2,
              0xff,
              0xff,
              0,
              1,
              0,
              url.codeUnits.length + 1,
              for (final c in url.codeUnits) ...[c & 255, c >> 8],
              0,
              0,
              0,
            ];
            bytes = propertiesOverride ?? bytes;
          } else {
            bytes = op == 0x1001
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
                : propertyLiveview
                ? [100, 0, 1, 0, 0, 0, 0x78, 0xd2, 0, 0, 0, 0]
                : [100, 0, 0, 0, 0, 0, 0, 0, 0, 0];
          }
          final start = ByteData(12)
            ..setUint32(0, tx, Endian.little)
            ..setUint64(4, bytes.length, Endian.little);
          s.add(SonyPtpPacket(9, start.buffer.asUint8List()).encode());
          final end = ByteData(4)..setUint32(0, tx, Endian.little);
          s.add(
            SonyPtpPacket(
              12,
              Uint8List.fromList([...end.buffer.asUint8List(), ...bytes]),
            ).encode(),
          );
        }
        final result = ByteData(6)
          ..setUint16(0, 0x2001, Endian.little)
          ..setUint32(2, wrongTransaction ? tx + 1 : tx, Endian.little);
        s.add(SonyPtpPacket(7, result.buffer.asUint8List()).encode());
      }
    } catch (_) {
    } finally {
      await reader.close();
      s.destroy();
      sockets.remove(s);
    }
  }

  Future<void> close() async {
    for (final s in sockets.toList()) {
      s.destroy();
    }
    await http.close(force: true);
    await ptp.close();
  }
}
