import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:dapple/camera/vendors/sony/ptp/sony_control.dart';
import 'package:dapple/camera/vendors/sony/ptp/sony_frame_metadata.dart';
import 'package:dapple/camera/vendors/sony/ptp/sony_liveview.dart';
import 'package:dapple/camera/vendors/sony/ptp/sony_properties.dart';

import 'sony_dataset.dart';

/// A PNG of [w] x [h] with [color] on top and a lighter bottom half, so a
/// golden shows the picture's orientation.
Future<Uint8List> testPicture(int w, int h, {int color = 0xFF6B7A8F}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawRect(ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), ui.Paint()..color = ui.Color(color));
  canvas.drawRect(
    ui.Rect.fromLTWH(0, h * .6, w.toDouble(), h * .4),
    ui.Paint()..color = const ui.Color(0x33FFFFFF),
  );
  final image = await recorder.endRecording().toImage(w, h);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

SonyFrameMetadata metadataWith(List<SonyAfFrame> af) => SonyFrameMetadata(
  header: const SonyFrameHeader(coordinateType: 1, version: 1),
  afLockStatus: 0,
  afFrames: af,
  faceFrames: const [],
  trackingFrames: const [],
  level: null,
  eFramingFrames: const [],
);

/// An AF frame centred at (x, y) of a 640 x 480 space.
SonyAfFrame afFrameAt(int x, int y, {int status = 1, int w = 80, int h = 60}) =>
    SonyAfFrame(
      type: 1,
      status: status,
      priority: 1,
      rect: SonyFrameRect(x: x, y: y, w: w, h: h, xDenominator: 640, yDenominator: 480),
    );

/// A live view with no network: records every command in order.
class FakeView extends SonyLiveView {
  final source = StreamController<SonyLiveViewFrame>.broadcast();
  final log = <String>[];
  final commands = <SonyControlCommand>[];
  final writes = <SonyPropertyWrite>[];
  SonyPropertyDataset table = cameraProperties();

  /// What the camera reports after a write; null = it accepts the write.
  SonyPropertyDataset Function(SonyPropertyWrite)? onWrite;
  Object? writeError, startError;
  bool controlFails = false;
  int starts = 0, disposed = 0;

  @override
  Stream<SonyLiveViewFrame> get liveFrames => source.stream;
  @override
  SonyPropertyDataset? get properties => table;
  @override
  Future<void> start(Uri descriptionUrl) async {
    starts++;
    if (startError != null) throw startError!;
  }

  @override
  Future<void> control(SonyControlCommand command) async {
    commands.add(command);
    log.add('control ${command.code} ${command.data.isEmpty ? '' : command.data.first}');
    if (controlFails) throw StateError('control failed');
  }

  @override
  Future<void> writeProperty(SonyPropertyWrite write) async {
    writes.add(write);
    log.add('write ${write.code}');
    if (writeError != null) throw writeError!;
    if (onWrite != null) table = onWrite!(write);
  }

  @override
  Future<SonyPropertyDataset> refreshProperties() async {
    log.add('refresh');
    return table;
  }

  @override
  Future<void> dispose() async {
    disposed++;
    await source.close();
  }
}
