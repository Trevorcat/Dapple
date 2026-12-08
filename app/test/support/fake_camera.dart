import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'dart:ui';

import 'package:dapple/camera/core/camera_driver.dart';
import 'package:dapple/camera/core/camera_link.dart';
import 'package:dapple/camera/core/camera_settings.dart';
import 'package:dapple/camera/core/capabilities.dart';
import 'package:dapple/camera/net/upnp_xml.dart';
import 'package:dapple/camera/session/viewfinder_link.dart';
import 'package:dapple/camera/viewfinder/touch_map.dart';
import 'package:dapple/camera/viewfinder/viewfinder_controller.dart';

/// A brand-neutral settings table, for the controller and every widget test.
CameraSettings fakeSettings({
  String shutter = '1/250',
  String iso = '400',
  bool movie = false,
  bool recording = false,
  bool shutterWritable = true,
  String mode = 'A',
  String focus = 'AF-S',
  List<CameraSetting> extra = const [],
}) {
  CameraSetting s(SettingKey key, int raw, String value, List<String> names,
      {bool writable = true, String? reason}) {
    return CameraSetting(
      key: key,
      label: SettingLabels.titles[key]!,
      raw: raw,
      value: value,
      options: [for (var i = 0; i < names.length; i++) SettingOption(i, names[i])],
      writable: writable,
      reason: writable ? null : (reason ?? '当前拍摄模式下由相机控制'),
    );
  }

  const shutters = ['1/125', '1/160', '1/200', '1/250', '1/320', '0.5"'];
  const isos = ['AUTO', '100', '200', '400', '800', '1600'];
  return CameraSettings(
    items: [
      s(SettingKey.shutter, shutters.indexOf(shutter), shutter, shutters, writable: shutterWritable),
      s(SettingKey.aperture, 0, 'F2.8', ['F2.8', 'F4', 'F5.6', 'F8', 'F11']),
      s(SettingKey.iso, isos.indexOf(iso), iso, isos),
      s(SettingKey.exposureComp, 1, '+0.7', ['0.0', '+0.7', '+1.0'], writable: false, reason: '由机身拨盘控制'),
      s(SettingKey.whiteBalance, 0, '自动', ['自动', '日光', '阴天', '白炽灯', '5500K']),
      s(SettingKey.focusMode, 1, focus, ['MF', 'AF-S', 'AF-C']),
      s(SettingKey.driveMode, 0, '单拍', ['单拍', '连拍'], writable: false),
      s(SettingKey.fileFormat, 1, 'RAW', ['JPEG', 'RAW', 'RAW + JPEG']),
      ...extra,
    ],
    exposureMode: mode,
    isMovie: movie,
    recording: recording,
    batteryPercent: 76,
    shotsRemaining: 1234,
  );
}

/// A camera link with no hardware: records every command in order.
class FakeLink implements CameraLink {
  FakeLink({CameraSettings? settings}) : _settings = settings ?? fakeSettings();
  final source = StreamController<LiveFrame>.broadcast();
  final log = <String>[];
  CameraSettings _settings;
  /// Hold a command until the test completes the gate (a slow camera).
  Completer<void>? halfGate, shootGate;
  Object? writeError;
  bool commandsFail = false, closed = false, opened = false;
  ShotOutcome outcome = ShotOutcome.fired;

  /// The frame a half press produces: the camera locks focus at the centre.
  Future<LiveFrame> lockedFrame({Offset at = const Offset(.5, .5)}) => fakeFrame(
    focus: [FocusFrame(Rect.fromCenter(center: at, width: .12, height: .16), locked: true)],
  );

  /// What the camera reports after a write: null keeps the old value.
  CameraSettings Function(SettingKey key, int raw)? onWrite;

  @override
  Stream<LiveFrame> get frames => source.stream;
  @override
  CameraSettings get settings => _settings;
  set settings(CameraSettings v) => _settings = v;
  @override
  Future<void> open() async => opened = true;
  @override
  Future<CameraSettings> refreshSettings() async {
    log.add('refresh');
    return _settings;
  }

