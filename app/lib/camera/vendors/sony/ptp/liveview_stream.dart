import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../sony_description.dart';

import 'sony_frame_metadata.dart';
import 'ptp_transport.dart';

class SonyFrameStream {
  SonyFrameStream({this.timeout = const Duration(seconds: 10)});
  final Duration timeout;
  HttpClient? _client;
  SonyByteReader? _reader;
  bool _closed = false;
  final _liveFrames = StreamController<SonyLiveViewFrame>.broadcast();

  /// Emitted while [read] consumes the single HTTP frame stream.
  Stream<SonyLiveViewFrame> get liveFrames => _liveFrames.stream;

  static SonyLiveViewFrame parseFrame(Uint8List bytes) =>
      SonyFrameMetadataParser.parse(bytes);

  /// Debug-only capture so a real frame can be replayed offline. Cameras are
  /// never asked for credentials here; the payload stays in the ignored app
  /// documents directory.
  Future<void> _captureFrameFailure(Uint8List bytes) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final file = File('${dir.path}/sony-liveview-frame-failure.bin');
      await file.writeAsBytes(bytes, flush: true);
      debugPrint(
        'SonyLiveView stage=frame_metadata result=saved bytes=${bytes.length}',
      );
    } catch (error) {
      debugPrint(
        'SonyLiveView stage=frame_metadata result=save_failed error=${error.runtimeType}',
      );
    }
  }

  static int frameLength(Uint8List header) {
    final d = ByteData.sublistView(header);
    final image = d.getUint32(0, Endian.little),
        size = d.getUint32(4, Endian.little),
        focus = d.getUint32(8, Endian.little),
        focusSize = d.getUint32(12, Endian.little);
    if (image < 16 ||
        size == 0 ||
        size > 8 * 1024 * 1024 ||
        image + size > 8 * 1024 * 1024 ||
        focusSize > 1024 * 1024 ||
        (focusSize > 0 &&
            (focus < 16 ||
                focus + focusSize > 8 * 1024 * 1024 ||
                (focus < image + size && image < focus + focusSize)))) {
      throw const FormatException('Invalid live-view frame offsets');
    }
    return max(image + size, focusSize == 0 ? 0 : focus + focusSize);
  }

  Stream<Uint8List> read(Uri url) async* {
    if (_closed) return;
    SonyDescription.localUrl(url, url.toString());
    _client = HttpClient()..connectionTimeout = timeout;
    try {
      final request = await _client!.getUrl(url).timeout(timeout);
      request.followRedirects = false;
      final response = await request.close().timeout(timeout);
      debugPrint(
        'SonyLiveView stage=liveview_http status=${response.statusCode}',
      );
      if (response.statusCode != 200) {
        throw HttpException('Live-view HTTP ${response.statusCode}');
      }
      _reader = SonyByteReader(
        response,
        timeout: timeout,
        maxBytes: 16 * 1024 * 1024,
      );
      while (true) {
        final header = await _reader!.read(16, cleanEof: true);
        if (header == null) return;
        final length = frameLength(header);
        final rest = (await _reader!.read(length - 16))!;
        final frameBytes = Uint8List.fromList([...header, ...rest]);
        SonyLiveViewFrame frame;
        try {
          frame = parseFrame(frameBytes);
        } catch (error) {
          debugPrint(
            'SonyLiveView stage=frame_metadata error=$error bytes=${frameBytes.length}',
          );
          if (kDebugMode) await _captureFrameFailure(frameBytes);
          rethrow;
        }
        if (_closed) return;
        _liveFrames.add(frame);
        yield frame.jpeg;
      }
    } catch (error, stack) {
      if (!_closed) _liveFrames.addError(error, stack);
      rethrow;
    } finally {
      await close();
    }
  }

  Future<void> close() async {
    _closed = true;
    _client?.close(force: true);
    await _reader?.close();
    // A paused metadata listener must not block transport shutdown.
    if (!_liveFrames.isClosed) unawaited(_liveFrames.close());
  }
}
