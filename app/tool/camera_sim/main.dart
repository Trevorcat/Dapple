import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'camera_sim.dart';
import 'relay.dart';

const _usage = '''
Sony camera simulator for Dapple (PTP/IP + UPnP + live view + FTP push).

  dart run tool/camera_sim/main.dart [sim] [options]       simulate a body
  dart run tool/camera_sim/main.dart proxy --camera=IP --record=trace.jsonl [--bind=ADDR]
  dart run tool/camera_sim/main.dart replay trace.jsonl [--bind=ADDR] [--ssdp]

sim options
  --bind=ADDR            listen address (default 0.0.0.0)
  --ptp-port=N           default 15740        --http-port=N  default 64321
  --ssdp                 answer SSDP M-SEARCH on every LAN interface (port --ssdp-port, default 1900)
  --fps=N                live-view frames per second (default 20)
  --mode=M|P|A|S         exposure mode at start (default A)
  --enum-style=wide|narrow   uint32 (newer bodies) or uint16 enumerations (default wide)
  --vendor-version=N     SDIO vendor code version, 300 or 310 (default 310)
  --ftp=HOST:PORT --ftp-user=U --ftp-pass=P [--ftp-dir=D]   push every shot to Dapple's receiver
  --shot-format=jpeg|raw+jpeg|raw   (default raw+jpeg)   --raw-bytes=N   size of the fake RAW (default 2 MiB)
  --auto-shot=SECONDS    take a picture by itself every N seconds
  --pairing              the description announces Wi-Fi pairing as necessary
fault injection
  --drop-after=SECONDS [--drop-repeat]   drop all connections N s after the first PTP session
  --delay-ms=N           hold back every PTP response
  --refuse-prop=a,b      iso,shutter,aperture,wb,focus,drive,format,expcomp: answer access denied
  --busy-prop=a,b        same, answer Device Busy      --busy-ops=N  next N operations answer Device Busy
  --shutter-fails        S1/S2/one-shot press is answered OK but the vendor event reports failure
  --af-lock-ms=N|never   autofocus lock time (default 300)
  --lv-drop-after-frames=N   the live-view stream ends after N frames
  --ftp-slow-ms=N        pause between 16 KiB chunks     --ftp-abort-after-bytes=N  cut each file short (Wi-Fi lost: silent for 30 s, then dropped)
  --ftp-abort-clean      with the above: close only the data connection, as a finished file would
  --ftp-drop-control     drop the FTP control connection after the first file of a shot
console commands: shoot | drop | status | set NAME VALUE | quit''';

const _propCodes = {
  'iso': SimCode.iso,
  'shutter': SimCode.shutter,
  'aperture': SimCode.aperture,
  'wb': SimCode.whiteBalance,
  'focus': SimCode.focusMode,
  'drive': SimCode.driveMode,
  'format': SimCode.fileFormat,
  'expcomp': SimCode.exposureComp,
};

Map<String, String> _flags(List<String> args) => {
  for (final a in args.where((a) => a.startsWith('--')))
    a.substring(2).split('=').first: a.contains('=') ? a.substring(a.indexOf('=') + 1) : 'true',
};

Future<List<InternetAddress>> _lanAddresses() async => [
  for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4))
    for (final a in i.addresses)
      if (!a.isLoopback && !a.isLinkLocal) a,
];

