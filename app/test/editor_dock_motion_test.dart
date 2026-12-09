// Evidence for the editor dock (bottom category switcher): the switch 光线 -> 颜色 and 光线 -> 局部 played frame by frame (every 16 ms,
// 0..600 ms) and laid out as contact sheets, light and dark, on a 360 dp phone and on the Find N6's outer screen (1140 x 2616 px at
// ~2.9 density), plus the static dock. Run with
//   flutter test test/editor_dock_motion_test.dart --dart-define=DUMP_TAG=after
// -> test/goldens/dock_motion/<tag>_<window>_<theme>_<case>.png. Without the define only the assertions run.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dapple/model/params.dart';
import 'package:dapple/screens/editor/editor_page.dart';
import 'package:dapple/screens/editor/pad_dock.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:dapple/widgets/material/brush.dart';
import 'package:dapple/widgets/material/ceramic.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'editor_v2_test.dart' show settle;
import 'local_ai_test.dart' show FakeLocalAi;
import 'support/film_fixture.dart';
import 'support/harness.dart';

const _tag = String.fromEnvironment('DUMP_TAG');

// (name, logical size, density): the N6 outer screen is 1140 x 2616 px (the owner's screenshot).
const _wins = [('phone360', Size(360, 780), 3.0), ('n6outer', Size(393.1, 902.1), 2.9)];

Future<void> _open(WidgetTester t, Size size, double dpr, bool dark) async {
  t.view.devicePixelRatio = dpr;
  t.view.physicalSize = size * dpr;
  t.view.padding = FakeViewPadding(top: 32 * dpr, bottom: 20 * dpr);
  t.view.viewPadding = FakeViewPadding(top: 32 * dpr, bottom: 20 * dpr);
  addTearDown(t.view.reset);
  await loadTestFonts();
  final app = AppState.demo();
  app.film = testFilmCatalog;
  final id = app.photos.firstWhere((p) => p.title == '外滩夕阳' && p.id.startsWith('d')).id;
  await t.pumpWidget(RepaintBoundary(
    key: shotKey,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildTheme(Brightness.light),
      darkTheme: buildTheme(Brightness.dark),
      themeMode: dark ? ThemeMode.dark : ThemeMode.light,
      home: EditorPage(app: app, photoId: id, resamplePointers: false, initialGroup: EGroup.light, localAi: FakeLocalAi()),
    ),
  ));
  await settle(t, 8);
}

/// The dock with a margin, as an image (physical pixels).
Future<ui.Image> _crop(WidgetTester t) async {
  final r = t.getRect(find.byType(DockRow)).inflate(14);
  final dpr = t.view.devicePixelRatio;
  return (await t.runAsync(() async {
    final b = shotKey.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final full = await b.toImage(pixelRatio: dpr);
    final rec = ui.PictureRecorder();
    final c = Canvas(rec);
    final dst = Rect.fromLTWH(0, 0, r.width * dpr, r.height * dpr);
    c.drawImageRect(full, Rect.fromLTWH(r.left * dpr, r.top * dpr, dst.width, dst.height), dst, Paint());
    return rec.endRecording().toImage(dst.width.round(), dst.height.round());
  }))!;
}

