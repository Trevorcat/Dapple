import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dapple/services/sony/sony_controller.dart';
import 'package:dapple/services/sony/sony_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sony_controller_test.dart' show FakeGatt;

class CameraApGatt extends FakeGatt {
  int state = 2;
  bool hasBssid = true;
  List<int>? afterStart;
  void Function(String)? onRead;
  Completer<void>? writeGate;
  List<int> ssid = [8, 0, 0, ...ascii.encode('DIRECT')];
  void status(int state, [int error = 0]) => bus.add({
    'type': 'notification',
    'uuid': SonyProtocol.uuid('cc09'),
    'value': [4, 0, 1, state, error],
  });
  @override
  Future<List<String>> characteristics() async => [
    ...await super.characteristics(),
    ...[
      'cc06',
      'cc07',
      'cc08',
      'cc09',
      if (hasBssid) 'cc0c',
    ].map(SonyProtocol.uuid),
  ];
  @override
  Future<Uint8List> read(String uuid) async {
    final values = {
      SonyProtocol.uuid('cc09'): [4, 0, 1, state, 0],
      SonyProtocol.uuid('cc06'): ssid,
      SonyProtocol.uuid('cc07'): [10, 0, 0, ...ascii.encode('password')],
      SonyProtocol.uuid('cc0c'): ascii.encode('12:34:56:78:90:ab'),
    };
    if (!values.containsKey(uuid)) return super.read(uuid);
    reads.add(uuid);
    onRead?.call(uuid);
    return Uint8List.fromList(values[uuid]!);
  }

  @override
  Future<void> write(String uuid, Uint8List bytes) async {
    await super.write(uuid, bytes);
    if (uuid == SonyProtocol.uuid('cc08')) {
      if (afterStart != null) status(afterStart![0], afterStart![1]);
      await writeGate?.future;
    }
  }
}

