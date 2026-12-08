import 'package:dapple/editor/fold_layout.dart';
import 'package:dapple/editor/window_manager.dart';
import 'package:dapple/screens/editor/editor_overlays.dart';
import 'package:dapple/screens/editor/fold_surfaces.dart';
import 'package:dapple/screens/editor/zoom_view.dart';
import 'package:dapple/screens/editor/pad_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'editor_layout_refinement_test.dart' show openLayout, key;

void main() {
  testWidgets(
    'the 351 dp outer screen retains undo and moves redo into more without shrinking touch targets',
    (t) async {
      await openLayout(t, const Size(351, 805));
      expect(key('toolbar-undo'), findsOneWidget);
      expect(key('toolbar-redo'), findsNothing);
      expect(t.getRect(key('toolbar-undo')).width, greaterThanOrEqualTo(48));
      expect(t.getRect(key('toolbar-more')).right, closeTo(343, .01));
      await t.tap(key('toolbar-more'));
      await t.pump();
      expect(key('menu-redo'), findsOneWidget);
      expect(key('menu-undo'), findsNothing);
    },
  );
  test(
    'shared surfaces follow one direct rect interpolation in both directions',
    () {
      const a = FoldSurfaceRects(
        Rect.fromLTWH(16, 400, 280, 300),
        Rect.fromLTWH(320, 400, 360, 300),
        Rect.fromLTWH(30, 470, 250, 80),
        Rect.fromLTWH(16, 400, 280, 60),
        Rect.fromLTWH(16, 600, 280, 100),
        0,
      );
      const b = FoldSurfaceRects(
        Rect.fromLTWH(400, 100, 280, 280),
        Rect.fromLTWH(400, 380, 280, 320),
        Rect.fromLTWH(416, 116, 248, 100),
        Rect.fromLTWH(400, 220, 280, 60),
        Rect.fromLTWH(400, 280, 280, 100),
        1,
      );
      for (final t in [.1, .25, .5, .75, .9]) {
        final g = FoldSurfaceRects.lerp(a, b, t);
        expect(g.info, Rect.lerp(a.info, b.info, t));
        expect(g.work, Rect.lerp(a.work, b.work, t));
        expect(g.histogram, Rect.lerp(a.histogram, b.histogram, t));
        final reverse = FoldSurfaceRects.lerp(b, a, 1 - t).header;
        expect(reverse.left, closeTo(g.header.left, .000001));
        expect(reverse.top, closeTo(g.header.top, .000001));
      }
    },
  );
  for (final hand in Hand.values) {
    test(
      'portrait fit keeps outer margins and a sixteen dp sidebar gap: $hand',
      () {
        final p = FoldPlan.compute(
          mode: FoldMode.column,
          size: const Size(692, 763),
          pad: const EdgeInsets.only(top: 36),
          bottomInset: 24,
          crease: null,
          aspect: 2 / 3,
          hand: hand,
        );
        expect(p.photo.left, greaterThanOrEqualTo(16));
        expect(p.photo.right, lessThanOrEqualTo(692 - 16));
        final gap = hand == Hand.right
            ? p.controls.left - p.photo.right
            : p.photo.left - p.controls.right;
        expect(gap, greaterThanOrEqualTo(16));
      },
    );
    testWidgets(
      'global toolbar reaches window edges independently of composition: $hand',
      (t) async {
        await openLayout(
          t,
          const Size(692, 763),
          portrait: true,
          hand: hand == Hand.left ? 1 : 2,
        );
        final bar = t.getRect(find.byType(EditorTopBar));
        // floating layers stand 8 dp in from the screen edge (panels.md; owner decision change 8)
        expect(bar.left, closeTo(8, .1));
        expect(bar.right, closeTo(692 - 8, .1));
        expect(t.getRect(key('toolbar-more')).right, closeTo(bar.right, .1));
        final column = t.widget<DecoratedBox>(key('shared-fold-surface'));
        expect(
          column.decoration,
          isNotNull,
          reason: 'one continuous column surface',
        );
        final picture = t.getRect(key('photo-source-raster'));
        expect(picture.left, greaterThanOrEqualTo(16 - .01));
        expect(picture.right, lessThanOrEqualTo(692 - 16 + .01));
        final controls = t.getRect(key('fold-column'));
        final gap = hand == Hand.right
            ? controls.left - picture.right
            : picture.left - controls.right;
        expect(gap, greaterThanOrEqualTo(16 - .01));
      },
    );
  }
  testWidgets(
    'photo page settle is monotonic and keeps expensive child builds cached',
    (t) async {
      final z = ZoomController();
      var builds = 0;
      await t.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: 360,
            height: 600,
            child: ZoomView(
              controller: z,
              aspect: 1.5,
              builder: (_, _) {
                builds++;
                return const ColoredBox(
                  key: ValueKey('image-content'),
                  color: Colors.blue,
                );
              },
            ),
          ),
        ),
      );
      final rest = t.getRect(key('image-content')).center.dx;
      z.pageDrag(-80);
      await t.pump();
      final before = builds;
      z.pageCancel();
      await t.pump();
      var previous = t.getRect(key('image-content')).center.dx;
      for (var i = 0; i < 12; i++) {
        await t.pump(const Duration(milliseconds: 40));
        final current = t.getRect(key('image-content')).center.dx;
        expect(current, greaterThanOrEqualTo(previous - .01));
        expect(current, lessThanOrEqualTo(rest + .01));
        previous = current;
      }
      expect(previous, closeTo(rest, .01));
      expect(
        builds,
        before,
        reason: 'paging changes a transform, not the photo subtree',
      );
      z.zoomTo(2);
      await t.pump();
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 40));
      }
      expect(z.scale, closeTo(2, .0001));
      expect(
        builds,
        before,
        reason: 'zoom settle retains the photo subtree too',
      );
    },
  );
  testWidgets(
    'painted pad and strip use the same global endpoint progress as work surface',
    (t) async {
      final app = await openLayout(t, const Size(692, 763));
      final ctl = t.widget<PadRow>(find.byType(PadRow)).ctl;
      final list = app.editable;
      final delta =
          list.indexWhere((p) => p.title == '街角咖啡') -
          list.indexWhere((p) => p.id == ctl.photoId());
      final starts = [
        t.getRect(key('fold-work')),
        t.getRect(key('pad-light')),
        t.getRect(key('strip-light')),
      ];
      ctl.onSwipe(delta);
      await t.pump();
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      final ends = [
        t.getRect(key('fold-work')),
        t.getRect(key('pad-light')),
        t.getRect(key('strip-light')),
      ];
      ctl.onSwipe(-delta);
      await t.pump();
      await t.pump();
      await t.pump(const Duration(milliseconds: 175));
      final middle = [
        t.getRect(key('fold-work')),
        t.getRect(key('pad-light')),
        t.getRect(key('strip-light')),
      ];
      final progress =
          (middle[0].left - ends[0].left) / (starts[0].left - ends[0].left);
      for (var i = 1; i < 3; i++) {
        final expected = Rect.lerp(ends[i], starts[i], progress)!;
        expect((middle[i].topLeft - expected.topLeft).distance, lessThan(.1));
        expect(
          (middle[i].bottomRight - expected.bottomRight).distance,
          lessThan(.1),
        );
      }
    },
  );
  testWidgets(
    'layout resize reports its final viewport once instead of per animation tick',
    (t) async {
      final motion = AnimationController(
        vsync: t,
        value: 0,
        duration: const Duration(milliseconds: 350),
      );
      final z = ZoomController();
      var reports = 0;
      await t.pumpWidget(
        MaterialApp(
          home: AnimatedBuilder(
            animation: motion,
            builder: (_, _) => ZoomView(
              controller: z,
              aspect: 1.5,
              layoutMotion: motion,
              frameOverride: Size(
                300 + 60 * motion.value,
                200 + 40 * motion.value,
              ),
              onViewport: (_, _, _) => reports++,
              builder: (_, _) => const ColoredBox(color: Colors.blue),
            ),
          ),
        ),
      );
      final before = reports;
      motion.animateTo(1);
      await t.pump();
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(milliseconds: 50));
        expect(reports, before);
      }
      await t.pump(const Duration(milliseconds: 51));
      await t.pump();
      expect(reports, before + 1);
      await t.pumpWidget(const SizedBox());
      motion.dispose();
    },
  );
  testWidgets('same geometry still reports a new photo source once', (t) async {
    final z = ZoomController();
    var reports = 0;
    var source = 'photo-a';
    late StateSetter update;
    await t.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (_, setState) {
            update = setState;
            return ZoomView(
              controller: z,
              aspect: 1.5,
              viewportKey: source,
              onViewport: (_, _, _) => reports++,
              builder: (_, _) => const ColoredBox(color: Colors.blue),
            );
          },
        ),
      ),
    );
    expect(reports, 1);
    update(() => source = 'photo-b');
    await t.pump();
    expect(reports, 2);
    update(() {});
    await t.pump();
    expect(
      reports,
      2,
      reason: 'new closures alone do not reset source identity',
    );
  });
}