  @override
  Future<void> setSetting(SettingKey key, int raw) async {
    log.add('set ${key.name} $raw');
    if (writeError != null) throw writeError!;
    if (onWrite != null) _settings = onWrite!(key, raw);
  }

  @override
  Future<bool> halfPress() async {
    log.add('half');
    await halfGate?.future;
    return !commandsFail;
  }

  @override
  Future<ShotOutcome> release({required bool fire, bool waitForFocus = true}) async {
    log.add(fire ? 'shoot${waitForFocus ? '' : ' mf'}' : 'cancel');
    if (fire) await shootGate?.future;
    return fire ? outcome : ShotOutcome.unknown;
  }

  @override
  Future<bool> touchFocus(Offset point) async {
    log.add('touch ${point.dx.toStringAsFixed(2)},${point.dy.toStringAsFixed(2)}');
    return !commandsFail;
  }

  @override
  Future<void> cancelTouch() async => log.add('untouch');
  @override
  Future<bool> toggleRecord() async {
    log.add('record');
    return !commandsFail;
  }

  @override
  Future<void> close() async {
    closed = true;
    await source.close();
  }
}

/// A complete driver with nothing behind it: proves the session, the viewfinder
/// and every screen run on the generic interface alone.
class FakeCameraDriver implements CameraDriver {
  FakeCameraDriver({
    this.id = 'fake',
    this.displayName = 'Fakeflex',
    this.capabilities = const CameraCapabilities(
      settable: {SettingKey.shutter, SettingKey.aperture, SettingKey.iso, SettingKey.whiteBalance, SettingKey.focusMode},
      readable: {SettingKey.shutter, SettingKey.aperture, SettingKey.iso, SettingKey.exposureComp, SettingKey.whiteBalance, SettingKey.focusMode, SettingKey.driveMode},
      halfPress: true,
      touchFocus: true,
      movie: true,
      liveView: true,
      autoTransfer: true,
      wifiModes: {WifiMode.cameraJoinsPhone},
    ),
    List<CameraSlot>? slots,
  }) : slots = slots ?? const [CameraSlot(1, ''), CameraSlot(2, 'Studio')];
  @override
  final String id, displayName;
  @override
  final CameraCapabilities capabilities;
  @override
  List<CameraSlot> slots;
  final _changes = StreamController<void>.broadcast();
  bool isPaired = false;

  /// Failure injection: scanning / disposing throws; [marker] is what this
  /// brand's description check looks for in the UPnP xml (null: accepts all).
  Object? scanError, disposeError;
  String? marker;
  bool disposed = false;
  final openedWith = <LinkEndpoint>[];

  /// When set, pairing waits for it (the "confirm on the camera" step).
  Completer<void>? pairGate;
  DriverPhase _phase = DriverPhase.disconnected;
  final links = <FakeLink>[];
  final writes = <ReceiverTarget>[];

  @override
  ImportGuide? importGuide;
  @override
  List<SetupStep> get setupSteps => const [
    SetupStep('find', '找到相机'),
    SetupStep('pair', '配对'),
    SetupStep('done', '完成'),
  ];
  @override
  DescriptionCheck get descriptionCheck => (base, xml) {
    if (marker != null && !xml.contains(marker!)) throw FormatException('not a $displayName');
  };
  @override
  Stream<void> get changes => _changes.stream;
  @override
  DriverPhase get phase => _phase;
  @override
  bool get paired => isPaired;
  @override
  Future<List<CameraDevice>> scan() async {
    if (scanError != null) throw scanError!;
    return [CameraDevice(id == 'fake' ? 'fake-1' : '$id-1', 'FX-100', driverId: id)];
  }
  @override
  Future<void> pair(CameraDevice device, {required bool previouslyPaired}) async {
    if (pairGate != null) {
      _phase = DriverPhase.pairing;
      _changes.add(null);
      await pairGate!.future;
    }
    isPaired = true;
    _phase = DriverPhase.paired;
    _changes.add(null);
  }

