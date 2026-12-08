import 'package:dapple/widgets/material/ceramic.dart';
import 'package:dapple/model/params.dart';
import 'package:dapple/model/pad_model.dart';
import 'package:dapple/screens/editor/editor_page.dart';
import 'package:dapple/screens/editor/editor_overlays.dart';
import 'package:dapple/screens/editor/pad_panel.dart';
import 'package:dapple/screens/editor/zoom_view.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';
import 'editor_v2_test.dart' show settle;

Finder key(String value) => find.byKey(ValueKey(value));

Future<AppState> openLayout(
  WidgetTester t,
  Size size, {
  bool portrait = false,
  int hand = 2,
  double textScale = 1,
  bool browse = false,
  bool dark = false,
  bool reduce = false,
}) async {
  useWindow(t, size);
  await loadTestFonts();
  final app = AppState.demo();
  app.settings.handedness = hand;
  final photo = app.photos.firstWhere(
    (p) => p.title == (portrait ? '街角咖啡' : '外滩夕阳') && p.id.startsWith('d'),
  );
  await t.pumpWidget(
    RepaintBoundary(
      key: shotKey,
      child: MaterialApp(
        theme: buildTheme(dark ? Brightness.dark : Brightness.light),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            disableAnimations: reduce,
          ),
          child: child!,
        ),
        home: EditorPage(
          app: app,
          photoId: photo.id,
          initialGroup: browse ? null : EGroup.light,
          resamplePointers: false,
        ),
      ),
    ),
  );
  await settle(t, 10);
  return app;
}

Rect frameRect(WidgetTester t) {
  final stage = t.getRect(key('zoom-stage'));
  final zoom = t.widget<ZoomView>(key('zoom-stage')).controller;
  return Rect.fromCenter(
    center: stage.center,
    width: zoom.frame.width,
    height: zoom.frame.height,
  );
}

