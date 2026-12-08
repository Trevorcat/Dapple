// End to end: simulated body -> real Sony driver -> viewfinder controller, and the
// simulated body's FTP push -> real receiver -> library ingest (tool/camera_sim).
import 'dart:async';
import 'dart:io';

import 'package:dapple/camera/core/camera_settings.dart';
import 'package:dapple/camera/net/local_network.dart';
import 'package:dapple/camera/net/network_platform.dart';
import 'package:dapple/camera/receiver/ftp_backend.dart';
import 'package:dapple/camera/receiver/local_ftp_backend.dart';
import 'package:dapple/camera/receiver/receiver.dart';
import 'package:dapple/camera/session/viewfinder_link.dart';
import 'package:dapple/camera/vendors/sony/ble/sony_gatt.dart';
import 'package:dapple/camera/vendors/sony/sony_driver.dart';
import 'package:dapple/camera/viewfinder/touch_map.dart';
import 'package:dapple/camera/viewfinder/viewfinder_controller.dart';
import 'package:dapple/camera/viewfinder/viewfinder_state.dart';
import 'package:dapple/models.dart';
import 'package:dapple/services/ftp_ingest.dart';
import 'package:flutter_test/flutter_test.dart';

import '../tool/camera_sim/camera_sim.dart';

class _NoGatt implements SonyGatt {
  @override
  Stream<Map<dynamic, dynamic>> get events => const Stream.empty();
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('no Bluetooth in the simulator');
}

class _Host implements FtpIngestHost {
  @override
  final photos = <String, Photo>{};
  @override
  bool get isDemo => false;
  @override
  bool get receiverPlatform => true;
  @override
  bool get desktopFiles => false;
  @override
  final settings = AppSettings();
  @override
  String get cameraName => 'ILCE-7RM5';
  @override
  bool isExcluded(String id) => false;
  @override
  void clearExclusion(String id) {}
  @override
  Photo register(Photo photo) => photos[photo.id] = photo;
  @override
  void notify() {}
  @override
  void changed() {}
  @override
  void photosAdded() {}
}

/// PTP/IP is always port 15740, so every test gets its own loopback address: a retry loop left
/// over from one test can never reach the next test's simulator.
var _next = 0;
String _host = '127.0.2.1';

