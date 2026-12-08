import 'dart:async';
import 'dart:ui' as ui;

import '../core/camera_link.dart';
import '../net/cancellation.dart';
import '../session/viewfinder_link.dart';
import '../net/trace.dart';

/// One run of the live view: its camera link, its network lease, and the queue
/// that keeps camera commands strictly in order.
class ViewfinderAttempt {
  ViewfinderAttempt(this.cancelled);

  /// Completes when the attempt is torn down; in-flight network work stops.
  final Completer<void> cancelled;
  final cancellation = Cancellation();
  CameraLink? link;
  ViewfinderNetwork? network;
  StreamSubscription<LiveFrame>? frames;
  StreamSubscription<void>? networkLost;
  LiveFrame? pending;
  bool decoding = false, ready = false, closing = false, focusHeld = false;
  int _queued = 0, badFrames = 0;
  Future<void> _tail = Future<void>.value();

  bool get busy => _queued > 0;

  /// Runs [action] after everything queued before it.
  Future<void> enqueue(Future<void> Function() action) {
    _queued++;
    final run = _tail.then((_) async {
      try {
        await action();
      } finally {
        _queued--;
      }
    });
    // A failed action fails its own caller only; it must not poison the queue and silently
    // skip every command queued after it (the control would look stuck).
    _tail = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  /// Releases a held half-press; queued even while the press is in flight.
  void releaseFocus() {
    if (!focusHeld) return;
    focusHeld = false;
    final l = link;
    if (l != null) {
      unawaited(enqueue(() async {
        try {
          await l.release(fire: false);
        } catch (e, st) { traceSwallowed('viewfinder_attempt#1', e, st); }
      }));
    }
  }

  Future<void>? _closing;
  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    closing = true;
    cancellation.cancel();
    ready = false;
    releaseFocus();
    pending = null;
    final cancelFrames = frames?.cancel();
    final cancelLost = networkLost?.cancel();
    await _tail.catchError((Object e, StackTrace st) => traceSwallowed('viewfinder_attempt#4', e, st));
    if (!cancelled.isCompleted) cancelled.complete();
    try {
      await link?.close();
    } catch (e, st) {
      traceSwallowed('viewfinder_attempt#3', e, st);
      /* transport teardown is best effort */
    }
    if (cancelFrames != null) unawaited(cancelFrames.catchError((Object e, StackTrace st) => traceSwallowed('viewfinder_attempt#5', e, st)));
    if (cancelLost != null) unawaited(cancelLost.catchError((Object e, StackTrace st) => traceSwallowed('viewfinder_attempt#6', e, st)));
    try {
      await network?.close();
    } catch (e, st) { traceSwallowed('viewfinder_attempt#2', e, st); }
  }
}

/// A live image and the AF frames that arrived with it.
class DecodedFrame {
  DecodedFrame(this.image, this.focus);
  final ui.Image image;
  final List<FocusFrame> focus;
}

/// Decodes one JPEG off the UI thread (engine codec). Throws FormatException
/// for an oversized picture.
Future<DecodedFrame> decodeLiveFrame(LiveFrame frame) async {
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
    return DecodedFrame(image, frame.focus);
  } finally {
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}