  @override
  Future<void> disconnect() async {
    isPaired = false;
    _phase = DriverPhase.disconnected;
    _changes.add(null);
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await _changes.close();
    if (disposeError != null) throw disposeError!;
  }
  @override
  Future<String?> networkIdentity() async => null;
  @override
  Future<void> prepareNetworkControl() async {}
  @override
  Future<void> configureAccessPoint({required String ssid, required String password}) async {}
  @override
  Future<void> writeReceiver(ReceiverTarget target) async => writes.add(target);
  @override
  Future<CameraAccessPoint> cameraAccessPoint({required Future<void> cancelled}) async =>
      const CameraAccessPoint(ssid: 'FX-AP', password: 'secret');
  @override
  Future<CameraLink> openLink(LinkEndpoint endpoint) async {
    openedWith.add(endpoint);
    final link = FakeLink();
    links.add(link);
    return link;
  }
}

/// Wires a controller to [FakeLink]s; each (re)connect gets the next link.
class Rig {
  Rig({
    this.reconnectDelays = const [Duration(milliseconds: 5), Duration(milliseconds: 5)],
    this.settings,
  });
  final List<Duration> reconnectDelays;
  final CameraSettings? settings;
  final links = <FakeLink>[];
  int networkOpens = 0, networkCloses = 0;
  Object? networkError;

  /// Holds the next network preparation (a slow connection).
  Completer<void>? networkGate;
  final lost = StreamController<void>.broadcast();

  FakeLink get link => links.last;

  late final ViewfinderController controller = ViewfinderController(
    ViewfinderDeps(
      openNetwork: (direct, cancelled) async {
        networkOpens++;
        final gate = networkGate;
        networkGate = null;
        if (gate != null) await gate.future;
        if (networkError != null) throw networkError!;
        return ViewfinderNetwork(
          sourceAddress: '192.168.1.2',
          cameraHost: '192.168.1.3',
          descriptionUrl: Uri.parse('http://192.168.1.3:64321/dd.xml'),
          networkLost: lost.stream,
          release: () async => networkCloses++,
        );
      },
      openLink: (endpoint) async {
        final l = FakeLink(settings: links.isEmpty ? settings : null);
        links.add(l);
        return l;
      },
      locate: (host, source, c) async => Uri.parse('http://${host ?? '192.168.1.3'}:64321/dd.xml'),
    ),
    reconnect: ReconnectPolicy(delays: reconnectDelays),
    pollEvery: const Duration(seconds: 1),
    settle: Duration.zero,
  );

  Future<void> until(bool Function() test, {int ms = 3000}) async {
    final end = DateTime.now().add(Duration(milliseconds: ms));
    while (!test() && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    if (!test()) throw StateError('condition not reached; state ${controller.value.phase}');
  }
}

/// A landscape-like picture (sky, sun, hills) so a screenshot shows the
/// picture's orientation and fit.
Future<Uint8List> scenePicture(int w, int h) async {
  final rec = ui.PictureRecorder();
  final canvas = Canvas(rec);
  final rect = Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble());
  canvas.drawRect(rect, Paint()..shader = ui.Gradient.linear(Offset.zero, Offset(0, h * .7), const [Color(0xFF3A5F8F), Color(0xFFF2B27A)]));
  canvas.drawCircle(Offset(w * .72, h * .55), h * .08, Paint()..color = const Color(0xFFFFE9B0));
  final hills = Path()
    ..moveTo(0, h * .75)
    ..quadraticBezierTo(w * .25, h * .55, w * .5, h * .72)
    ..quadraticBezierTo(w * .75, h * .88, w.toDouble(), h * .66)
    ..lineTo(w.toDouble(), h.toDouble())
    ..lineTo(0, h.toDouble())
    ..close();
  canvas.drawPath(hills, Paint()..color = const Color(0xFF1F2A33));
  final image = await rec.endRecording().toImage(w, h);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

Future<LiveFrame> fakeFrame({int w = 600, int h = 400, List<FocusFrame> focus = const []}) async =>
    LiveFrame(await scenePicture(w, h), focus);