Future<void> _until(bool Function() ok, {int seconds = 15, String what = 'condition'}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => HttpOverrides.global = null);

  late CameraSim sim;
  late Directory inbox;
  late LocalFtpBackend backend;
  late PhotoReceiver receiver;
  late FtpIngestCoordinator ingest;
  late _Host library;
  final events = <FtpEvent>[];
  ViewfinderController? controller;
  // Everything a test opened, closed in reverse by tearDown: each step bounded and run once, so one
  // slow or failed close can neither hang the file nor leak into the next test.
  final cleanups = <Future<void> Function()>[];

  Future<void> boot({SimShotFormat format = SimShotFormat.rawJpeg, int rawBytes = 200 * 1024, Duration? receiverTimeout}) async {
    _host = '127.0.2.${++_next}';
    inbox = await Directory.systemTemp.createTemp('camera-sim-inbox');
    cleanups.add(() async => inbox.deleteSync(recursive: true));
    backend = LocalFtpBackend(root: inbox, timeout: receiverTimeout ?? const Duration(seconds: 30));
    cleanups.add(() => backend.stop());
    await backend.start(port: 0, user: 'camera', pass: 'dapple-test');
    final port = (await backend.status()).port;
    receiver = PhotoReceiver(
      backend: backend,
      credentials: () => ReceiverCredentials(port, 'camera', 'dapple-test'),
      network: LocalNetwork(const DartNetworkPlatform()),
    );
    library = _Host();
    cleanups.add(() async => receiver.dispose());
    ingest = FtpIngestCoordinator(host: library, receiver: receiver)..attach(onError: (e) => fail('receiver: $e'));
    cleanups.add(() async => ingest.close());
    final sub = receiver.events.listen(events.add);
    cleanups.add(sub.cancel);
    sim = CameraSim(SimOptions(
      bind: InternetAddress(_host),
      httpPort: 0,
      fps: 10,
      rawBytes: rawBytes,
      shotFormat: format,
      ftp: FtpTarget('127.0.0.1', port, 'camera', 'dapple-test'),
    ));
    cleanups.add(() => sim.stop());
    await sim.start().timeout(const Duration(seconds: 5));
  }

  Future<ViewfinderController> viewfinder({ReconnectPolicy? reconnect}) async {
    final driver = SonyDriver(_NoGatt());
    final c = controller = ViewfinderController(
      ViewfinderDeps(
        openNetwork: (direct, cancelled) async => ViewfinderNetwork(
          sourceAddress: '127.0.0.1',
          cameraHost: _host,
          descriptionUrl: sim.descriptionUrl,
          release: () async {},
        ),
        openLink: driver.openLink,
        locate: (h, s, c) async => sim.descriptionUrl,
      ),
      reconnect: reconnect ?? const ReconnectPolicy(delays: [Duration(milliseconds: 100), Duration(milliseconds: 100)]),
      pollEvery: const Duration(milliseconds: 500),
    );
    cleanups.add(() async => c.dispose());
    await c.start().timeout(const Duration(seconds: 15));
    await _until(() => c.value.phase == ViewfinderPhase.streaming, what: 'streaming');
    return c;
  }

  tearDown(() async {
    controller = null;
    final run = cleanups.reversed.toList();
    cleanups.clear();
    for (final close in run) {
      try {
        await close().timeout(const Duration(seconds: 3));
      } catch (_) {
        // best effort: a close that fails or stalls must not take the next test down
      }
    }
    events.clear();
  });

  test('shutter -> FTP arrival -> library import (RAW+JPEG is one photo)', () async {
    await boot();
    final c = await viewfinder();
    expect(c.value.frameSize.width, 320);
    c.shoot();
    await _until(() => c.value.shots == 1, what: 'the shot to be confirmed');
    await _until(() => library.photos.length == 1 && library.photos.values.single.pairedJpeg != null, what: 'the library import');
    final photo = library.photos.values.single;
    expect(photo.name, 'DSC00001.ARW');
    expect(File(photo.path!).lengthSync(), 200 * 1024);
    expect(File(photo.pairedJpeg!).lengthSync(), greaterThan(1000));
    expect(sim.uploadFailures, isEmpty);
    expect(ingest.received, 2);
  });

  test('a link lost mid-file never publishes the file; the next shot does', () async {
    await boot(receiverTimeout: const Duration(seconds: 2));
    final c = await viewfinder();
    sim.faults
      ..ftpAbortAfterBytes = 1000
      ..ftpStall = const Duration(milliseconds: 3500);
    c.shoot();
    await _until(() => sim.uploadFailures.isNotEmpty, what: 'the aborted upload');
    await sim.uploadsIdle;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect([for (final p in library.photos.values) if (p.path != null) p.name], isEmpty, reason: 'only an interrupted placeholder may remain');
    expect(inbox.listSync().whereType<File>().where((f) => !f.path.split(Platform.pathSeparator).last.startsWith('.')), isEmpty);
    sim.faults.ftpAbortAfterBytes = null;
    await _until(() => !c.value.shooting, what: 'the first shot to finish');
    c.shoot();
    await _until(() => library.photos.values.any((p) => p.name == 'DSC00002.ARW' && p.pairedJpeg != null), what: 'the second shot to arrive');
  });

  test('KNOWN LIMITATION: a data connection closed cleanly mid-file is indistinguishable from a finished file', () async {
    await boot();
    final c = await viewfinder();
    sim.faults
      ..ftpAbortAfterBytes = 1000
      ..ftpAbortLosesLink = false;
    c.shoot();
    await _until(() => library.photos.values.any((p) => p.name == 'DSC00001.JPG' && p.path != null), what: 'the truncated JPEG');
    // Plain FTP has no length: the receiver publishes what it got. If this ever fails because the
    // receiver learned to reject it (for example by checking the JPEG end marker), delete the test.
    expect(File(library.photos.values.first.path!).lengthSync(), 1000);
  });

  test('the control connection dropping after the JPEG leaves a JPEG-only photo and the next shot reconnects', () async {
    await boot();
    final c = await viewfinder();
    sim.faults.ftpDropControlAfterFirst = true;
    c.shoot();
    await _until(() => library.photos.values.any((p) => p.name == 'DSC00001.JPG' && p.path != null), what: 'the JPEG');
    sim.faults.ftpDropControlAfterFirst = false;
    await _until(() => !c.value.shooting);
    c.shoot();
    await _until(() => library.photos.values.any((p) => p.name == 'DSC00002.ARW' && p.path != null), seconds: 15, what: 'the next shot');
  });

  test('a slow link reports progress while the file arrives', () async {
    await boot(format: SimShotFormat.raw, rawBytes: 160 * 1024);
    sim.faults.ftpChunkDelay = const Duration(milliseconds: 30);
    final c = await viewfinder();
    c.shoot();
    await _until(() => events.any((e) => e.type == 'progress'), what: 'a progress event');
    await _until(() => library.photos.values.any((p) => p.name == 'DSC00001.ARW'), what: 'the file');
  });

  test('a connection drop reconnects by itself and the picture comes back', () async {
    await boot();
    final c = await viewfinder();
    final phases = <ViewfinderPhase>[];
    c.addListener(() => phases.add(c.value.phase));
    sim.dropConnections();
    await _until(() => phases.contains(ViewfinderPhase.reconnecting), what: 'reconnecting');
    await _until(() => c.value.phase == ViewfinderPhase.streaming && sim.ptp.connections >= 2, what: 'streaming again');
    expect(c.value.message, isNull);
  });

  test('a busy camera answers a setting change with one plain line', () async {
    await boot();
    final c = await viewfinder();
    sim.faults.busyProps.add(SimCode.iso);
    await c.setSetting(SettingKey.iso, 800).timeout(const Duration(seconds: 15));
    await _until(() => c.value.message != null, what: 'the message');
    expect(c.value.phase, ViewfinderPhase.streaming);
    expect(sim.state.prop(SimCode.iso)!.value, 400);
  });

}
