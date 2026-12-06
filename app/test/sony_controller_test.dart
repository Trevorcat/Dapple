import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/services/sony/sony_controller.dart';
import 'package:dapple/services/sony/sony_protocol.dart';

class FakeGatt implements SonyGatt {
  final bus = StreamController<Map<dynamic, dynamic>>.broadcast(sync: true);
  final writes = <String>[];
  bool respond = true;
  int limit = 155;
  @override
  Stream<Map<dynamic, dynamic>> get events => bus.stream;
  @override
  Future<List<SonyDevice>> scan() async => [];
  @override
  Future<int> connect(String id) async => limit;
  @override
  Future<List<String>> characteristics() async => [
    'ee01',
    'ee03',
    'ee04',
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
  Future<Uint8List> read(String uuid) async => Uint8List.fromList(
    uuid == SonyProtocol.uuid('ee04')
        ? [20, 0, 0, 3, ...ascii.encode('1.0'), 9, ...ascii.encode('ILCE-7RM5')]
        : [0, 0, 0, ...utf8.encode('Existing\nDapple\n')],
  );
  @override
  Future<void> notify(String uuid, bool enabled) async {}
  @override
  Future<void> write(String uuid, Uint8List b) async {
    writes.add(uuid);
    if (!respond) return;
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
  Future<bool> beginPairing() async => false;
  @override
  Future<void> disconnect() async {}
}

void main() {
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
