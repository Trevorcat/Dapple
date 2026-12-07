import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/services/sony/sony_controller.dart';
import 'package:dapple/services/sony/sony_protocol.dart';

class FakeGatt implements SonyGatt {
  final bus = StreamController<Map<dynamic, dynamic>>.broadcast(sync: true);
  final writes = <String>[];
  final reads = <String>[];
  bool rejectEe04 = false;
  bool includePairingCharacteristics = true;
  bool remoteControlSupported = true;
  List<int> remoteResult = [7, 0, 11, 1, 0, 0, 0, 0];
  final transactions = <String>[];
  String? connectionModel;
  int pairingRequests = 0;
  bool respond = true;
  int limit = 155;
  bool connected = false;
  int disconnects = 0;
  String modelName = 'ILCE-7RM5';
  String slotText = 'Existing\nDapple\n';
  final writeValues = <Uint8List>[];
  Completer<void>? disconnectGate;
  @override
  Stream<Map<dynamic, dynamic>> get events => bus.stream;
  @override
  Future<List<SonyDevice>> scan() async => [];
  @override
  Future<int> connect(String id) async {
    if (connected) throw StateError('Native busy');
    connected = true;
    return limit;
  }

  @override
  Future<List<String>> characteristics() async => [
    if (includePairingCharacteristics) ...['ee01', 'ee03', 'ee04'],
    'cc0b',
    if (remoteControlSupported) ...['cc0e', 'cca3'],
    'cc40',
    'cc21',
    'cc22',
    'cc23',
    'cc24',
    'cc25',
    'cc27',
    'cc28',
    'cc29',
    'cc2a',
    'cc2b',
    'cc2c',
    'cc2d',
    'cc32',
    'cc71',
    'cc72',
    'cc73',
    'cc74',
    'cc75',
    'cc76',
    'cc77',
  ].map(SonyProtocol.uuid).toList();
  @override
  Future<Uint8List> read(String uuid) async {
    reads.add(uuid);
    if (uuid == SonyProtocol.uuid('ee04') && rejectEe04) {
      throw StateError('EE04 read status 157');
    }
    if (uuid == SonyProtocol.uuid('cc0b')) {
      return Uint8List.fromList(ascii.encode(connectionModel ?? modelName));
    }
    return Uint8List.fromList(
      uuid == SonyProtocol.uuid('ee04')
          ? [
              20,
              0,
              0,
              3,
              ...ascii.encode('1.0'),
              modelName.length,
              ...ascii.encode(modelName),
            ]
          : [0, 0, 0, ...utf8.encode(slotText)],
    );
  }

  @override
  Future<void> notify(String uuid, bool enabled) async {
    transactions.add('notify:$uuid:$enabled');
  }

  @override
  Future<void> write(String uuid, Uint8List b) async {
    writes.add(uuid);
    writeValues.add(Uint8List.fromList(b));
    transactions.add('write:$uuid');
    if (!respond) return;
    if (uuid == SonyProtocol.uuid('cca3')) {
      bus.add({
        'type': 'notification',
        'uuid': SonyProtocol.uuid('cc0e'),
        'value': [7, 0, 4, 1, 0, 0, 0, 0],
      });
      bus.add({
        'type': 'notification',
        'uuid': SonyProtocol.uuid('cc0e'),
        'value': remoteResult,
      });
    }
    if (uuid == SonyProtocol.uuid('ee01')) {
      bus.add({
        'type': 'notification',
        'uuid': SonyProtocol.uuid('ee03'),
        'value': [7, 0, 0, 2, 0, 0, 0, 1],
      });
    }
    if (uuid == SonyProtocol.uuid('cc22') && b.last == 1) {
      bus.add({
        'type': 'notification',
        'uuid': SonyProtocol.uuid('cc21'),
        'value': [8, 0, 0, 0, 0],
      });
    }
  }

  @override
  Future<bool> beginPairing() async {
    pairingRequests++;
    return false;
  }

  @override
  Future<void> disconnect() async {
    disconnects++;
    connected = false;
    await (disconnectGate?.future ?? Future<void>.delayed(Duration.zero));
    bus.add({'type': 'disconnected', 'reason': 'closed'});
  }
}

