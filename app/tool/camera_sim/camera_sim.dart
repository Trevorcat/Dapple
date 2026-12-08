import 'dart:async';
import 'dart:io';

import 'faults.dart';
import 'ftp_push.dart';
import 'http_server.dart';
import 'jpeg.dart';
import 'ptp_server.dart';
import 'sim_frames.dart';
import 'sim_state.dart';
import 'ssdp_responder.dart';

export 'faults.dart';
export 'ftp_push.dart' show FtpTarget;
export 'sim_state.dart' show SimCameraState, SimCode, SimEnumStyle;

/// What a shot writes to the card (and therefore uploads over FTP).
enum SimShotFormat { jpeg, rawJpeg, raw }

class SimOptions {
  SimOptions({
    InternetAddress? bind,
    this.ptpPort = 15740,
    this.httpPort = 64321,
    this.ssdpPort = 1900,
    this.ssdp = false,
    this.ssdpAddresses = const [],
    this.fps = 20,
    this.enumStyle = SimEnumStyle.wide,
    this.vendorVersion = 310,
    this.exposureMode = 'A',
    this.ftp,
    this.shotFormat = SimShotFormat.rawJpeg,
    this.rawBytes = 2 * 1024 * 1024,
    this.autoShot,
    this.verbose = false,
  }) : bind = bind ?? InternetAddress.anyIPv4;

  /// Where PTP/IP and HTTP listen.
  final InternetAddress bind;
  final int ptpPort, httpPort, ssdpPort, fps, vendorVersion, rawBytes;

  /// Answer SSDP on [ssdpAddresses] (one socket per address).
  final bool ssdp;
  final List<InternetAddress> ssdpAddresses;
  final SimEnumStyle enumStyle;
  final String exposureMode;

  /// Where shots are pushed; null = no FTP.
  final FtpTarget? ftp;
  final SimShotFormat shotFormat;

  /// Take a picture by itself at this interval (null = only on the shutter).
  final Duration? autoShot;
  final bool verbose;
}

/// The whole simulated body: PTP/IP, HTTP (description + live view), SSDP and
/// the FTP client that pushes shots, over one [SimCameraState].
class CameraSim {
  CameraSim(this.options, {SimFaults? faults, SimCameraState? state, void Function(String line)? log})
    : faults = faults ?? SimFaults(),
      state = state ??
          SimCameraState(
            enumStyle: options.enumStyle,
            vendorVersion: options.vendorVersion,
            exposureMode: options.exposureMode,
          ),
      _log = log ?? ((_) {});

  final SimOptions options;
  final SimFaults faults;
  final SimCameraState state;
  final void Function(String line) _log;

  late final SimHttpServer http = SimHttpServer(state, faults, fps: options.fps);
  late final SimPtpServer ptp = SimPtpServer(
    state,
    faults,
    liveViewUrl: (host) => http.liveViewUrl(host),
    onShot: _onShot,
    trace: _log,
  );
  SimSsdpResponder? ssdp;
  SimFtpClient? _ftp;
  Timer? _auto;
  Future<void> _uploads = Future.value();

  /// Shots whose upload finished or failed (tests wait on these).
  final uploaded = <String>[], uploadFailures = <String>[];

  int get ptpPort => ptp.port;
  int get httpPort => http.port;
  Uri get descriptionUrl => Uri(scheme: 'http', host: _host, port: httpPort, path: '/dd.xml');
  String get _host => options.bind.address == '0.0.0.0' ? '127.0.0.1' : options.bind.address;

  Future<void> start() async {
    ptp.objectSource = (handle) =>
        handle == 0xffffc001 ? SimJpeg.testFrame(state.shots, width: 640, height: 480) : SimFrames.frame(SimJpeg.testFrame(0));
    await http.start(options.bind, options.httpPort);
    await ptp.start(options.bind, options.ptpPort);
    if (options.ssdp) {
      ssdp = SimSsdpResponder(state, httpPort: http.port, port: options.ssdpPort);
      await ssdp!.start(options.ssdpAddresses);
    }
    final every = options.autoShot;
    if (every != null) _auto = Timer.periodic(every, (_) => shoot());
    _log('camera simulator up: ptp ${ptp.port} http ${http.port}${options.ssdp ? ' ssdp ${options.ssdpPort}' : ''}');
  }

  Future<void> stop() async {
    _auto?.cancel();
    await ssdp?.stop();
    await ptp.stop();
    await http.stop();
    await _ftp?.close();
    await _uploads.catchError((Object _) {});
  }

  /// A shutter press from the CLI.
  void shoot() => ptp.shoot();

  /// Wi-Fi drop: closes PTP and live-view connections.
  void dropConnections() {
    ptp.dropConnections();
    http.dropStreams();
  }

  void _onShot(int number) {
    final target = options.ftp;
    if (target == null) return;
    final name = state.shotName(number);
    final files = <FtpUpload>[
      if (options.shotFormat != SimShotFormat.raw)
        FtpUpload('$name.JPG', SimJpeg.testFrame(number, width: 640, height: 480)),
      if (options.shotFormat != SimShotFormat.jpeg) FtpUpload('$name.ARW', simRawBytes(number, options.rawBytes)),
    ];
    _uploads = _uploads.then((_) async {
      try {
        _ftp ??= SimFtpClient(target, faults, trace: _log);
        await _ftp!.uploadShot(files);
        uploaded.addAll(_ftp!.completed.where((n) => !uploaded.contains(n)));
        uploadFailures.addAll(_ftp!.failed.where((n) => !uploadFailures.contains(n)));
        if (!_ftp!.connected) _ftp = null;
      } catch (e) {
        _log('ftp upload of $name failed: $e');
        uploadFailures.add(name);
        await _ftp?.close();
        _ftp = null;
      }
    });
  }

  /// Completes when the queued uploads are done.
  Future<void> get uploadsIdle => _uploads;

}
