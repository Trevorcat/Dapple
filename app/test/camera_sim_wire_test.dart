// Wire-level checks of the simulator against an independent reference (AlphaWire, MIT, see
// tool/camera_sim/NOTICE), SSDP discovery, and the proxy -> trace -> replay chain.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dapple/camera/core/camera_driver.dart';
import 'package:dapple/camera/core/camera_settings.dart';
import 'package:dapple/camera/net/cancellation.dart';
import 'package:dapple/camera/net/ssdp.dart';
import 'package:dapple/camera/ptpip/ptpip_transport.dart';
import 'package:dapple/camera/vendors/sony/ble/sony_gatt.dart';
import 'package:dapple/camera/vendors/sony/ptp/sony_properties.dart';
import 'package:dapple/camera/vendors/sony/sony_description.dart';
import 'package:dapple/camera/vendors/sony/sony_driver.dart';
import 'package:flutter_test/flutter_test.dart';

import '../tool/camera_sim/camera_sim.dart';
import '../tool/camera_sim/relay.dart';
import '../tool/camera_sim/sim_frames.dart';

class _NoGatt implements SonyGatt {
  @override
  Stream<Map<dynamic, dynamic>> get events => const Stream.empty();
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('no Bluetooth in the simulator');
}

/// AlphaWire's own example of an SDIO_Connect request (aw-backend-ip.c, "Send1"): phase 2, tid 4.
final _alphaWireConnect = Uint8List.fromList([
  0x1e, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x92, 0x04, 0x00, //
  0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
]);

/// The property record layout of AlphaWire's SDIO_ProcessDeviceProperties300, read independently
/// of the app's parser. Returns code -> (type, getSet, enabled, current, form).
Map<int, ({int type, int getSet, int enabled, Object current, int form})> _alphaWireProperties(Uint8List bytes) {
  final d = ByteData.sublistView(bytes);
  var o = 0;
  int u8() => d.getUint8(o++);
  int u16() {
    final v = d.getUint16(o, Endian.little);
    o += 2;
    return v;
  }

  Object value(int type) {
    switch (type) {
      case 1:
        return d.getInt8(o++);
      case 2:
        return u8();
      case 3:
        final v = d.getInt16(o, Endian.little);
        o += 2;
        return v;
      case 4:
        return u16();
      case 5:
        final v = d.getInt32(o, Endian.little);
        o += 4;
        return v;
      case 6:
        final v = d.getUint32(o, Endian.little);
        o += 4;
        return v;
      case 0xffff:
        final n = u8();
        final s = String.fromCharCodes([for (var i = 0; i < n; i++) u16()]);
        return s;
    }
    throw StateError('type $type');
  }

  final count = d.getUint64(o, Endian.little);
  o += 8;
  final out = <int, ({int type, int getSet, int enabled, Object current, int form})>{};
  for (var i = 0; i < count; i++) {
    final code = u16(), type = u16(), getSet = u8(), enabled = u8();
    value(type);
    final current = value(type);
    final form = u8();
    if (form == 2) {
      for (var set = 0; set < 2; set++) {
        final n = u16();
        for (var j = 0; j < n; j++) {
          value(type);
        }
      }
    } else if (form == 1) {
      value(type);
      value(type);
      value(type);
    }
    out[code] = (type: type, getSet: getSet, enabled: enabled, current: current, form: form);
  }
  expect(o, bytes.length, reason: 'no trailing bytes');
  return out;
}

