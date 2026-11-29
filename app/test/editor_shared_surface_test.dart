import 'package:dapple/screens/editor/pad_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'editor_layout_refinement_test.dart' show openLayout, key;
import 'fold_layout_test.dart' show openFold, vFold, hFold;
import 'support/harness.dart' show shot;

void expectShared(WidgetTester t) {
  final surface = key('shared-fold-surface');
  expect(surface, findsOneWidget);
  expect(t.widget<DecoratedBox>(surface).decoration, isA<BoxDecoration>());
  expect(key('fold-info-surface'), findsNothing);
  expect(key('fold-work-surface'), findsNothing);
  final union = t.getRect(key('fold-info')).expandToInclude(t.getRect(key('fold-work')));
  expect(t.getRect(surface), union);
}

void main() {
  for (final portrait in [false, true]) {
    testWidgets('ordinary ${portrait ? 'column' : 'bench'} uses one continuous decorated work surface', (t) async {
      await openLayout(t, const Size(692, 763), portrait: portrait);
      expectShared(t);
      await shot(t, 'shared_surface_${portrait ? 'column' : 'bench'}');
      expect(t.takeException(), isNull);
    });
  }
  testWidgets('the same single work surface survives direct and interrupted composition morphs', (t) async {
    final app = await openLayout(t, const Size(692, 763));
    final ctl = t.widget<PadRow>(find.byType(PadRow)).ctl;
    expectShared(t);
    final surface = key('shared-fold-surface').evaluate().single;
    final pad = key('pad-light').evaluate().single;
    final list = app.editable;
    final delta = list.indexWhere((p) => p.title == '街角咖啡') - list.indexWhere((p) => p.id == ctl.photoId());
    ctl.onSwipe(delta);
    await t.pump(); await t.pump();
    for (var i = 0; i < 3; i++) {
      await t.pump(const Duration(milliseconds: 50));
      expectShared(t);
      expect(key('shared-fold-surface').evaluate().single, same(surface));
      expect(key('pad-light').evaluate().single, same(pad));
    }
    await shot(t, 'shared_surface_transition');
    ctl.onSwipe(-delta);
    await t.pump(); await t.pump(const Duration(milliseconds: 400));
    expectShared(t);
    expect(key('shared-fold-surface').evaluate().single, same(surface));
    expect(t.takeException(), isNull);
  });
  for (final portrait in [false, true]) {
    testWidgets('a fully unfolded zero-thickness crease shares one surface, portrait=$portrait', (t) async {
      const size = Size(692, 763);
      await openFold(t, size, fold: vFold(size), title: portrait ? '街角咖啡' : '外滩夕阳');
      expectShared(t);
      expect(t.takeException(), isNull);
    });
  }
  for (final half in [false, true]) {
    testWidgets('a real ${half ? 'half-open horizontal' : 'vertical'} fold keeps the necessary surface partitions', (t) async {
      const size = Size(904, 832);
      await openFold(t, size, fold: half ? hFold(size) : const Rect.fromLTWH(446, 0, 12, 832), half: half);
      expect(key('shared-fold-surface'), findsNothing);
      final info = t.getRect(key('fold-info'));
      final work = t.getRect(key('fold-work'));
      expect(info.overlaps(work), isFalse);
      if (half) {
        expect(info.top, greaterThan(size.height / 2));
        expect(work.top, greaterThan(size.height / 2));
      } else {
        expect(info.right, lessThanOrEqualTo(size.width / 2));
        expect(work.left, greaterThanOrEqualTo(size.width / 2));
      }
      expect(t.takeException(), isNull);
    });
  }
}
