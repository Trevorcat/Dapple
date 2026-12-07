import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import '../camera_failure.dart';
import '../link/viewfinder_link.dart';
import '../net/cancellation.dart';
import '../sony/ptp/sony_control.dart';
import '../sony/ptp/sony_liveview.dart';
import 'camera_settings.dart';
import 'shutter_sequence.dart';
import 'touch_map.dart';
import '../sony/ptp/sony_frame_metadata.dart';
import 'viewfinder_attempt.dart';
import 'viewfinder_state.dart';

/// Everything the controller needs from the outside, injectable for tests.
class ViewfinderDeps {
  const ViewfinderDeps({
    required this.openNetwork,
    required this.createView,
    required this.findDescription,
  });
  final Future<ViewfinderNetwork> Function(bool direct, Future<void> cancelled)
  openNetwork;
  final SonyLiveView Function(Future<void> cancelled) createView;
  final Future<Uri> Function(String? host, String? source, Cancellation c)
  findDescription;
}

/// The one object the viewfinder page uses: state in, commands out.
class ViewfinderController extends ChangeNotifier
    implements ValueListenable<ViewfinderState> {
  ViewfinderController(
    this._deps, {
    this.direct = false,
    this.reconnect = const ReconnectPolicy(),
    this.timings = const ShutterTimings(),
    this.pollEvery = const Duration(seconds: 2),
    this.settle = const Duration(milliseconds: 150),
  });

  final ViewfinderDeps _deps;
  final bool direct;
  final ReconnectPolicy reconnect;
  final ShutterTimings timings;
  final Duration pollEvery, settle;

  ViewfinderState _state = const ViewfinderState();
  @override
  ViewfinderState get value => _state;

  ViewfinderAttempt? _attempt;
  Timer? _tick;
  int _generation = 0, _retries = 0, _ticks = 0;
  bool _disposed = false, _streamedOnce = false;
  DateTime? _recordStart;
  Future<void> _teardown = Future<void>.value();

  void _set(ViewfinderState next) {
    if (_disposed) return;
    final old = _state.frame;
    _state = next;
    if (old != null && !identical(old, next.frame)) {
      // One frame later: the widgets that painted it have rebuilt by then.
      SchedulerBinding.instance.addPostFrameCallback((_) => old.dispose());
    }
    notifyListeners();
  }

  bool _current(ViewfinderAttempt a) => !_disposed && identical(_attempt, a);

  // ------------------------------------------------------------ lifecycle
  Future<void> start() async {
    final generation = ++_generation;
    _retries = 0;
    _streamedOnce = false;
    await _begin(generation, keepFrame: false);
  }

  Future<void> _begin(int generation, {required bool keepFrame}) async {
    final old = _attempt;
    _attempt = null;
    _teardown = Future.wait([_teardown, if (old != null) old.close()]).then((_) {});
    await _teardown;
    if (_disposed || generation != _generation) return;
    final cancelled = Completer<void>();
    final attempt = ViewfinderAttempt(cancelled);
    _attempt = attempt;
    _set(_state.copyWith(
      phase: keepFrame ? ViewfinderPhase.reconnecting : ViewfinderPhase.connecting,
      clearFrame: !keepFrame,
      focusFrames: keepFrame ? null : const [],
      clearMessage: true,
      halfPressed: false,
      shooting: false,
      clearTouch: true,
    ));
    var stage = 'network';
    try {
      final network = await Future.any<ViewfinderNetwork>([
        _deps.openNetwork(direct, cancelled.future).then((n) async {
          if (!_current(attempt) || cancelled.isCompleted) {
            await n.close();
            throw StateError('cancelled');
          }
          return n;
        }),
        cancelled.future.then<ViewfinderNetwork>((_) => throw StateError('cancelled')),
      ]);
      attempt.network = network;
      attempt.networkLost = network.networkLost.listen(
        (_) => _dropped(attempt, '相机 Wi-Fi 已断开'),
      );
      stage = 'discovery';
      final description = network.descriptionUrl ??
          await _deps.findDescription(
            network.cameraHost,
            network.sourceAddress,
            attempt.cancellation,
          );
      if (!_current(attempt)) return;
      stage = 'liveview';
      final view = _deps.createView(cancelled.future);
      attempt.view = view;
      attempt.frames = view.liveFrames.listen(
        (f) => _queueFrame(attempt, f),
        onError: (Object _) => _dropped(attempt, '取景连接中断'),
      );
      await view.start(description);
      if (!_current(attempt) || attempt.closing) return;
      attempt.ready = true;
      final props = view.properties;
      _set(_state.copyWith(
        settings: props == null ? null : CameraSettings.fromDataset(props),
        phase: _state.live ? null : ViewfinderPhase.waitingForFrame,
      ));
      _tick ??= Timer.periodic(const Duration(seconds: 1), (_) => _onTick());
    } catch (error) {
      if (!_current(attempt)) return;
      final message = error is SonyPreparationFailure
          ? error.userMessage
          : stage == 'discovery'
          ? '没找到相机'
          : '相机画面没有传过来';
      debugPrint('Viewfinder stage=$stage error=${error.runtimeType}');
      _fail(attempt, message);
    }
  }

  void _fail(ViewfinderAttempt attempt, String message) {
    if (!_current(attempt)) return;
    _tick?.cancel();
    _tick = null;
    _attempt = null;
    _teardown = Future.wait([_teardown, attempt.close()]).then((_) {});
    _set(_state.copyWith(
      phase: ViewfinderPhase.failed,
      message: message,
      clearFrame: true,
      focusFrames: const [],
      halfPressed: false,
      shooting: false,
      clearTouch: true,
      clearRecord: true,
    ));
  }

  /// The stream or the network dropped: retry a bounded number of times when
  /// the picture had been flowing, else fail.
  void _dropped(ViewfinderAttempt attempt, String message) {
    if (!_current(attempt)) return;
    final delay = _streamedOnce ? reconnect.delayFor(_retries) : null;
    if (delay == null) return _fail(attempt, message);
    final generation = _generation;
    _retries++;
    _set(_state.copyWith(
      phase: ViewfinderPhase.reconnecting,
      reconnectAttempt: _retries,
      halfPressed: false,
      shooting: false,
    ));
    _attempt = null;
    _teardown = Future.wait([_teardown, attempt.close()]).then((_) {});
    unawaited(Future<void>.delayed(delay).then((_) async {
      if (_disposed || generation != _generation) return;
      await _begin(generation, keepFrame: true);
    }));
  }

  Future<void> stop() async {
    _generation++;
    _tick?.cancel();
    _tick = null;
    final attempt = _attempt;
    _attempt = null;
    _teardown = Future.wait([_teardown, if (attempt != null) attempt.close()]).then((_) {});
    _set(_state.copyWith(phase: ViewfinderPhase.idle, clearFrame: true, focusFrames: const []));
    await _teardown;
  }

  @override
  void dispose() {
    _generation++;
    _tick?.cancel();
    final attempt = _attempt;
    _attempt = null;
    if (attempt != null) unawaited(attempt.close());
    final frame = _state.frame;
    _disposed = true;
    frame?.dispose();
    super.dispose();
  }

  // --------------------------------------------------------------- frames
  void _queueFrame(ViewfinderAttempt a, SonyLiveViewFrame frame) {
    if (!_current(a)) return;
    a.pending = frame;
    if (!a.decoding) unawaited(_decodeLoop(a));
  }

  Future<void> _decodeLoop(ViewfinderAttempt a) async {
    a.decoding = true;
    try {
      while (_current(a) && a.pending != null) {
        final frame = a.pending!;
        a.pending = null;
        try {
          final decoded = await decodeLiveFrame(frame);
          if (!_current(a)) {
            decoded.image.dispose();
            return;
          }
          _streamedOnce = true;
          _retries = 0;
          _set(_state.copyWith(
            phase: ViewfinderPhase.streaming,
            frame: decoded.image,
            frameSize: ui.Size(decoded.image.width.toDouble(), decoded.image.height.toDouble()),
            focusFrames: decoded.focus,
            reconnectAttempt: 0,
          ));
        } catch (_) {
          _fail(a, '画面无法解码');
          return;
        }
      }
    } finally {
      a.decoding = false;
    }
  }

  // ------------------------------------------------------------- settings
  void _onTick() {
    final a = _attempt;
    if (a == null || !a.ready) return;
    final start = _recordStart;
    if (_state.settings.recording && start != null) {
      _set(_state.copyWith(recordElapsed: DateTime.now().difference(start)));
    }
    if (++_ticks % (pollEvery.inSeconds < 1 ? 1 : pollEvery.inSeconds) == 0 &&
        !a.busy &&
        !_state.halfPressed) {
      unawaited(_refresh(a));
    }
  }

  Future<void> _refresh(ViewfinderAttempt a) => a.enqueue(() async {
    if (!_current(a) || !a.ready) return;
    try {
      final ds = await a.view!.refreshProperties();
      if (!_current(a)) return;
      final settings = CameraSettings.fromDataset(ds);
      if (settings.recording && _recordStart == null) _recordStart = DateTime.now();
      if (!settings.recording) _recordStart = null;
      _set(_state.copyWith(
        settings: settings,
        clearRecord: !settings.recording,
        settingsPending: const {},
      ));
    } catch (_) {
      _dropped(a, '取景连接中断');
    }
  });

  /// Writes one setting; the screen shows the camera's confirmed value (read
  /// back after the write), not the requested one.
  Future<void> setSetting(SettingId id, int raw) async {
    final a = _attempt;
    final setting = _state.settings.byId(id);
    if (a == null || !a.ready || setting == null || !setting.writable) return;
    if (!setting.options.any((o) => o.raw == raw)) return;
    _set(_state.copyWith(settingsPending: {..._state.settingsPending, id: raw}, clearMessage: true));
    await a.enqueue(() async {
      if (!_current(a)) return;
      try {
        await a.view!.writeProperty(SonyPropertyWrite(setting.code, setting.type, raw));
        await Future<void>.delayed(settle);
      } on SonyControlRejected {
        if (_current(a)) _set(_state.copyWith(message: '相机没有接受这个设置'));
      } catch (_) {
        _dropped(a, '取景连接中断');
        return;
      }
      if (!_current(a)) return;
      try {
        final ds = await a.view!.refreshProperties();
        if (_current(a)) {
          _set(_state.copyWith(settings: CameraSettings.fromDataset(ds), settingsPending: const {}));
        }
      } catch (_) {
        _dropped(a, '取景连接中断');
      }
    });
  }

  // -------------------------------------------------------------- shutter
  bool get _canControl {
    final a = _attempt;
    return a != null && a.ready && !a.closing && _state.live && !_state.shooting;
  }

  ShutterSequence _sequence(ViewfinderAttempt a) => ShutterSequence(
    send: a.send,
    rejected: () => a.lastRejected,
    focusLocked: () => _state.hasFocusLock,
    timings: timings,
  );

  /// Finger down on the shutter: half press (S1).
  void shutterDown() {
    final a = _attempt;
    if (!_canControl || a!.focusHeld || _state.settings.isMovie) return;
    a.focusHeld = true;
    _set(_state.copyWith(halfPressed: true, clearMessage: true));
    unawaited(a.enqueue(() async {
      if (!await _sequence(a).halfPress() && _current(a)) {
        a.focusHeld = false;
        _set(_state.copyWith(halfPressed: false, message: '相机没有响应'));
      }
    }));
  }

  /// Finger lifted on the button: shoot.
  void shutterUp() {
    final a = _attempt;
    if (a == null || !a.focusHeld) return;
    a.focusHeld = false;
    _set(_state.copyWith(halfPressed: false, shooting: true));
    final manual = _state.settings.byId(SettingId.focusMode)?.raw == 0x0001;
    unawaited(a.enqueue(() async {
      final outcome = await _sequence(a).shoot(waitForFocus: !manual);
      if (!_current(a)) return;
      _set(_state.copyWith(
        shooting: false,
        shots: outcome == ShotOutcome.fired ? _state.shots + 1 : null,
        message: switch (outcome) {
          ShotOutcome.fired => null,
          ShotOutcome.refused => '相机没有接受快门，检查相机状态',
          ShotOutcome.unknown => '快门结果未知，先看相机是否已拍下，不要直接重拍',
        },
        clearMessage: outcome == ShotOutcome.fired,
      ));
    }));
  }

  /// Finger dragged off the button and lifted: release without a shot.
  void shutterCancel() {
    final a = _attempt;
    if (a == null || !a.focusHeld) return;
    a.focusHeld = false;
    _set(_state.copyWith(halfPressed: false));
    unawaited(a.enqueue(() => _sequence(a).cancel()));
  }

  // ---------------------------------------------------------- touch / movie
  /// Tap on the picture: [point] is normalised to the image (see touch_map).
  Future<void> touchFocus(ui.Offset point) async {
    final a = _attempt;
    if (!_canControl || a == null) return;
    final (x, y) = cameraTouchOf(point);
    _set(_state.copyWith(touchPoint: point, clearMessage: true));
    await a.enqueue(() async {
      if (!await a.send(SonyControlCommand.remoteTouch(x, y)) && _current(a)) {
        _set(_state.copyWith(clearTouch: true, message: '相机没有接受对焦位置'));
      }
    });
  }

  Future<void> cancelTouch() async {
    final a = _attempt;
    if (a == null || !a.ready) return;
    _set(_state.copyWith(clearTouch: true));
    await a.enqueue(() async {
      await a.send(SonyControlCommand.cancelTouch());
    });
  }

  Future<void> toggleRecord() async {
    final a = _attempt;
    if (!_canControl || a == null || !_state.settings.isMovie) return;
    await a.enqueue(() async {
      final ok = await a.send(SonyControlCommand.recordDown()) &&
          await a.send(SonyControlCommand.recordUp());
      if (!ok && _current(a)) _set(_state.copyWith(message: '相机没有响应'));
    });
    await _refresh(a);
  }
}
