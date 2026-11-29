import 'package:dapple/screens/editor/zoom_view.dart';
import 'package:dapple/screens/editor/pad_panel.dart';
import 'package:dapple/screens/editor/page_photo_preview.dart';
import 'package:dapple/models.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'editor_layout_refinement_test.dart' show openLayout, key;
import 'support/harness.dart' show shot;

void main() {
  for (final size in [
    const Size(692, 763),
    const Size(763, 692),
    const Size(600, 660),
  ]) {
    for (final hand in [1, 2]) {
      testWidgets(
        'column aligns actual photo and panel and centers the pair: $size hand=$hand',
        (t) async {
          await openLayout(
            t,
            size,
            portrait: true,
            hand: hand,
            textScale: size.width == 600 ? 1.8 : 1,
          );
          final image = t.getRect(key('photo-source-raster'));
          final panel = t.getRect(key('fold-column'));
          expect(image.top, closeTo(panel.top, .1));
          expect(image.bottom, closeTo(panel.bottom, .1));
          expect(image.top - 100, closeTo(size.height - 24 - image.bottom, .1));
          expect(image.left, greaterThanOrEqualTo(16 - .1));
          expect(image.right, lessThanOrEqualTo(size.width - 16 + .1));
          expect(
            hand == 2 ? panel.left - image.right : image.left - panel.right,
            closeTo(16, .1),
          );
          if (size.width == 692 && hand == 2) {
            await shot(t, 'column_aligned_default');
          }
          expect(t.takeException(), isNull);
        },
      );
    }
  }
  testWidgets(
    'column zoom reveals vertically without moving base frame or finger anchor',
    (t) async {
      await openLayout(t, const Size(692, 763), portrait: true);
      final z = t.widget<ZoomView>(key('zoom-stage')).controller;
      final base = z.frame;
      final center = t.getRect(key('photo-source-raster')).center;
      final idleClip = z.visibleViewport;
      for (final scale in [1.01, 1.2, 2.0]) {
        z.zoomTo(scale);
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        expect(z.frame, base);
        expect(
          (t.getRect(key('photo-source-raster')).center - center).distance,
          lessThan(.1),
        );
        expect(z.visibleViewport.height, greaterThan(idleClip.height));
      }
      await shot(t, 'column_vertical_zoom');
      z.reset(animate: true);
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(z.visibleViewport, idleClip);
      expect(z.frame, base);
      expect(t.takeException(), isNull);
    },
  );
  testWidgets(
    'three distinct pages follow drag, reverse cancels, commit happens once after arrival',
    (t) async {
      final z = ZoomController();
      var commits = 0;
      var index = 0;
      late StateSetter update;
      Widget picture(String id, Color color, double aspect) => Center(
        child: AspectRatio(
          aspectRatio: aspect,
          child: ColoredBox(key: ValueKey(id), color: color),
        ),
      );
      await t.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: 360,
            height: 600,
            child: StatefulBuilder(
              builder: (_, setState) {
                update = setState;
                return ZoomView(
                  controller: z,
                  aspect: index == 0 ? 1 : 1.5,
                  previous: picture('previous-page', Colors.blue, .6),
                  next: picture('next-page', Colors.green, 1.5),
                  builder: (_, _) => ColoredBox(
                    key: ValueKey(
                      index == 0 ? 'current-page' : 'committed-page',
                    ),
                    color: index == 0 ? Colors.red : Colors.green,
                  ),
                );
              },
            ),
          ),
        ),
      );
      final rest = t.getRect(key('current-page')).center;
      z.pageDrag(-120);
      await t.pump();
      expect(
        t.getRect(key('next-page')).left,
        lessThan(t.getRect(find.byType(ZoomView)).right),
      );
      expect(t.getRect(key('previous-page')).width, greaterThan(0));
      z.pageDrag(100);
      await t.pump();
      z.pageEnd(-20, 0, (_) {
        commits++;
      });
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(commits, 0);
      expect(
        (t.getRect(key('current-page')).center - rest).distance,
        lessThan(.1),
      );
      z.pageDrag(-180);
      await t.pump();
      z.pageEnd(-180, -700, (_) {
        commits++;
        update(() => index = 1);
      });
      expect(
        commits,
        0,
        reason: 'editor state stays on the current photo until the neighbor arrives',
      );
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      await t.pump();
      expect(commits, 1);
      expect(
        (t.getRect(key('committed-page')).center - rest).distance,
        lessThan(.1),
      );
      expect(t.takeException(), isNull);
    },
  );
  for (final reduce in [false, true]) {
    testWidgets(
      'editor neighbors retain their sources and edits until arrival, reduced=$reduce',
      (t) async {
        final app = await openLayout(
          t,
          const Size(692, 763),
          portrait: true,
          reduce: reduce,
        );
        final ctl = t.widget<PadRow>(find.byType(PadRow)).ctl;
        final z = t.widget<ZoomView>(key('zoom-stage')).controller;
        final id = ctl.photoId();
        final photos = app.editable;
        final at = photos.indexWhere((p) => p.id == id);
        final next = photos[(at + 1) % photos.length];
        final prev = photos[(at - 1 + photos.length) % photos.length];
        final oldEdit = app.photoById(id)!.edit;
        expect(key('page-preview-${prev.id}'), findsOneWidget);
        final element = key('page-preview-${next.id}').evaluate().single;
        z.pageDrag(-100);
        await t.pump();
        if (!reduce) await shot(t, 'column_paging_preview');
        expect(ctl.photoId(), id);
        expect(key('page-preview-${next.id}').evaluate().single, same(element));
        z.pageDrag(80);
        await t.pump();
        z.pageEnd(-20, 0, ctl.onSwipe);
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        expect(ctl.photoId(), id);
        z.pageDrag(-90);
        await t.pump();
        final incoming = t.getRect(key('page-preview-${next.id}'));
        z.pageEnd(-90, -900, ctl.onSwipe);
        expect(ctl.photoId(), id);
        await t.pump();
        await t.pump(Duration(milliseconds: reduce ? 149 : 349));
        expect(
          ctl.photoId(),
          id,
          reason: 'only arrival commits the editable photo',
        );
        final before = t.getRect(key('page-preview-${next.id}'));
        expect(before.center.dx, lessThan(incoming.center.dx));
        await t.pump(const Duration(milliseconds: 2));
        await t.pump();
        expect(ctl.photoId(), next.id);
        final after = t.getRect(key('photo-source-raster'));
        expect((before.center - after.center).distance, lessThan(1));
        expect(before.width, closeTo(after.width, 1));
        expect(before.height, closeTo(after.height, 1));
        expect(app.photoById(id)!.edit, same(oldEdit));
        await t.pump(const Duration(milliseconds: 500));
        expect(ctl.photoId(), next.id);
        expect(t.takeException(), isNull);
      },
    );
  }
  testWidgets(
    'unavailable neighbor preview is a quiet fallback and missing neighbors cancel',
    (t) async {
      final app = AppState.demo();
      final photo = Photo(
        id: 'missing',
        name: 'missing.jpg',
        addedMs: 0,
        previewPath: 'missing-preview-file.jpg',
      );
      final z = ZoomController();
      var commits = 0;
      await t.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Column(
            children: [
              SizedBox(
                height: 200,
                child: PagePhotoPreview(app: app, photo: photo, aspect: 1.5),
              ),
              Expanded(
                child: ZoomView(
                  controller: z,
                  aspect: 1,
                  builder: (_, _) => const ColoredBox(color: Colors.red),
                ),
              ),
            ],
          ),
        ),
      );
      await t.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });
      await t.pump();
      await t.pump();
      expect(key('page-preview-missing'), findsOneWidget);
      z.pageDrag(-250);
      z.pageEnd(-250, -900, (_) => commits++);
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(commits, 0);
      expect(t.takeException(), isNull);
    },
  );
  testWidgets('grabbing a settling page and reversing commits only the final direction', (t) async {
    final z = ZoomController();
    final commits = <int>[];
    await t.pumpWidget(MaterialApp(home: ZoomView(controller: z, aspect: 1,
      previous: const ColoredBox(color: Colors.blue), next: const ColoredBox(color: Colors.green),
      builder: (_, _) => const ColoredBox(color: Colors.red))));
    z.pageDrag(-180); z.pageEnd(-180, -900, commits.add);
    await t.pump(); await t.pump(const Duration(milliseconds: 100));
    z.pageDrag(420); await t.pump();
    z.pageEnd(240, 900, commits.add);
    await t.pump(); await t.pump(const Duration(milliseconds: 400));
    expect(commits, [-1]);
    await t.pump(const Duration(milliseconds: 400));
    expect(commits, [-1]);
  });
  testWidgets(
    'revealed viewport affects pan clamp and native visible coordinates without recentering',
    (t) async {
      final z = ZoomController();
      Rect? reported;
      await t.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 200,
              height: 300,
              child: ZoomView(
                controller: z,
                aspect: 2 / 3,
                padding: EdgeInsets.zero,
                verticalReveal: const EdgeInsets.symmetric(vertical: 50),
                onViewport: (v, _, _) => reported = v,
                builder: (_, _) => const ColoredBox(color: Colors.red),
              ),
            ),
          ),
        ),
      );
      await t.pump();
      const focal = Offset(80, 90), baseCenter = Offset(100, 150);
      z.scaleStart(focal);
      for (final scale in [1.01, 1.2, 1.3, 1.34, 2.0]) {
        z.scaleUpdate(focal, scale);
        expect(((focal - baseCenter) * scale + baseCenter + z.offset - focal).distance, lessThan(.01),
          reason: 'revealing more clip must not move the source point under the fingers');
      }
      z.reset();
      z.scaleStart(focal);
      z.scaleUpdate(focal, 1.34);
      final heldOffset = z.offset;
      z.scaleEnd(Offset.zero);
      expect(z.offset, heldOffset, reason: 'release starts a settle rather than jumping to the expanded edge');
      await t.pump(); await t.pump(const Duration(milliseconds: 400));
      expect(z.offset.dy, closeTo(1, .001));
      z.reset();
      z.scaleStart(const Offset(100, 150));
      z.scaleUpdate(const Offset(100, 150), 2);
      z.scaleEnd(Offset.zero);
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(z.offset, Offset.zero);
      expect(reported!.height, closeTo(400 / 600, .001));
      z.panBy(const Offset(0, 1000));
      expect(
        z.offset.dy,
        closeTo(100, .001),
        reason: 'expanded clip reduces the travel needed to reach the true photo edge',
      );
      z.reset();
      await t.pump();
      expect(z.visibleViewport, const Rect.fromLTWH(0, 0, 200, 300));
    },
  );
}