Future<void> _until(bool Function() ok, {int seconds = 6}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => HttpOverrides.global = null);

  test('answers the AlphaWire SDIO_Connect request bytes with a PTP OK for that transaction', () async {
    final sim = CameraSim(SimOptions(bind: InternetAddress('127.0.4.1'), httpPort: 0));
    await sim.start();
    final command = await Socket.connect('127.0.4.1', 15740);
    final reader = PtpByteReader(command, timeout: const Duration(seconds: 5));
    // AlphaWire's initiator: guid "AlphaWire PTP IP", friendly name, protocol 1.0.
    command.add(PtpPacket(1, Uint8List.fromList([
      ...'AlphaWire PTP IP'.codeUnits,
      for (final c in 'AlphaWire'.codeUnits) ...[c, 0],
      0, 0, 0, 0, 1, 0,
    ])).encode());
    final ack = await reader.packet();
    expect(ack.type, 2);
    command.add(_alphaWireConnect);
    PtpPacket p;
    do {
      p = await reader.packet();
    } while (p.type != 7);
    final r = ByteData.sublistView(p.payload);
    expect(r.getUint16(0, Endian.little), 0x2001);
    expect(r.getUint32(2, Endian.little), 4);
    command.destroy();
    await sim.stop();
  });

  test('the property dataset reads the same with AlphaWire\'s record layout and the app\'s parser', () {
    final state = SimCameraState();
    const url = 'http://192.168.1.5:64321/liveview.jpg';
    final bytes = state.allProperties(url);
    final reference = _alphaWireProperties(bytes);
    expect(reference[SimCode.liveViewUrl]!.current, url);
    expect(reference[SimCode.iso]!.current, 400);
    expect(reference[SimCode.exposureMode]!.type, 6, reason: 'newer bodies: uint32 enumeration');
    expect(reference[SimCode.exposureMode]!.current, 0x00020003);
    expect(reference[SimCode.battery]!.current, 87);
    final ours = SonyPropertyDataset.parse(bytes, controlCodes: SimCameraState.controls.toSet());
    expect(ours.liveViewUrl, url);
    expect(ours.byCode(SimCode.iso)!.current, 400);
    expect(ours.byCode(SimCode.fileFormat)!.setValues, [1, 2, 3]);
    expect(ours.properties.length, reference.length);
  });

  test('a live-view frame reads the same with AlphaWire\'s layout and the app\'s parser', () {
    final jpeg = Uint8List.fromList([0xff, 0xd8, 1, 2, 3, 0xff, 0xd9]);
    final frame = SimFrames.frame(jpeg, afX: 320, afY: 240, afW: 64, afH: 48, locked: true);
    final d = ByteData.sublistView(frame);
    // AlphaWire PTP_GetLiveViewImage: image offset/size, focal-frame offset/size, then the focus block.
    expect(d.getUint32(0, Endian.little), 16);
    expect(d.getUint32(4, Endian.little), jpeg.length);
    var o = d.getUint32(8, Endian.little);
    expect(d.getUint32(12, Endian.little), greaterThan(0));
    o += 2 + 6 + 40; // version, skipped header
    final reserved = d.getUint16(o, Endian.little);
    o += 2 + 6 + reserved * 24;
    expect(d.getUint32(o, Endian.little), SimFrames.dx);
    expect(d.getUint32(o + 4, Endian.little), SimFrames.dy);
    final n = d.getUint16(o + 8, Endian.little);
    o += 4 + 4 + 2 + 6;
    expect(n, 1);
    expect(d.getUint16(o + 2, Endian.little), 2, reason: 'status 2 = in focus');
    expect(d.getUint32(o + 8, Endian.little) ~/ 1024, 320);
    expect(d.getUint32(o + 12, Endian.little) ~/ 1024, 240);
    // MISMATCH to settle on hardware: the app (and so the simulator) reads the third integer as height,
    // AlphaWire as width. docs/camera/simulator.md lists it.
    expect(d.getUint32(o + 16, Endian.little) ~/ 1024, 48, reason: 'third integer is the height in the app');
    expect(d.getUint32(o + 20, Endian.little) ~/ 1024, 64);
  });

  test('rewriting the camera address inside the property dataset keeps it parseable', () {
    final state = SimCameraState();
    final original = state.allProperties('http://10.0.0.5:64321/liveview.jpg');
    final moved = rewriteLiveViewHost(original, '10.0.0.5', '192.168.100.200');
    expect(SonyPropertyDataset.parse(moved, controlCodes: SimCameraState.controls.toSet()).liveViewUrl,
        'http://192.168.100.200:64321/liveview.jpg');
    expect(rewriteLiveViewHost(original, '10.9.9.9', '1.2.3.4'), original);
  });

  test('SSDP: the real discovery finds the simulated camera and accepts its description', () async {
    final sim = CameraSim(SimOptions(
      bind: InternetAddress('127.0.4.2'),
      httpPort: 0,
      ssdp: true,
      ssdpPort: 19001,
      ssdpAddresses: [InternetAddress('127.0.4.2')],
    ));
    await sim.start();
    final found = await SsdpDiscovery(
      port: 19001,
      allowLoopback: true,
      retries: 0,
      timeout: const Duration(seconds: 4),
      validate: SonyDescription.check,
    ).locate(cameraHost: '127.0.4.2', sourceAddress: '127.0.0.1');
    expect(found.path, '/dd.xml');
    expect(found.port, sim.httpPort);
    expect(sim.ssdp!.answered, 1);
    await sim.stop();
  });

  test('proxy records a real session, replay serves it again to the real driver', () async {
    final camera = CameraSim(SimOptions(bind: InternetAddress('127.0.5.1'), httpPort: 64321, fps: 30));
    await camera.start();
    final dir = await Directory.systemTemp.createTemp('camera-trace');
    final traceFile = File('${dir.path}/trace.jsonl');
    final relay = CameraRelay(cameraHost: '127.0.5.1', bind: InternetAddress('127.0.5.2'), trace: traceFile);
    await relay.start();

    Future<CameraSettings> viaDriver(String host, {required int frames}) async {
      final link = await SonyDriver(_NoGatt()).openLink(LinkEndpoint(
        descriptionUrl: Uri.parse('http://$host:64321/dd.xml'),
        locate: (h, s, c) async => throw StateError('known'),
        cancelled: Completer<void>().future,
        cancellation: Cancellation(),
      ));
      var got = 0;
      final sub = link.frames.listen((_) => got++);
      await link.open();
      await _until(() => got >= frames);
      final settings = link.settings;
      await sub.cancel();
      await link.close();
      return settings;
    }

    final live = await viaDriver('127.0.5.2', frames: 5);
    await relay.stop();
    await camera.stop();
    final lines = traceFile.readAsLinesSync();
    expect(lines.first, contains('"k":"meta"'));
    expect(lines.where((l) => l.contains('"op":${0x9209}')), isNotEmpty);
    expect(lines.where((l) => l.contains('"k":"lv"')).length, greaterThanOrEqualTo(5));

    final replay = CameraReplay(traceFile, bind: InternetAddress('127.0.5.3'));
    await replay.start();
    final again = await viaDriver('127.0.5.3', frames: 5);
    await replay.stop();
    expect(again.byKey(SettingKey.iso)!.value, live.byKey(SettingKey.iso)!.value);
    expect(again.byKey(SettingKey.shutter)!.value, live.byKey(SettingKey.shutter)!.value);
    expect(again.exposureMode, live.exposureMode);
    await dir.delete(recursive: true);
  });
}
