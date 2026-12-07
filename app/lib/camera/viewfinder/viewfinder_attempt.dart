import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../link/viewfinder_link.dart';
import '../net/cancellation.dart';
import '../sony/ptp/sony_control.dart';
import '../sony/ptp/sony_frame_metadata.dart';
import '../sony/ptp/sony_liveview.dart';
import 'viewfinder_state.dart';

/// One run of the live view: its transport, its network lease, and the queue
/// that keeps camera commands strictly in order (one PTP operation at a time).
class ViewfinderAttempt {
  ViewfinderAttempt(this.cancelled);

  /// Completes when the attempt is torn down; in-flight network work stops.
  final Completer<void> cancelled;
  final cancellation = Cancellation();
  SonyLiveView? view;
  ViewfinderNetwork? network;
  StreamSubscription<SonyLiveViewFrame>? frames;
  StreamSubscription<void>? networkLost;
  SonyLiveViewFrame? pending;
  bool decoding = false, ready = false, closing = false;
  bool focusHeld = false, lastRejected = false;
  int _queued = 0;
  Future<void> _tail = Future<void>.value();

  bool get busy => _queued > 0;

  /// Runs [action] after everything queued before it.
  Future<void> enqueue(Future<void> Function() action) {
    _queued++;
    return _tail = _tail.then((_) async {
      try {
        await action();
      } finally {
        _queued--;
      }
    });
  }

  /// Sends one control command; only an explicit refusal counts as
  /// "rejected" (anything else leaves the physical outcome unknown).
  Future<bool> send(SonyControlCommand command) async {
    lastRejected = false;
    try {
      await view!.control(command);
      return true;
    } catch (error) {
      lastRejected = error is SonyControlRejected;
      if (kDebugMode) {
        debugPrint('Viewfinder control ${command.code} failed: ${error.runtimeType}');
      }
      return false;
    }
  }

  /// Releases a held half-press; queued even while the press is in flight.
  void releaseFocus() {
    if (!focusHeld) return;
    focusHeld = false;
    unawaited(enqueue(() async {
      await send(SonyControlCommand.releaseS1());
    }));
  }

  Future<void>? _closing;
  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    closing = true;
    cancellation.cancel();
    ready = false;
    if (view != null) releaseFocus();
    pending = null;
    final cancelFrames = frames?.cancel();
    final cancelLost = networkLost?.cancel();
    await _tail.catchError((Object _) {});
    if (!cancelled.isCompleted) cancelled.complete();
    try {
      await view?.dispose();
    } catch (_) {
      /* transport teardown is best effort */
    }
    if (cancelFrames != null) unawaited(cancelFrames.catchError((Object _) {}));
    if (cancelLost != null) unawaited(cancelLost.catchError((Object _) {}));
    try {
      await network?.close();
    } catch (error) {
      debugPrint('Viewfinder network release failed: ${error.runtimeType}');
    }
  }
}

/// A live image and the AF frames that arrived with it.
class DecodedFrame {
  DecodedFrame(this.image, this.focus);
  final ui.Image image;
  final List<FocusFrame> focus;
}

/// Decodes one JPEG off the UI thread (engine codec) and maps its AF frames
/// to the image. Throws FormatException for an oversized picture.
Future<DecodedFrame> decodeLiveFrame(SonyLiveViewFrame frame) async {
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  try {
    buffer = await ui.ImmutableBuffer.fromUint8List(frame.jpeg);
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    if (descriptor.width < 1 ||
        descriptor.height < 1 ||
        descriptor.width > 8192 ||
        descriptor.height > 8192 ||
        descriptor.width * descriptor.height > 16 * 1024 * 1024) {
      throw const FormatException('Live frame dimensions exceed the limit');
    }
    codec = await descriptor.instantiateCodec();
    final image = (await codec.getNextFrame()).image;
    return DecodedFrame(image, focusFramesOf(frame.metadata));
  } finally {
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}

/// AF frames as normalised rectangles; status 2 = in focus (unverified on
/// hardware: taken from the camera's frame-state enumeration).
List<FocusFrame> focusFramesOf(SonyFrameMetadata m) => [
  for (final f in m.afFrames)
    FocusFrame(
      ui.Rect.fromCenter(
        center: ui.Offset(
          f.rect.x / f.rect.xDenominator,
          f.rect.y / f.rect.yDenominator,
        ),
        width: f.rect.w / f.rect.xDenominator,
        height: f.rect.h / f.rect.yDenominator,
      ),
      locked: f.status == 2,
    ),
];