Future<void> main(List<String> args) async {
  if (args.contains('--help') || args.contains('-h')) {
    stdout.writeln(_usage);
    return;
  }
  final mode = args.isNotEmpty && !args.first.startsWith('--') ? args.first : 'sim';
  final f = _flags(args);
  void log(String s) => stdout.writeln('[sim ${DateTime.now().toIso8601String().substring(11, 23)}] $s');
  final bind = InternetAddress(f['bind'] ?? '0.0.0.0');
  if (mode == 'proxy') {
    final camera = f['camera'];
    if (camera == null) {
      stderr.writeln('proxy needs --camera=IP');
      exitCode = 64;
      return;
    }
    final relay = CameraRelay(
      cameraHost: camera,
      bind: bind,
      trace: File(f['record'] ?? 'camera_trace.jsonl'),
      ssdpAddresses: f.containsKey('no-ssdp') ? const [] : await _lanAddresses(),
      log: log,
    );
    await relay.start();
    await _consoleUntilQuit(relay.stop, (_) async => log('commands: quit'));
    return;
  }
  if (mode == 'replay') {
    final path = args.skip(1).firstWhere((a) => !a.startsWith('--'), orElse: () => '');
    if (path.isEmpty) {
      stderr.writeln('replay needs a trace file');
      exitCode = 64;
      return;
    }
    final replay = CameraReplay(File(path), bind: bind, ssdpAddresses: f.containsKey('ssdp') ? await _lanAddresses() : const [], log: log);
    await replay.start();
    await _consoleUntilQuit(replay.stop, (_) async => log('commands: quit'));
    return;
  }

  final faults = SimFaults()
    ..dropAfter = f['drop-after'] == null ? null : Duration(milliseconds: (double.parse(f['drop-after']!) * 1000).round())
    ..dropRepeat = f.containsKey('drop-repeat')
    ..responseDelay = Duration(milliseconds: int.tryParse(f['delay-ms'] ?? '') ?? 0)
    ..busyOps = int.tryParse(f['busy-ops'] ?? '') ?? 0
    ..shutterFails = f.containsKey('shutter-fails')
    ..afLockAfter = f['af-lock-ms'] == 'never' ? null : Duration(milliseconds: int.tryParse(f['af-lock-ms'] ?? '') ?? 300)
    ..liveViewDropAfterFrames = int.tryParse(f['lv-drop-after-frames'] ?? '')
    ..ftpChunkDelay = Duration(milliseconds: int.tryParse(f['ftp-slow-ms'] ?? '') ?? 0)
    ..ftpAbortAfterBytes = int.tryParse(f['ftp-abort-after-bytes'] ?? '')
    ..ftpAbortLosesLink = !f.containsKey('ftp-abort-clean')
    ..ftpDropControlAfterFirst = f.containsKey('ftp-drop-control')
    ..requirePairing = f.containsKey('pairing');
  for (final n in (f['refuse-prop'] ?? '').split(',').where((s) => s.isNotEmpty)) {
    faults.refuseProps.add(_propCodes[n] ?? (throw ArgumentError('unknown property $n')));
  }
  for (final n in (f['busy-prop'] ?? '').split(',').where((s) => s.isNotEmpty)) {
    faults.busyProps.add(_propCodes[n] ?? (throw ArgumentError('unknown property $n')));
  }
  FtpTarget? ftp;
  if (f['ftp'] != null) {
    final parts = f['ftp']!.split(':');
    ftp = FtpTarget(parts.first, int.parse(parts.length > 1 ? parts[1] : '2121'), f['ftp-user'] ?? 'camera', f['ftp-pass'] ?? 'dapple', directory: f['ftp-dir'] ?? '');
  }
  final sim = CameraSim(
    SimOptions(
      bind: bind,
      ptpPort: int.tryParse(f['ptp-port'] ?? '') ?? 15740,
      httpPort: int.tryParse(f['http-port'] ?? '') ?? 64321,
      ssdpPort: int.tryParse(f['ssdp-port'] ?? '') ?? 1900,
      ssdp: f.containsKey('ssdp'),
      ssdpAddresses: f.containsKey('ssdp') ? await _lanAddresses() : const [],
      fps: int.tryParse(f['fps'] ?? '') ?? 20,
      exposureMode: f['mode'] ?? 'A',
      enumStyle: f['enum-style'] == 'narrow' ? SimEnumStyle.narrow : SimEnumStyle.wide,
      vendorVersion: int.tryParse(f['vendor-version'] ?? '') ?? 310,
      ftp: ftp,
      shotFormat: switch (f['shot-format']) {
        'jpeg' => SimShotFormat.jpeg,
        'raw' => SimShotFormat.raw,
        _ => SimShotFormat.rawJpeg,
      },
      rawBytes: int.tryParse(f['raw-bytes'] ?? '') ?? 2 * 1024 * 1024,
      autoShot: f['auto-shot'] == null ? null : Duration(milliseconds: (double.parse(f['auto-shot']!) * 1000).round()),
    ),
    faults: faults,
    log: log,
  );
  await sim.start();
  for (final a in await _lanAddresses()) {
    log('LAN address ${a.address}: description http://${a.address}:${sim.httpPort}/dd.xml');
  }
  await _consoleUntilQuit(sim.stop, (line) async {
    final w = line.trim().split(RegExp(r'\s+'));
    switch (w.first) {
      case 'shoot':
        sim.shoot();
      case 'drop':
        sim.dropConnections();
      case 'status':
        log('shots=${sim.state.shots} sessions=${sim.ptp.connections} lvStreams=${sim.http.streamsOpened} uploaded=${sim.uploaded.length} failed=${sim.uploadFailures.length}');
      case 'set' when w.length == 3 && _propCodes.containsKey(w[1]):
        final p = sim.state.prop(_propCodes[w[1]]!)!;
        p.value = int.parse(w[2]);
        sim.state.applyModeDependencies();
        sim.ptp.emitEvent(0xc203, [p.code]);
      case '':
        break;
      default:
        log('commands: shoot | drop | status | set NAME VALUE | quit');
    }
  });
}

Future<void> _consoleUntilQuit(Future<void> Function() stop, Future<void> Function(String line) command) async {
  final done = Completer<void>();
  ProcessSignal.sigint.watch().listen((_) {
    if (!done.isCompleted) done.complete();
  });
  stdin.transform(utf8.decoder).transform(const LineSplitter()).listen((line) async {
    if (line.trim() == 'quit') {
      if (!done.isCompleted) done.complete();
    } else {
      await command(line);
    }
  }, onDone: () {
    // stdin closed (run as a service): keep serving until interrupted
  });
  await done.future;
  await stop();
}
