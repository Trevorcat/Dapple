import 'dart:typed_data';

import 'jpeg.dart';

/// Supplies complete live-view frames (header, JPEG, metadata).
abstract class SimFrameSource {
  Uint8List next(int index);
}

/// Encodes the moving pattern once per counter value and keeps the last
/// frames: a stream replays the same few hundred distinct pictures.
class SimJpeg2 {
  static final _cache = <int, Uint8List>{};
  static Uint8List cached(int n) {
    // Few distinct pictures: the pure-Dart encoder is slow, so each is encoded once and replayed.
    return _cache[n % 60] ??= SimJpeg.testFrame(n % 60);
  }
}
