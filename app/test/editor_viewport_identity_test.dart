import 'dart:ui' as ui;

import 'package:dapple/models.dart';
import 'package:dapple/services/editor_engine.dart';
import 'package:dapple/services/gpu_view_backend.dart';
import 'package:dapple/state/app_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'editor_gpu_identity_test.dart' show FakeGpu, FakeSession;

Future<ui.Image> picture(int w, int h) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(Colors.red, BlendMode.src);
  final source = recorder.endRecording();
  final image = await source.toImage(w, h);
  source.dispose();
  return image;
}

void main() {
  for (final oldZoom in [1.0, 2.0]) {
    testWidgets(
      'new portrait must receive its own viewport before detail starts; previous zoom=$oldZoom',
      (t) async {
        final app = AppState.demo();
        final a = Photo(
          id: 'a',
          name: 'a.jpg',
          addedMs: 1,
          status: PhotoStatus.done,
        );
        final b = Photo(
          id: 'b',
          name: 'b.jpg',
          addedMs: 2,
          status: PhotoStatus.done,
        );
        app.simulatePhotoForTest(a);
        app.simulatePhotoForTest(b);
        app.sessions.testAvailable = true;
        app.sessions.testOpener = (_) async => null;
        app.sessions.testFullSize = (_) async => (w: 4160, h: 6240);
        final detailed = <String>[];
        app.sessions.testDetailOpener = (p) async {
          detailed.add(p.id);
          return null;
        };
        final engine = EditorEngine(app);
        engine.attach(a);
        await t.pump();
        await t.pump();
        engine.image = await t.runAsync(() => picture(1200, 800));
        engine.setViewport(const Rect.fromLTWH(.1, .1, .8, .8), oldZoom);
        engine.attach(b);
        await t.pump();
        await t.pump();
        engine.image = await t.runAsync(() => picture(800, 1200));
        final gpu = FakeGpu();
        engine.useGpuForTest(gpu);
        engine.submitGpuForTest(FakeSession());
        // A legitimate new-photo final frame runs the real idle-detail scheduling path.
        gpu.onFrame!(GpuFrameEvent(gpu.seq, 0, 800, 1200, 1, 1, 1));
        await t.pump(const Duration(milliseconds: 250));
        await t.pump();
        expect(
          detailed,
          isEmpty,
          reason: 'A display width/zoom must not be interpreted against B\'s narrower frame',
        );
        engine.setViewport(const Rect.fromLTWH(.2, .2, .5, .5), 2);
        await t.pump(const Duration(milliseconds: 250));
        await t.pump();
        expect(detailed, [
          'b',
        ], reason: 'an actual B zoom still opens its detail session');
        engine.dispose();
        await t.pump(const Duration(seconds: 5));
        expect(t.takeException(), isNull);
      },
    );
  }
}
