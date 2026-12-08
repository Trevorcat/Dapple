import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart';

import '../../core/camera_link.dart';
import '../../core/camera_settings.dart';
import '../../core/camera_driver.dart';
import 'ptp/sony_control.dart';
import 'ptp/sony_frame_metadata.dart';
import 'ptp/sony_liveview.dart';
import 'sony_settings.dart';
import 'sony_shutter.dart';
import '../../net/trace.dart';

/// The camera's touch space is 640 x 480 whatever the picture's shape: a
/// normalised image point maps straight onto it.
(int, int) sonyTouchOf(Offset point) => (
  (point.dx.clamp(0.0, 1.0) * 639).round(),
  (point.dy.clamp(0.0, 1.0) * 479).round(),
);

/// A frame never leaves the picture, whatever the camera reports at the edge.
Rect _inPicture(Rect r) => Rect.fromLTRB(
  r.left.clamp(0.0, 1.0),
  r.top.clamp(0.0, 1.0),
  r.right.clamp(0.0, 1.0),
  r.bottom.clamp(0.0, 1.0),
);

/// AF frames as normalised rectangles; status 2 = in focus (unverified on
/// hardware: taken from the camera's frame-state enumeration).
List<FocusFrame> sonyFocusFrames(SonyFrameMetadata m) => [
  for (final f in m.afFrames)
    FocusFrame(
      _inPicture(Rect.fromCenter(
        center: Offset(f.rect.x / f.rect.xDenominator, f.rect.y / f.rect.yDenominator),
        width: f.rect.w / f.rect.xDenominator,
        height: f.rect.h / f.rect.yDenominator,
      )),
      locked: f.status == 2,
    ),
];

/// A connected Sony camera: live view, properties and control commands over
/// one PTP/IP session.
class SonyCameraLink implements CameraLink {
  SonyCameraLink(
    this._view,
    this._endpoint, {
    this.timings = const ShutterTimings(),
  });

  final SonyLiveView _view;
  final LinkEndpoint _endpoint;
  final ShutterTimings timings;
  final _frames = StreamController<LiveFrame>.broadcast();
  StreamSubscription<SonyLiveViewFrame>? _sub;
  CameraSettings _settings = CameraSettings.empty;
  final _types = <SettingKey, int>{};
  bool _locked = false, _rejected = false;

  @override
  Stream<LiveFrame> get frames => _frames.stream;
  @override
  CameraSettings get settings => _settings;

  @override
  Future<void> open() async {
    _sub = _view.liveFrames.listen((f) {
      final focus = sonyFocusFrames(f.metadata);
      _locked = focus.any((x) => x.locked);
      if (!_frames.isClosed) _frames.add(LiveFrame(f.jpeg, focus));
    }, onError: (Object e) {
      if (!_frames.isClosed) _frames.addError(e);
    });
    final description = _endpoint.descriptionUrl ??
        await _endpoint.locate(
          _endpoint.cameraHost,
          _endpoint.sourceAddress,
          _endpoint.cancellation,
        );
    await _view.start(description);
    _read(_view.properties);
  }

  void _read(dynamic props) {
    if (props == null) return;
    _settings = SonySettings.parse(props);
    for (final e in SonySettings.codes.entries) {
      final p = props.byCode(e.value);
      if (p != null) _types[e.key] = p.type as int;
    }
  }

  @override
  Future<CameraSettings> refreshSettings() async {
    _read(await _view.refreshProperties());
    return _settings;
  }

  @override
  Future<void> setSetting(SettingKey key, int raw) async {
    final code = SonySettings.codes[key], type = _types[key];
    if (code == null || type == null) throw const SettingRefused();
    try {
      await _view.writeProperty(SonyPropertyWrite(code, type, raw));
    } on SonyControlRejected {
      throw const SettingRefused();
    }
  }

  Future<bool> _send(SonyControlCommand command) async {
    _rejected = false;
    try {
      await _view.control(command);
      return true;
    } catch (error) {
      _rejected = error is SonyControlRejected;
      if (kDebugMode) debugPrint('Sony control ${command.code} failed: ${error.runtimeType}');
      return false;
    }
  }

  ShutterSequence get _shutter => ShutterSequence(
    send: _send,
    rejected: () => _rejected,
    focusLocked: () => _locked,
    timings: timings,
  );

  @override
  Future<bool> halfPress() => _shutter.halfPress();

  @override
  Future<ShotOutcome> release({required bool fire, bool waitForFocus = true}) async {
    if (!fire) {
      await _shutter.cancel();
      return ShotOutcome.unknown;
    }
    return _shutter.shoot(waitForFocus: waitForFocus);
  }

  @override
  Future<bool> touchFocus(Offset point) {
    final (x, y) = sonyTouchOf(point);
    return _send(SonyControlCommand.remoteTouch(x, y));
  }

  @override
  Future<void> cancelTouch() async {
    await _send(SonyControlCommand.cancelTouch());
  }

  @override
  Future<bool> toggleRecord() async =>
      await _send(SonyControlCommand.recordDown()) &&
      await _send(SonyControlCommand.recordUp());

  @override
  Future<void> close() async {
    await _sub?.cancel().catchError((Object e, StackTrace st) => traceSwallowed('sony_link#2', e, st));
    try {
      await _view.dispose();
    } catch (e, st) {
      traceSwallowed('sony_link#1', e, st);
      /* transport teardown is best effort */
    }
    await _frames.close();
  }
}
