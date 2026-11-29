import 'dart:ui' as ui;

import 'package:dapple/screens/editor/editor_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final boundary = GlobalKey();
  Widget host(
    bool real,
    Color color, {
    bool reduced = false,
    String id = 'picture',
  }) => Directionality(
    textDirection: TextDirection.ltr,
    child: MediaQuery(
      data: MediaQueryData(disableAnimations: reduced),
      child: Center(
        child: RepaintBoundary(
          key: boundary,
          child: SizedBox(
            width: 40,
            height: 40,
            child: ColoredBox(
              color: Colors.black,
              child: ArtCrossFade(
                real: real,
                child: ColoredBox(key: ValueKey(id), color: color),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  Future<List<int>> pixel(WidgetTester t) async => (await t.runAsync(() async {
    final render =
        boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final image = await render.toImage(pixelRatio: 1);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final index = (20 * image.width + 20) * 4;
    final rgb = bytes!.buffer.asUint8List().sublist(index, index + 3);
    image.dispose();
    return rgb;
  }))!;

  testWidgets(
    'identical opaque pictures never pulse toward the black stage at 0/40/80/120/160ms',
    (t) async {
      const color = Color(0xffc06030);
      await t.pumpWidget(host(false, color, id: 'placeholder'));
      await t.pumpWidget(host(true, color, id: 'real'));
      for (final ms in [0, 40, 40, 40, 40]) {
        await t.pump(Duration(milliseconds: ms));
        expect(await pixel(t), [192, 96, 48]);
      }
      await t.pump(const Duration(milliseconds: 16));
      expect(find.byKey(const ValueKey('placeholder')), findsNothing);
    },
  );

  testWidgets(
    'incoming color weight is monotonic over an opaque outgoing base',
    (t) async {
      await t.pumpWidget(host(false, const Color(0xffff0000)));
      await t.pumpWidget(host(true, const Color(0xff00ff00)));
      var previousGreen = -1;
      for (final ms in [0, 40, 40, 40, 40]) {
        await t.pump(Duration(milliseconds: ms));
        final rgb = await pixel(t);
        expect(
          rgb[0] + rgb[1],
          closeTo(255, 1),
          reason: 'full coverage must survive source-over compositing',
        );
        expect(rgb[1], greaterThanOrEqualTo(previousGreen));
        previousGreen = rgb[1];
      }
    },
  );

  testWidgets(
    'an interrupted reveal preserves its current composite and retires old layers on completion',
    (t) async {
      await t.pumpWidget(host(false, const Color(0xffff0000), id: 'red'));
      await t.pumpWidget(host(true, const Color(0xff00ff00), id: 'green'));
      await t.pump(const Duration(milliseconds: 80));
      final before = await pixel(t);
      await t.pumpWidget(host(false, const Color(0xff0000ff), id: 'blue'));
      expect(
        await pixel(t),
        before,
        reason: 'interrupting must not jump a partially visible source to full opacity',
      );
      for (final ms in [40, 40, 40, 40]) {
        await t.pump(Duration(milliseconds: ms));
        final rgb = await pixel(t);
        expect(rgb.reduce((a, b) => a + b), closeTo(255, 2));
      }
      expect(await pixel(t), [0, 0, 255]);
      await t.pump(const Duration(milliseconds: 16));
      expect(find.byKey(const ValueKey('red')), findsNothing);
      expect(find.byKey(const ValueKey('green')), findsNothing);
    },
  );

  testWidgets(
    'reduced motion replaces pixels immediately without keeping an outgoing picture',
    (t) async {
      await t.pumpWidget(
        host(false, const Color(0xffff0000), reduced: true, id: 'old'),
      );
      await t.pumpWidget(
        host(true, const Color(0xff00ff00), reduced: true, id: 'new'),
      );
      expect(await pixel(t), [0, 255, 0]);
      expect(find.byKey(const ValueKey('old')), findsNothing);
      expect(t.takeException(), isNull);
    },
  );
  testWidgets(
    'retained RawImage layers survive the engine releasing its outgoing image handle',
    (t) async {
      Future<ui.Image> image(Color color) async {
        final recorder = ui.PictureRecorder();
        Canvas(recorder).drawColor(color, BlendMode.src);
        final picture = recorder.endRecording();
        final result = await picture.toImage(40, 40);
        picture.dispose();
        return result;
      }

      final images = await t.runAsync(
        () async => [
          await image(const Color(0xffff0000)),
          await image(const Color(0xff00ff00)),
        ],
      );
      Widget rawHost(bool real) => Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: RepaintBoundary(
            key: boundary,
            child: SizedBox(
              width: 40,
              height: 40,
              child: ColoredBox(
                color: Colors.black,
                child: ArtCrossFade(
                  real: real,
                  child: RawImage(image: images![real ? 1 : 0]),
                ),
              ),
            ),
          ),
        ),
      );
      await t.pumpWidget(rawHost(false));
      await t.pumpWidget(rawHost(true));
      images![0].dispose();
      await t.pump(const Duration(milliseconds: 80));
      final rgb = await pixel(t);
      expect(rgb[0] + rgb[1], closeTo(255, 1));
      await t.pump(const Duration(milliseconds: 100));
      expect(await pixel(t), [0, 255, 0]);
      await t.pumpWidget(const SizedBox());
      images[1].dispose();
      expect(t.takeException(), isNull);
    },
  );
}
