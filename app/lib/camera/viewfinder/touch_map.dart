import 'dart:math' as math;
import 'dart:ui';

/// Where the live image sits inside its box (contain), for a picture turned by
/// [quarterTurns] clockwise quarter turns. [image] is the unturned pixel size.
Rect containRect(Size box, Size image, {int quarterTurns = 0}) {
  final shown = quarterTurns.isOdd ? Size(image.height, image.width) : image;
  if (shown.isEmpty || box.isEmpty) return Rect.zero;
  final scale = math.min(box.width / shown.width, box.height / shown.height);
  final w = shown.width * scale, h = shown.height * scale;
  return Rect.fromLTWH((box.width - w) / 2, (box.height - h) / 2, w, h);
}

/// A tap at [local] (in the box) as a point in the unturned image, normalised
/// to 0..1 on both axes; null when it lands in the letterbox bars.
Offset? imagePointOf(Offset local, Size box, Size image, {int quarterTurns = 0}) {
  final r = containRect(box, image, quarterTurns: quarterTurns);
  if (r.isEmpty || !r.contains(local)) return null;
  final u = (local.dx - r.left) / r.width, v = (local.dy - r.top) / r.height;
  // Undo the clockwise turn: the shown picture is the image turned by it.
  return switch (quarterTurns % 4) {
    0 => Offset(u, v),
    1 => Offset(v, 1 - u),
    2 => Offset(1 - u, 1 - v),
    _ => Offset(1 - v, u),
  };
}

/// The inverse of [imagePointOf]: where a normalised image point is drawn.
Offset boxPointOf(Offset point, Size box, Size image, {int quarterTurns = 0}) {
  final r = containRect(box, image, quarterTurns: quarterTurns);
  final (u, v) = switch (quarterTurns % 4) {
    0 => (point.dx, point.dy),
    1 => (1 - point.dy, point.dx),
    2 => (1 - point.dx, 1 - point.dy),
    _ => (point.dy, 1 - point.dx),
  };
  return Offset(r.left + u * r.width, r.top + v * r.height);
}

/// The camera's touch space is 640 x 480 whatever the picture's shape: a
/// normalised image point maps straight onto it.
(int, int) cameraTouchOf(Offset point) => (
  (point.dx.clamp(0.0, 1.0) * 639).round(),
  (point.dy.clamp(0.0, 1.0) * 479).round(),
);

/// Bounded retries after a dropped live view.
class ReconnectPolicy {
  const ReconnectPolicy({
    this.delays = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
    ],
  });
  final List<Duration> delays;

  /// The wait before retry number [attempt] (0-based); null = give up.
  Duration? delayFor(int attempt) =>
      attempt >= 0 && attempt < delays.length ? delays[attempt] : null;
}
