import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dapple/model/params.dart';
import 'package:dapple/models.dart';
import 'package:dapple/native/dapple_session.dart';
import 'package:dapple/screens/editor/editor_page.dart';
import 'package:dapple/screens/editor/page_photo_preview.dart';
import 'package:dapple/screens/editor/pad_panel.dart';
import 'package:dapple/screens/editor/zoom_view.dart';
import 'package:dapple/services/editor_engine.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart' show useWindow;

Future<ui.Image> solid(Color color, int w, int h) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(color, BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(w, h);
  picture.dispose();
  return image;
}

Future<File> fixture(
  Directory dir,
  String name,
  Color color,
  int w,
  int h,
) async {
  final image = await solid(color, w, h);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return File('${dir.path}/$name.png')
    ..writeAsBytesSync(data!.buffer.asUint8List());
}

Finder key(String value) => find.byKey(ValueKey(value));

Future<void> warmFile(File file) async {
  final ready = Completer<void>();
  final stream = ResizeImage.resizeIfNeeded(
    400,
    null,
    FileImage(file),
  ).resolve(ImageConfiguration.empty);
  late ImageStreamListener listener;
  listener = ImageStreamListener(
    (info, _) {
      info.dispose();
      stream.removeListener(listener);
      if (!ready.isCompleted) ready.complete();
    },
    onError: (Object error, StackTrace? stack) {
      if (!ready.isCompleted) ready.completeError(error, stack);
    },
  );
  stream.addListener(listener);
  return ready.future;
}

