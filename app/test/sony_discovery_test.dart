import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dapple/camera/net/ssdp.dart';
import 'package:dapple/camera/vendors/sony/sony_description.dart';
import 'package:flutter_test/flutter_test.dart';

String cameraXml([String udn = 'uuid:paired']) =>
    '<root><UDN>$udn</UDN><service>'
    '<serviceType>urn:schemas-sony-com:service:DigitalImaging:1</serviceType>'
    '<SCPDURL>/did</SCPDURL></service></root>';

class FakeSsdpSocket implements SsdpSocket {
  final bus = StreamController<Datagram>();
  final sends = <String>[];
  void Function()? onSend;
  bool closed = false;
  @override
  Stream<Datagram> get datagrams => bus.stream;
  @override
  int send(List<int> bytes, InternetAddress host, int port) {
    sends.add('${host.address}:$port ${utf8.decode(bytes)}');
    onSend?.call();
    return bytes.length;
  }

  void reply({String host = '10.0.0.15', String? location}) {
    bus.add(Datagram(utf8.encode('HTTP/1.1 200 OK\r\n'
        'LOCATION: ${location ?? 'http://$host/dd.xml'}\r\n\r\n'),
        InternetAddress(host), 1900));
  }

  @override
  void close() {
    closed = true;
    unawaited(bus.close());
  }
}

void main() {
  test('binds each candidate separately and returns the responding socket address', () async {
    final bound = <String, FakeSsdpSocket>{};
    final discovery = SsdpDiscovery(validate: SonyDescription.check, 
      socketFactory: (address) async {
        final socket = FakeSsdpSocket();
        bound[address] = socket;
        if (address == '10.0.0.2') socket.onSend = socket.reply;
        return socket;
      },
      httpGet: (_) async => cameraXml(),
    );
    final result = await discovery.find(
      localAddresses: ['192.168.1.2', '10.0.0.2'],
      expectedUdn: 'UUID:PAIRED', unicastHost: '10.0.0.15',
    );
    expect(bound.keys, ['192.168.1.2', '10.0.0.2']);
    expect(result.localAddress, '10.0.0.2');
    expect(result.cameraHost, '10.0.0.15');
    expect(result.udn, 'uuid:paired');
    for (final socket in bound.values) {
      expect(socket.closed, isTrue);
      expect(socket.sends.single, startsWith('10.0.0.15:1900 M-SEARCH'));
      expect(socket.sends.single, contains('ST: ssdp:all'));
    }
  });

  test('two backoff retries can recover and close every socket', () async {
    final sockets = <FakeSsdpSocket>[];
    final waits = <Duration>[];
    final trace = <String>[];
    final discovery = SsdpDiscovery(validate: SonyDescription.check, 
      timeout: const Duration(milliseconds: 5),
      delay: (duration) async { waits.add(duration); },
      trace: (stage, [detail = '']) => trace.add('$stage $detail'),
      socketFactory: (_) async {
        final socket = FakeSsdpSocket();
        sockets.add(socket);
        if (sockets.length == 3) socket.onSend = socket.reply;
        return socket;
      },
      httpGet: (_) async => cameraXml(),
    );
    final result = await discovery.find(localAddresses: ['10.0.0.2']);
    expect(result.localAddress, '10.0.0.2');
    expect(sockets.length, 3);
    expect(waits, [const Duration(milliseconds: 150), const Duration(milliseconds: 300)]);
    expect(sockets.every((s) => s.closed), isTrue);
    expect(trace.join('\n'), contains('retry'));
    expect(trace.join('\n'), contains('timeout'));
  });

  test('timeout is bounded and bind failures do not hide other candidates', () async {
    var binds = 0;
    final sockets = <FakeSsdpSocket>[];
    final discovery = SsdpDiscovery(validate: SonyDescription.check, 
      timeout: const Duration(milliseconds: 5),
      delay: (_) async {},
      socketFactory: (address) async {
        binds++;
        if (address == '192.168.1.2') throw const SocketException('bind failed');
        final socket = FakeSsdpSocket();
        sockets.add(socket);
        return socket;
      },
      httpGet: (_) async => cameraXml(),
    );
    await expectLater(discovery.find(localAddresses: ['192.168.1.2', '10.0.0.2']),
        throwsA(isA<TimeoutException>()));
    expect(binds, 6);
    expect(sockets.every((s) => s.closed), isTrue);
  });

  test('rejects mismatched UDN, peer LOCATION and ambiguous local addresses', () async {
    for (final mode in ['udn', 'location', 'ambiguous', 'wrong_socket', 'self']) {
      final trace = <String>[];
      var requests = 0;
      final discovery = SsdpDiscovery(validate: SonyDescription.check, 
        retries: 0, timeout: const Duration(milliseconds: 20),
        trace: (stage, [detail = '']) => trace.add('$stage $detail'),
        socketFactory: (_) async {
          final socket = FakeSsdpSocket();
          socket.onSend = () => socket.reply(location: mode == 'location'
              ? 'http://10.0.0.99/dd.xml?password=secret' : null);
          return socket;
        },
        httpGet: (_) async { requests++; return cameraXml('uuid:other'); },
      );
      await expectLater(discovery.find(
        localAddresses: mode == 'ambiguous' ? ['10.0.0.2', '10.0.0.3']
            : mode == 'wrong_socket' ? ['192.168.1.2', '10.0.0.15']
            : mode == 'self' ? ['10.0.0.15'] : ['10.0.0.2'],
        expectedUdn: mode == 'udn' ? 'uuid:paired' : null,
      ), throwsA(isA<TimeoutException>()));
      if (mode == 'location') expect(requests, 0);
      expect(trace.join('\n'), isNot(contains('password')));
      if (mode == 'udn') expect(trace.join('\n'), contains('udn_mismatch'));
    }
  });

  test('a hanging HTTP probe cannot win after its attempt timed out', () async {
    final pending = Completer<String>();
    final sockets = <FakeSsdpSocket>[];
    final discovery = SsdpDiscovery(validate: SonyDescription.check, 
      retries: 0, timeout: const Duration(milliseconds: 5),
      socketFactory: (_) async {
        final socket = FakeSsdpSocket()..onSend = null;
        socket.onSend = socket.reply;
        sockets.add(socket);
        return socket;
      }, httpGet: (_) => pending.future,
    );
    await expectLater(discovery.find(localAddresses: ['10.0.0.2']),
        throwsA(isA<TimeoutException>()));
    pending.complete(cameraXml());
    await Future<void>.delayed(Duration.zero);
    expect(sockets.single.closed, isTrue);
  });
}