void main() {
  for (final size in [
    const Size(320, 740),
    const Size(692, 763),
    const Size(763, 692),
    const Size(805, 351),
  ]) {
    testWidgets('menu anchors below more and fit clears toolbar at $size', (
      t,
    ) async {
      await openLayout(t, size);
      final toolbar = t.getRect(find.byType(EditorTopBar));
      expect(frameRect(t).top, greaterThanOrEqualTo(toolbar.bottom + 8 - .1));
      final more = t.getRect(key('toolbar-more'));
      await t.tap(key('toolbar-more'));
      await t.pump();
      final publish = t.getRect(key('menu-publish'));
      // the menu hangs 8 dp under the button (narrow windows put what the bar could not hold above 发布…, C11)
      final sheet = t.getRect(find.ancestor(of: key('menu-publish'), matching: find.byType(CeramicSurface)).first);
      expect(sheet.top - more.bottom, closeTo(8, 1));
      expect(publish.right, lessThanOrEqualTo(size.width - 8));
      expect(t.takeException(), isNull);
    });
  }
  testWidgets('phone browse fit clears toolbar and dock', (t) async {
    await openLayout(t, const Size(360, 780), browse: true);
    expect(
      frameRect(t).top,
      greaterThanOrEqualTo(t.getRect(find.byType(EditorTopBar)).bottom + 8),
    );
    expect(
      frameRect(t).bottom,
      lessThanOrEqualTo(t.getRect(key('dock-EGroup.light')).top),
    );
  });
  for (final hand in [1, 2]) {
    for (final scale in [1.0, 1.6]) {
      testWidgets(
        'portrait full width pad and horizontal strip hand=$hand scale=$scale',
        (t) async {
          await openLayout(
            t,
            const Size(692, 763),
            portrait: true,
            hand: hand,
            textScale: scale,
          );
          final strip = t.getRect(key('strip-light'));
          final pad = t.getRect(key('pad-light'));
          expect(strip.width, greaterThan(strip.height * 2));
          expect(pad.width, closeTo(strip.width, 1));
          expect(pad.height / pad.width, inInclusiveRange(.65, 1.3));
          expect(strip.bottom, lessThanOrEqualTo(pad.top));
          if (hand == 2 && scale == 1) await shot(t, 'refined_fold_portrait');
          expect(t.takeException(), isNull);
        },
      );
    }
  }
  testWidgets(
    'bench column morph preserves work element and redirects from current rectangles',
    (t) async {
      final app = await openLayout(t, const Size(692, 763));
      await shot(t, 'refined_fold_bench');
      final padElement = key('pad-light').evaluate().single;
      final before = t.getRect(key('pad-light'));
      final frameBefore = frameRect(t);
      final barBefore = t.getRect(find.byType(EditorTopBar));
      final moreBefore = t.getRect(key('toolbar-more'));
      final ctl = t.widget<PadRow>(find.byType(PadRow)).ctl;
      final list = app.editable;
      final current = list.indexWhere((p) => p.id == ctl.photoId());
      final target = list.indexWhere((p) => p.title == '街角咖啡');
      final delta = target - current;
      ctl.onSwipe(delta);
      await t.pump();
      expect(key('pad-light').evaluate().single, same(padElement));
      expect(
        (t.getRect(key('pad-light')).center - before.center).distance,
        lessThan(2),
      );
      expect((frameRect(t).center - frameBefore.center).distance, lessThan(2));
      expect(
        (t.getRect(find.byType(EditorTopBar)).center - barBefore.center)
            .distance,
        lessThan(2),
      );
      expect(
        (t.getRect(key('toolbar-more')).center - moreBefore.center).distance,
        lessThan(2),
      );
      await t.pump(); // Start the layout ticker without advancing wall time.
      await t.pump(const Duration(milliseconds: 150));
      final mid = t.getRect(key('pad-light'));
      expect((mid.center - before.center).distance, greaterThan(5));
      await shot(t, 'refined_fold_transition');
      ctl.onSwipe(-delta);
      await t.pump();
      expect(
        (t.getRect(key('pad-light')).center - mid.center).distance,
        lessThan(2),
      );
      await t.pump(const Duration(milliseconds: 450));
      expect(key('pad-light').evaluate().single, same(padElement));
      expect(find.byKey(const ValueKey('fold-cluster')), findsNothing);
      expect(t.takeException(), isNull);
    },
  );
  testWidgets(
    'horizontal strength increases to the right and reset keeps the same pad',
    (t) async {
      await openLayout(t, const Size(692, 763), portrait: true);
      final ctl = t.widget<PadRow>(find.byType(PadRow)).ctl;
      final pad = key('pad-light').evaluate().single;
      final strip = t.getRect(key('strip-light'));
      final before = ctl.padView(PadCat.light).a;
      await t.dragFrom(strip.center, Offset(strip.width * .3, 0));
      await settle(t);
      expect(ctl.padView(PadCat.light).a, greaterThan(before));
      await t.tap(key('reset-light'));
      await settle(t);
      expect(ctl.padView(PadCat.light).a, closeTo(.5, .01));
      expect(key('pad-light').evaluate().single, same(pad));
    },
  );
  for (final size in [const Size(360, 780), const Size(692, 763)]) {
    testWidgets(
      'same-region aspect update reaches the true fitted ratio at $size',
      (t) async {
        final app = await openLayout(t, size);
        final ctl = t.widget<PadRow>(find.byType(PadRow)).ctl;
        app.applyEdit(ctl.photoId(), (e) => e.copyWith(crop: '4:3'));
        await t.pump();
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        final zoom = t.widget<ZoomView>(key('zoom-stage')).controller;
        expect(zoom.frame.width / zoom.frame.height, closeTo(4 / 3, .001));
        final content = t.getSize(
          find
              .descendant(
                of: key('photo-content-contain'),
                matching: find.byType(SizedBox),
              )
              .first,
        );
        expect(content.width / content.height, closeTo(4 / 3, .001));
        expect(t.takeException(), isNull);
      },
    );
  }
  testWidgets(
    'dark rotated inner screen retains controls during direct portrait morph',
    (t) async {
      final app = await openLayout(
        t,
        const Size(763, 692),
        hand: 1,
        dark: true,
      );
      final ctl = t.widget<PadRow>(find.byType(PadRow)).ctl;
      final element = key('pad-light').evaluate().single;
      final list = app.editable;
      final delta =
          list.indexWhere((p) => p.title == '街角咖啡') -
          list.indexWhere((p) => p.id == ctl.photoId());
      ctl.onSwipe(delta);
      await t.pump();
      await t.pump();
      for (var i = 0; i < 7; i++) {
        await t.pump(const Duration(milliseconds: 50));
        expect(key('pad-light').evaluate().single, same(element));
      }
      final strip = t.getRect(key('strip-light'));
      expect(strip.width, greaterThan(strip.height * 2));
      expect(frameRect(t).width / frameRect(t).height, closeTo(2 / 3, .001));
      expect(t.getRect(key('fold-swap')).height, greaterThanOrEqualTo(44));
      await shot(t, 'refined_fold_portrait_dark');
      expect(t.takeException(), isNull);
    },
  );
  testWidgets('reduced motion finishes the same shared layout within 150ms', (
    t,
  ) async {
    final app = await openLayout(t, const Size(692, 763), reduce: true);
    final ctl = t.widget<PadRow>(find.byType(PadRow)).ctl;
    final list = app.editable;
    ctl.onSwipe(
      list.indexWhere((p) => p.title == '街角咖啡') -
          list.indexWhere((p) => p.id == ctl.photoId()),
    );
    await t.pump();
    await t.pump();
    await t.pump(const Duration(milliseconds: 151));
    expect(frameRect(t).width / frameRect(t).height, closeTo(2 / 3, .001));
    expect(t.getRect(key('strip-light')).height, closeTo(48, .01));
    expect(t.takeException(), isNull);
  });
}
