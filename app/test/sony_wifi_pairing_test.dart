import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dapple/platform/sony_camera.dart';
import 'package:dapple/services/sony/sony_liveview.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

class PairingSecrets extends ChannelSonyCameraPlatform {
  String? stored;
  int reads = 0, writes = 0;
  bool failRead = false;
  Completer<void>? gate;
  @override
  Future<String?> readSecret(String key) async {
    reads++;
    await gate?.future;
    if (failRead) {
      failRead = false;
      throw StateError('secure store unavailable');
    }
    return stored;
  }

  @override
  Future<void> writeSecret(String key, String value) async {
    writes++;
    stored = value;
  }
}

void main() {
  test(
    'saved-identity diagnostics never generate or replace a missing identity',
    () async {
      final secrets = PairingSecrets();
      final store = SonyPtpIdentityStore(platform: secrets);
      await expectLater(store.loadExisting(), throwsStateError);
      expect(secrets.writes, 0);
      final identity = Uint8List.fromList(
        List.generate(16, (index) => index + 1),
      );
      secrets.stored = base64Encode(identity);
      expect(await store.loadExisting(), identity);
      expect(secrets.writes, 0);
    },
  );
  test('real sanitized alpha7RV DD and DID require the supported Wi-Fi pairing path', () {
    final ddXml = File('test/fixtures/sony/ilce7rm5_fw400_dd.xml')
        .readAsStringSync();
    final didXml = File('test/fixtures/sony/ilce7rm5_fw400_did.xml')
        .readAsStringSync();
    final dd = SonyDescription.parse(
      Uri.parse('http://10.1.2.3:64321/dd.xml'),
      ddXml,
    );
    expect(dd.liveView, isNull);
    expect(dd.did, Uri.parse('http://10.1.2.3:64321/DigitalImagingDesc.xml'));
    expect(SonyDescription.tag(didXml, 'X_PTP_PairingNecessity'), 'Necessary');
    expect(SonyDescription.tag(didXml, 'X_SSH_Support'), 'Disable');
    expect(() => SonyDescription.validateDid(didXml), throwsUnsupportedError);
    expect(
      () => SonyDescription.validateDid(didXml, wifiPairing: true),
      returnsNormally,
    );
    expect(SonyDescription.tag(didXml, 'X_MacAddress'), '00:11:22:33:44:55');
    expect(SonyDescription.tag(didXml, 'X_SerialVersion'), '00000000');
  });

  test(
    'concurrent identity loading writes once and later instances reuse it',
    () async {
      final secrets = PairingSecrets()..gate = Completer<void>();
      final store = SonyPtpIdentityStore(platform: secrets);
      final one = store.load(), two = store.load();
      expect(secrets.reads, 1);
      secrets.gate!.complete();
      final ids = await Future.wait([one, two]);
      expect(ids[0], ids[1]);
      expect(ids[0].length, 16);
      expect(secrets.writes, 1);
      final persisted = base64Decode(secrets.stored!);
      ids[0][0] ^= 255;
      expect(await store.load(), persisted);
      expect(await SonyPtpIdentityStore(platform: secrets).load(), persisted);
      expect(secrets.writes, 1);
    },
  );

  test('failed identity read clears pending work and can retry without changing stored identity', () async {
    final secrets = PairingSecrets()..failRead = true;
    final store = SonyPtpIdentityStore(platform: secrets);
    await expectLater(store.load(), throwsStateError);
    expect((await store.load()).length, 16);
    expect(secrets.reads, 2);
    expect(secrets.writes, 1);
  });

  test('camera InitFail rejects pairing before any PTP session and does not log identity', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final identity = Uint8List.fromList(
      List.generate(16, (index) => index + 1),
    );
    final session = SonyPtpSession(initiatorGuid: identity);
    final messages = <String>[];
    final previousDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) messages.add(message);
    };
    var connections = 0;
    final peers = <Socket>[];
    final listener = server.listen((socket) async {
      connections++;
      peers.add(socket);
      final reader = SonyByteReader(socket);
      try {
        final init = await reader.packet();
        expect(init.type, 1);
        expect(init.payload.sublist(0, 16), identity);
        socket.add(SonyPtpPacket(5, Uint8List.fromList([1, 0, 0, 0])).encode());
        await socket.flush();
      } finally {
        await reader.close();
        socket.destroy();
      }
    });
    try {
      await expectLater(
        session.connect('127.0.0.1', port: server.port),
        throwsA(
          isA<SonyPtpPairingException>().having(
            (error) => error.reason,
            'reason',
            1,
          ),
        ),
      );
      expect(session.connected, isFalse);
      expect(connections, 1);
      final log = messages.join('\n');
      expect(log, contains('result=rejected reason=1'));
      expect(log, isNot(contains(base64Encode(identity))));
      expect(log, isNot(contains(identity.join(','))));
    } finally {
      debugPrint = previousDebugPrint;
      await session.close();
      for (final peer in peers) {
        peer.destroy();
      }
      await listener.cancel();
      await server.close();
    }
  });

  test('stopping while the camera is considering pairing cancels the pending Ack immediately', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final waiting = Completer<void>();
    final peers = <Socket>[];
    final listener = server.listen((socket) async {
      peers.add(socket);
      final reader = SonyByteReader(socket);
      try {
        await reader.packet();
        waiting.complete();
        await reader.packet();
      } catch (_) {
      } finally {
        await reader.close();
        socket.destroy();
      }
    });
    final session = SonyPtpSession(
      timeout: const Duration(seconds: 30),
      initiatorGuid: Uint8List(16),
    );
    try {
      final connecting = session.connect('127.0.0.1', port: server.port);
      final cancelled = expectLater(connecting, throwsFormatException);
      await waiting.future;
      await session.close();
      await cancelled.timeout(const Duration(seconds: 1));
      expect(session.connected, isFalse);
    } finally {
      for (final peer in peers) {
        peer.destroy();
      }
      await listener.cancel();
      await server.close();
    }
  });
}