void main() {
  testWidgets(
    'a decoded file neighbor publishes its actual pixels for the current-photo handoff',
    (t) async {
      final dir = Directory.systemTemp.createTempSync('dapple_page_pixels_');
      final file = await t.runAsync(
        () => fixture(dir, 'green', const Color(0xff00ff00), 60, 90),
      );
      await t.runAsync(() => warmFile(file!));
      ui.Image? retained;
      final app = AppState.demo();
      final photo = Photo(
        id: 'file',
        name: 'file.jpg',
        addedMs: 1,
        previewPath: file!.path,
        ratio: 2 / 3,
        status: PhotoStatus.done,
      );
      await t.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: PagePhotoPreview(
            app: app,
            photo: photo,
            aspect: 2 / 3,
            onReady: (image) {
              retained?.dispose();
              retained = image.clone();
            },
          ),
        ),
      );
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await t.pump();
      expect(
        retained,
        isNotNull,
        reason: 'file and embedded previews both need a retained handoff image',
      );
      await t.pumpWidget(const SizedBox());
      expect(retained!.width / retained!.height, closeTo(2 / 3, .001));
      retained!.dispose();
      dir.deleteSync(recursive: true);
    },
  );

  testWidgets(
    'file paging never flashes the old native frame at commit or during the next frames',
    (t) async {
      useWindow(t, const Size(692, 763));
      final dir = Directory.systemTemp.createTempSync('dapple_page_commit_');
      final files = await t.runAsync(
        () async => [
          await fixture(dir, 'red', const Color(0xffff0000), 90, 60),
          await fixture(dir, 'green', const Color(0xff00ff00), 60, 90),
        ],
      );
      await t.runAsync(() async {
        for (final file in files!) {
          await warmFile(file);
        }
      });
      final app = AppState.demo();
      final epoch = DateTime(2030).millisecondsSinceEpoch;
      final a = Photo(
        id: 'file-a',
        name: 'a.jpg',
        addedMs: epoch + 2,
        previewPath: files![0].path,
        ratio: 1.5,
        status: PhotoStatus.done,
      );
      final b = Photo(
        id: 'file-b',
        name: 'b.jpg',
        addedMs: epoch + 1,
        previewPath: files[1].path,
        ratio: 2 / 3,
        status: PhotoStatus.done,
      );
      app.simulatePhotoForTest(a);
      app.simulatePhotoForTest(b);
      final gate = Completer<DappleSession?>();
      app.sessions.testAvailable = true;
      app.sessions.testOpener = (_) => gate.future;
      final boundaryKey = GlobalKey();
      await t.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildTheme(Brightness.light),
          home: RepaintBoundary(
            key: boundaryKey,
            child: EditorPage(
              app: app,
              photoId: a.id,
              initialGroup: EGroup.light,
              resamplePointers: false,
            ),
          ),
        ),
      );
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
      await t.pump();
      final engine =
          (t.state(find.byType(EditorPage)) as dynamic).engine as EditorEngine;
      engine.image = await t.runAsync(
        () => solid(const Color(0xffff0000), 90, 60),
      );
      engine.notifyListeners();
      await t.pump();
      await t.pump(const Duration(milliseconds: 200));
      final ctl = t.widget<PadRow>(find.byType(PadRow)).ctl;
      final z = t.widget<ZoomView>(key('zoom-stage')).controller;
      Future<void> expectGreen(
        String phase,
        Offset at, {
        List<int> expected = const [0, 255, 0],
      }) async {
        final channels = await t.runAsync(() async {
          final boundary =
              boundaryKey.currentContext!.findRenderObject()
                  as RenderRepaintBoundary;
          final image = await boundary.toImage(pixelRatio: 1);
          final data = await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          );
          final offset = (at.dy.floor() * image.width + at.dx.floor()) * 4;
          final rgb = data!.buffer.asUint8List().sublist(offset, offset + 3);
          image.dispose();
          return rgb;
        });
        expect(channels, expected, reason: phase);
      }

      z.pageDrag(-100);
      z.pageEnd(-100, -900, ctl.onSwipe);
      await t.pump();
      await t.pump(const Duration(milliseconds: 349));
      final incoming = t.getRect(key('page-preview-file-b'));
      await expectGreen('last incoming frame', incoming.center);
      await t.pump(const Duration(milliseconds: 2));
      await t.pump();
      expect(ctl.photoId(), b.id);
      final arrived = t.getRect(key('photo-source-raster'));
      expect((arrived.center - incoming.center).distance, lessThan(1));
      expect(arrived.size, incoming.size);
      await expectGreen(
        'commit frame must contain the incoming source rather than outgoing native red',
        arrived.center,
      );
      for (final ms in [16, 16, 50]) {
        await t.pump(Duration(milliseconds: ms));
        await expectGreen(
          'after arrival +$ms ms',
          t.getRect(key('photo-source-raster')).center,
        );
      }
      await t.pump(const Duration(milliseconds: 400));
      engine.image = await t.runAsync(
        () => solid(const Color(0xff00ff00), 60, 90),
      );
      engine.notifyListeners();
      await t.pump();
      await t.pump(const Duration(milliseconds: 200));
      z.pageDrag(100);
      z.pageEnd(100, 900, ctl.onSwipe);
      await t.pump();
      await t.pump(const Duration(milliseconds: 349));
      final reverse = t.getRect(key('page-preview-file-a'));
      await expectGreen(
        'last reverse incoming frame',
        reverse.center,
        expected: [255, 0, 0],
      );
      await t.pump(const Duration(milliseconds: 2));
      await t.pump();
      expect(ctl.photoId(), a.id);
      final returned = t.getRect(key('photo-source-raster'));
      expect((returned.center - reverse.center).distance, lessThan(1));
      expect(returned.size, reverse.size);
      for (final ms in [0, 16, 16, 50]) {
        await t.pump(Duration(milliseconds: ms));
        await expectGreen(
          'reverse commit frame +$ms ms',
          t.getRect(key('photo-source-raster')).center,
          expected: [255, 0, 0],
        );
      }
      expect(
        app.commitCount,
        2,
        reason:
            'one edit commit per completed page, independent of preview frames',
      );
      await t.pumpWidget(const SizedBox());
      gate.complete(null);
      await t.pump();
      await t.pump(const Duration(seconds: 5));
      dir.deleteSync(recursive: true);
      expect(t.takeException(), isNull);
    },
  );
}