void main() {
  Future<SonyController> connect(CameraApGatt f) async {
    final c = SonyController(f, timeout: const Duration(milliseconds: 150));
    await c.connect(const SonyDevice('camera', 'Sony'), previouslyPaired: true);
    addTearDown(c.dispose);
    return c;
  }

  test(
    'already launched AP writes raw ON then reads redacted credentials',
    () async {
      final f = CameraApGatt();
      final c = await connect(f);
      final ap = await c.prepareCameraAccessPoint();
      expect(ap.ssid, 'DIRECT');
      expect(ap.password, 'password');
      expect(ap.bssid, '12:34:56:78:90:ab');
      expect(ap.toString(), isNot(contains('DIRECT')));
      expect(ap.toString(), isNot(contains('password')));
      expect(f.writes, [SonyProtocol.uuid('cc08')]);
      expect(f.writeValues.single, [1]);
      expect(f.transactions.last, 'notify:${SonyProtocol.uuid('cc09')}:false');
    },
  );
  test(
    'launching waits multiple notifications and coalesces without another ON',
    () async {
      final f = CameraApGatt()..state = 1;
      final c = await connect(f);
      final a = c.prepareCameraAccessPoint();
      final b = c.prepareCameraAccessPoint();
      await Future<void>.delayed(Duration.zero);
      f.status(1);
      f.status(2);
      expect((await a).ssid, 'DIRECT');
      expect(identical(await a, await b), isTrue);
      expect(f.writes, isEmpty);
    },
  );
  test(
    'terminated starts and accepts notification arriving before write ACK',
    () async {
      final f = CameraApGatt()
        ..state = 0
        ..afterStart = [2, 0]
        ..hasBssid = false;
      final c = await connect(f);
      expect((await c.prepareCameraAccessPoint()).bssid, isNull);
    },
  );
  for (final mode in ['failure', 'disconnect', 'timeout', 'cancel']) {
    test('$mode exits status wait and cleans notification', () async {
      final f = CameraApGatt()..state = 1;
      final c = await connect(f);
      final cancel = Completer<void>();
      final op = c.prepareCameraAccessPoint(cancelled: cancel.future);
      final check = expectLater(op, throwsA(anything));
      await Future<void>.delayed(Duration.zero);
      if (mode == 'failure') f.status(0, 5);
      if (mode == 'disconnect') f.bus.add({'type': 'disconnected'});
      if (mode == 'cancel') cancel.complete();
      await check;
      expect(f.reads, isNot(contains(SonyProtocol.uuid('cc06'))));
      expect(f.transactions.last, 'notify:${SonyProtocol.uuid('cc09')}:false');
    });
  }
  test('cancel during write waits ACK and does not read credentials', () async {
    final f = CameraApGatt()..writeGate = Completer<void>();
    final c = await connect(f);
    final cancel = Completer<void>();
    var done = false;
    final check =
        expectLater(
          c.prepareCameraAccessPoint(cancelled: cancel.future),
          throwsA(anything),
        ).then((_) {
          done = true;
        });
    await Future<void>.delayed(Duration.zero);
    cancel.complete();
    await Future<void>.delayed(Duration.zero);
    expect(done, isFalse);
    f.writeGate!.complete();
    await check;
    expect(f.reads, isNot(contains(SonyProtocol.uuid('cc06'))));
    expect(c.paired, isTrue);
  });
  test(
    'truncated credentials are rejected without source data in error',
    () async {
      final f = CameraApGatt()..ssid = [20, 0];
      final c = await connect(f);
      await expectLater(
        c.prepareCameraAccessPoint(),
        throwsA(isA<FormatException>()),
      );
      expect(c.error, isNot(contains('SECRET')));
    },
  );
  test('credential prefix is not guessed to be a CC09 length record', () async {
    final f = CameraApGatt()..ssid = [0, 0, 0, ...ascii.encode('DIRECT')];
    final c = await connect(f);
    expect((await c.prepareCameraAccessPoint()).ssid, 'DIRECT');
  });
  test('AP stopping during SSID read prevents password read', () async {
    final f = CameraApGatt();
    f.onRead = (uuid) {
      if (uuid == SonyProtocol.uuid('cc06')) f.status(0);
    };
    final c = await connect(f);
    await expectLater(c.prepareCameraAccessPoint(), throwsStateError);
    expect(f.reads, isNot(contains(SonyProtocol.uuid('cc07'))));
  });
  test(
    'successful credentials are read freshly on the next preparation',
    () async {
      final f = CameraApGatt();
      final c = await connect(f);
      await c.prepareCameraAccessPoint();
      f.ssid = [9, 0, 0, ...ascii.encode('CHANGED')];
      expect((await c.prepareCameraAccessPoint()).ssid, 'CHANGED');
      expect(f.writes.length, 2);
    },
  );
  test('camera status parser bounds records and skips unrelated fields', () {
    final s = SonyProtocol.cameraWifiStatus(
      Uint8List.fromList([3, 0, 3, 1, 4, 0, 1, 2, 0]),
    );
    expect(s!.state, 2);
    expect(
      () => SonyProtocol.cameraWifiStatus(Uint8List.fromList([4, 0, 1, 2])),
      throwsFormatException,
    );
    expect(
      () => SonyProtocol.cameraWifiStatus(Uint8List.fromList([4, 0, 1, 4, 0])),
      throwsFormatException,
    );
    expect(
      () => SonyProtocol.cameraWifiStatus(
        Uint8List.fromList([4, 0, 1, 1, 0, 4, 0, 1, 2, 0]),
      ),
      throwsFormatException,
    );
    expect(
      SonyProtocol.cameraWifiStatus(Uint8List.fromList([3, 0, 3, 1])),
      isNull,
    );
    expect(SonyProtocol.cameraWifiBssid(Uint8List(0)), isNull);
    expect(
      () => SonyProtocol.cameraWifiBssid(
        Uint8List.fromList(ascii.encode('SECRET')),
      ),
      throwsFormatException,
    );
    expect(
      () =>
          SonyProtocol.cameraWifiCredential(Uint8List.fromList([3, 0, 0, 255])),
      throwsFormatException,
    );
  });
}