Future<void> _save(WidgetTester t, String name, List<ui.Image> frames, {int cols = 3}) async {
  if (_tag.isEmpty) return;
  await t.runAsync(() async {
    final w = frames.first.width, h = frames.first.height;
    final rows = (frames.length + cols - 1) ~/ cols;
    final rec = ui.PictureRecorder();
    final c = Canvas(rec);
    for (var i = 0; i < frames.length; i++) {
      c.drawImage(frames[i], Offset((i % cols) * w.toDouble(), (i ~/ cols) * h.toDouble()), Paint());
    }
    final img = await rec.endRecording().toImage(w * cols, h * rows);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    File('test/goldens/dock_motion/${_tag}_$name.png')
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}

void main() {
  protoMotion();
  for (final (wn, size, dpr) in _wins) {
    for (final dark in [false, true]) {
      final m = dark ? 'dark' : 'light';
      testWidgets('static dock $wn $m', (t) async {
        await _open(t, size, dpr, dark);
        expect(t.takeException(), isNull);
        await _save(t, '${wn}_${m}_static', [await _crop(t)], cols: 1);
        // the dock is one well, 64 dp high, its items fill its width inside 5 dp of padding (no scrolling at these widths)
        final dock = t.getRect(find.byType(DockRow));
        expect(dock.height, 64);
        expect(find.descendant(of: find.byType(DockRow), matching: find.byType(SingleChildScrollView)), findsNothing);
        final last = t.getRect(find.byKey(ValueKey('dock-${EGroup.local}')));
        expect(last.right, moreOrLessEquals(dock.right - kDockPad, epsilon: 0.5));
        final ind = t.getRect(find.byKey(const ValueKey('dock-indicator')));
        expect(ind.left, moreOrLessEquals(dock.left + kDockPad, epsilon: 0.5));
        expect(ind.height, moreOrLessEquals(dock.height - 2 * kDockPad, epsilon: 0.5));
      });
      for (final target in [EGroup.color, EGroup.local]) {
        testWidgets('switch light -> ${target.name} $wn $m', (t) async {
          await _open(t, size, dpr, dark);
          final frames = <ui.Image>[await _crop(t)];
          await t.tap(find.byKey(ValueKey('dock-$target')));
          for (var ms = 16; ms <= 600; ms += 16) {
            await t.pump(const Duration(milliseconds: 16));
            frames.add(await _crop(t));
          }
          expect(t.takeException(), isNull);
          await _save(t, '${wn}_${m}_switch_${target.name}', frames);
          // the block ends on the new item, filling it
          await settle(t, 4);
          final to = t.getRect(find.byKey(ValueKey('dock-$target')));
          final block = t.getRect(find.descendant(of: find.byKey(const ValueKey('dock-indicator')), matching: find.byType(CeramicRaised)));
          expect(block.center.dx, moreOrLessEquals(to.center.dx, epsilon: 0.5));
        });
      }
    }
  }
}

// The prototype's BRUSH (interactive.html: linear(0, .012 10%, .045 18%, .12 26%, .3 36%, .58 47%, .82 58%, .95 68%, 1.012 80%, 1.006 89%, 1))
// and brush(): dur = 370 + 60 * dist, trail = 1.15 x dur, peak opacity .55 at 66 % of the trail.
class _Proto {
  static const pts = [(0.0, 0.0), (0.10, 0.012), (0.18, 0.045), (0.26, 0.12), (0.36, 0.3), (0.47, 0.58), (0.58, 0.82), (0.68, 0.95), (0.80, 1.012), (0.89, 1.006), (1.0, 1.0)];
}

void protoMotion() {
  test('MatMotion.brush equals the prototype linear() curve at its points and between them', () {
    for (final (x, y) in _Proto.pts) {
      expect(MatMotion.brush.transform(x), moreOrLessEquals(y, epsilon: 1e-9), reason: 'at $x');
    }
    for (var i = 1; i < _Proto.pts.length; i++) {
      final (x0, y0) = _Proto.pts[i - 1];
      final (x1, y1) = _Proto.pts[i];
      expect(MatMotion.brush.transform((x0 + x1) / 2), moreOrLessEquals((y0 + y1) / 2, epsilon: 1e-9));
    }
  });
  test('indicator 370 + 60 ms per cell; trail 1.15 x, peak opacity .55 at 66 %', () {
    for (final d in [1, 2, 3, 4]) {
      expect(MatMotion.indicator(d).inMilliseconds, 370 + 60 * d);
    }
    expect(MatMotion.trailFactor, 1.15);
    expect(DryBrushTrail.opacityAt(0), 0);
    expect(DryBrushTrail.opacityAt(0.24), moreOrLessEquals(0.25, epsilon: 1e-9));
    expect(DryBrushTrail.opacityAt(0.66), moreOrLessEquals(0.55, epsilon: 1e-9));
    expect(DryBrushTrail.opacityAt(0.9), moreOrLessEquals(0.3, epsilon: 1e-9));
    expect(DryBrushTrail.opacityAt(1), 0);
  });
}