void main() {
  test('smartphone remote preparation confirms CC0E before caching per BLE connection', () async {
    final f = FakeGatt();
    final camera = SonyController(f);
    await camera.connect(const SonyDevice('1', 'Sony'), previouslyPaired: true);
    await Future.wait([
      camera.prepareRemoteControl(),
      camera.prepareRemoteControl(),
    ]);
    await camera.prepareRemoteControl();
    expect(
      f.writes.where((uuid) => uuid == SonyProtocol.uuid('cca3')).length,
      1,
    );
    expect(f.writeValues.last, [3, 0, 0, 1]);
    expect(f.transactions, [
      'notify:${SonyProtocol.uuid('cc0e')}:true',
      'write:${SonyProtocol.uuid('cca3')}',
      'notify:${SonyProtocol.uuid('cc0e')}:false',
    ]);
    await camera.disconnect();
    await camera.connect(const SonyDevice('1', 'Sony'), previouslyPaired: true);
    await camera.prepareRemoteControl();
    expect(
      f.writes.where((uuid) => uuid == SonyProtocol.uuid('cca3')).length,
      2,
    );
    await camera.dispose();
    await f.bus.close();
  });
  test('remote preparation rejects missing capability, refusal, and timeout without caching success', () async {
    final f = FakeGatt()..remoteControlSupported = false;
    final camera = SonyController(f, timeout: const Duration(milliseconds: 50));
    await camera.connect(const SonyDevice('1', 'Sony'), previouslyPaired: true);
    await expectLater(camera.prepareRemoteControl(), throwsUnsupportedError);
    expect(f.writes, isEmpty);
    await camera.disconnect();
    f.remoteControlSupported = true;
    await camera.connect(const SonyDevice('1', 'Sony'), previouslyPaired: true);
    f.remoteResult = [7, 0, 11, 0, 0, 0, 0, 1];
    await expectLater(camera.prepareRemoteControl(), throwsStateError);
    f.respond = false;
    await expectLater(
      camera.prepareRemoteControl(),
      throwsA(isA<TimeoutException>()),
    );
    f.respond = true;
    f.remoteResult = [7, 0, 11, 1, 0, 0, 0, 0];
    await camera.prepareRemoteControl();
    expect(f.writes.length, 3);
    await camera.dispose();
    await f.bus.close();
  });
  for (final port in [21, 2121, 65535]) {
    test(
      'FTP port $port uses UTF8 text while numeric selectors keep digit bytes',
      () async {
        final f = FakeGatt();
        final c = SonyController(f);
        await c.connect(const SonyDevice('1', 'Sony'), previouslyPaired: true);
        await c.configureFtp(
          SonyFtpSettings(
            slot: 2,
            host: '192.168.1.2',
            port: port,
            user: 'u',
            password: 'p',
          ),
        );
        final payload = ascii.encode(port.toString());
        expect(f.writeValues[f.writes.indexOf(SonyProtocol.uuid('cc27'))], [
          0,
          payload.length + 2,
          0,
          0,
          ...payload,
        ]);
        expect(f.writeValues[f.writes.indexOf(SonyProtocol.uuid('cc32'))], [
          0,
          4,
          0,
          0,
          0,
          2,
        ]);
        expect(f.writeValues[f.writes.indexOf(SonyProtocol.uuid('cc2d'))], [
          0,
          3,
          0,
          0,
          1,
        ]);
        await c.dispose();
      },
    );
  }
  test('paired reconnect verifies CC0B without reading rejected EE04 or pairing again', () async {
    final f = FakeGatt()..rejectEe04 = true;
    final c = SonyController(f);
    await c.connect(const SonyDevice('1', 'Sony'), previouslyPaired: true);
    expect(c.peerDeviceModel, 'ILCE-7RM5');
    expect(c.paired, true);
    expect(f.reads, [SonyProtocol.uuid('cc0b'), SonyProtocol.uuid('cc40')]);
    expect(f.writes, isEmpty);
    expect(f.pairingRequests, 0);
    await c.dispose();
  });
  test(
    'paired reconnect does not require pairing-only characteristics',
    () async {
      final f = FakeGatt()..includePairingCharacteristics = false;
      final c = SonyController(f);
      await c.connect(const SonyDevice('1', 'Sony'), previouslyPaired: true);
      expect(c.paired, true);
      expect(f.writes, isEmpty);
      await c.dispose();
    },
  );
  test('paired reconnect rejects mismatched CC0B model before reading slots or writing', () async {
    final f = FakeGatt()..connectionModel = 'ILCE-1';
    final c = SonyController(f);
    await expectLater(
      c.connect(const SonyDevice('1', 'ILCE-7RM5'), previouslyPaired: true),
      throwsUnsupportedError,
    );
    expect(c.paired, false);
    expect(f.reads, [SonyProtocol.uuid('cc0b')]);
    expect(f.writes, isEmpty);
    expect(f.disconnects, 1);
    await c.dispose();
  });
  test(
    'NUL slot is unavailable and later real slot keeps its physical number',
    () async {
      final f = FakeGatt()..slotText = 'FTP1\n\u0000\n\n\u0000';
      final c = SonyController(f);
      await c.connect(const SonyDevice('1', 'Sony'), previouslyPaired: true);
      expect(c.slots, ['FTP1', '\u0000', '']);
      await expectLater(
        c.configureFtp(
          const SonyFtpSettings(
            slot: 2,
            host: '192.168.1.2',
            port: 2121,
            user: 'u',
            password: 'p',
          ),
        ),
        throwsArgumentError,
      );
      expect(f.writes, isEmpty);
      await c.configureFtp(
        const SonyFtpSettings(
          slot: 3,
          host: '192.168.1.2',
          port: 2121,
          user: 'u',
          password: 'p',
        ),
      );
      expect(f.writeValues.first, [4, 0, 0, 3, 0]);
      await c.dispose();
    },
  );
  test('trailing NUL cannot be selected as fabricated tenth slot', () async {
    final f = FakeGatt()
      ..slotText =
          '${List.generate(9, (i) => 'FTP${i + 1}').join('\n')}\n\u0000';
    final c = SonyController(f);
    await c.connect(const SonyDevice('1', 'Sony'), previouslyPaired: true);
    expect(c.slots.length, 9);
    await expectLater(
      c.configureFtp(
        const SonyFtpSettings(
          slot: 10,
          host: '192.168.1.2',
          port: 2121,
          user: 'u',
          password: 'p',
        ),
      ),
      throwsArgumentError,
    );
    expect(f.writes, isEmpty);
    await c.dispose();
  });
  test('explicit disconnect coalesces failed-connect cleanup and preserves cancelled phase', () async {
    final gate = Completer<void>();
    final f = FakeGatt()
      ..respond = false
      ..disconnectGate = gate;
    final c = SonyController(f, timeout: const Duration(milliseconds: 100));
    final pairing = c.connect(const SonyDevice('1', 'Sony'));
    final failure = expectLater(pairing, throwsA(isA<TimeoutException>()));
    while (f.disconnects == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    final cancel = c.disconnect();
    expect(f.disconnects, 1);
    gate.complete();
    await cancel;
    await failure;
    expect(c.phase, SonyPhase.disconnected);
    f.disconnectGate = null;
    await c.dispose();
  });
  test('failed pairing closes native GATT before retry and ignores its cleanup event', () async {
    final f = FakeGatt()..respond = false;
    final c = SonyController(f, timeout: const Duration(milliseconds: 20));
    await expectLater(
      c.connect(const SonyDevice('1', 'Sony')),
      throwsA(isA<TimeoutException>()),
    );
    expect(f.disconnects, 1);
    expect(c.phase, SonyPhase.failed);
    expect(c.paired, false);
    f.respond = true;
    await c.connect(const SonyDevice('1', 'Sony'));
    expect(c.phase, SonyPhase.paired);
    await c.dispose();
  });
  test(
    'wrong model closes native GATT and a later supported camera can connect',
    () async {
      final f = FakeGatt()..modelName = 'ILCE-1';
      final c = SonyController(f);
      await expectLater(
        c.connect(const SonyDevice('1', 'Sony')),
        throwsUnsupportedError,
      );
      expect(f.disconnects, 1);
      f.modelName = 'ILCE-7RM5';
      await c.connect(const SonyDevice('2', 'Sony'));
      expect(c.paired, true);
      await c.dispose();
    },
  );
  test('disconnect cancels pairing without a stale failed phase replacing disconnected', () async {
    final f = FakeGatt()..respond = false;
    final c = SonyController(f);
    final pairing = c.connect(const SonyDevice('1', 'Sony'));
    final failure = expectLater(pairing, throwsStateError);
    while (f.writes.isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    await c.disconnect();
    await failure;
    expect(c.phase, SonyPhase.disconnected);
    expect(c.paired, false);
    await c.dispose();
  });
  test(
    'reconnect reuses authenticated camera and explicit slot transaction',
    () async {
      final f = FakeGatt(), c = SonyController(FakeGatt());
      await c.dispose();
      final controller = SonyController(f);
      await controller.connect(
        const SonyDevice('1', 'Sony'),
        previouslyPaired: true,
      );
      expect(f.writes, isEmpty);
      expect(controller.peerDeviceModel, 'ILCE-7RM5');
      await controller.configureFtp(
        const SonyFtpSettings(
          slot: 2,
          host: '192.168.1.2',
          port: 2121,
          user: 'u',
          password: 'p',
        ),
      );
      expect(controller.phase, SonyPhase.configured);
      expect(controller.supportsAutoTransfer, true);
      expect(f.writes, contains(SonyProtocol.uuid('cc2d')));
      expect(f.writes, contains(SonyProtocol.uuid('cc32')));
      expect(controller.slots, ['Existing', 'Dapple', '']);
      await controller.dispose();
    },
  );
  test('pairing timeout never reports paired', () async {
    final f = FakeGatt()..respond = false;
    final c = SonyController(f, timeout: const Duration(milliseconds: 20));
    await expectLater(
      c.connect(const SonyDevice('1', 'Sony')),
      throwsA(isA<TimeoutException>()),
    );
    expect(c.paired, false);
    await c.dispose();
  });
  test(
    'AP preflight rejects long write before starting camera transaction',
    () async {
      final f = FakeGatt()..limit = 20;
      final c = SonyController(f);
      await c.connect(const SonyDevice('1', 'Sony'), previouslyPaired: true);
      await expectLater(
        c.configureAccessPoint(ssid: 'x', password: 'x' * 30),
        throwsStateError,
      );
      expect(f.writes, isEmpty);
      await c.dispose();
    },
  );
}
