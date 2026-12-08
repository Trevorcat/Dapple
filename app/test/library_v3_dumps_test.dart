// Evidence dumps of the renovated home / library / tools pages (step C): the same scenes before and after. Run with
//   flutter test test/library_v3_dumps_test.dart --dart-define=DUMP_TAG=after
// and the PNGs land in test/goldens/library_v3/<tag>_<window>_<mode>_<state>.png. Without the define nothing is written (the test only
// checks that every scene builds without an exception, which keeps it cheap in the full run). A scene whose entry does not exist
// yet (the "more filters" sheet before step C) is dumped as the page it is reached from.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dapple/services/merge_engine.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/screens/tools/launcher.dart';
import 'package:dapple/services/tool_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

const _tag = String.fromEnvironment('DUMP_TAG');

class Win {
  const Win(this.name, this.size, {this.fold});
  final String name;
  final Size size;
  final ui.Rect? fold;
}

const phone360 = Win('phone360', Size(360, 780));
const phone412 = Win('phone412', Size(412, 915));
const outer351 = Win('outer351', Size(351, 805));
final inner904 = Win('inner904', const Size(904, 832), fold: const ui.Rect.fromLTWH(452, 0, 0, 832));
const land805 = Win('land805', Size(805, 351));

class _MergeBuild implements MergeEngine {
  @override
  bool get available => true;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

Future<AppState> openScene(WidgetTester t, Win w, {bool dark = false, double text = 1, DemoScenario sc = DemoScenario.normal}) async {
  const dpr = 3.0;
  t.view.devicePixelRatio = dpr;
  t.view.physicalSize = w.size * dpr;
  t.view.padding = const FakeViewPadding(top: 32 * dpr, bottom: 20 * dpr);
  t.view.viewPadding = const FakeViewPadding(top: 32 * dpr, bottom: 20 * dpr);
  t.view.displayFeatures = [if (w.fold != null) ui.DisplayFeature(bounds: w.fold!, type: ui.DisplayFeatureType.fold, state: ui.DisplayFeatureState.postureFlat)];
  t.platformDispatcher.textScaleFactorTestValue = text;
  addTearDown(() {
    t.view.reset();
    t.platformDispatcher.clearTextScaleFactorTestValue();
  });
  final app = AppState.demo(scenario: sc)..engine = _MergeBuild();
  await pumpDapple(t, app, dark: dark);
  await t.pump(const Duration(milliseconds: 400));
  expect(t.takeException(), isNull);
  return app;
}

Future<void> shot(WidgetTester t, String name) async {
  await t.pump(const Duration(milliseconds: 300));
  expect(t.takeException(), isNull, reason: name);
  if (_tag.isEmpty) return;
  await t.runAsync(() async {
    final b = shotKey.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final img = await b.toImage(pixelRatio: 1.5);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    File('test/goldens/library_v3/${_tag}_$name.png')
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}

Finder k(String key) => find.byKey(ValueKey(key));

Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 120));
  }
}

String _m(bool dark) => dark ? 'dark' : 'light';

void main() {
  for (final w in [phone360, phone412, outer351, inner904, land805]) {
    for (final dark in [false, true]) {
      if (dark && !w.name.startsWith('phone')) continue;
      testWidgets('grid with date groups ${w.name} ${_m(dark)}', (t) async {
        await openScene(t, w, dark: dark);
        await shot(t, '${w.name}_${_m(dark)}_grid');
      });
    }
  }

  for (final w in [phone360, inner904]) {
    for (final dark in [false, true]) {
      if (dark && w != phone360) continue;
      final m = _m(dark);
      testWidgets('more filters sheet ${w.name} $m', (t) async {
        await openScene(t, w, dark: dark);
        final more = k('filter-more');
        if (more.evaluate().isNotEmpty) {
          await t.tap(more);
          await settle(t);
        }
        await shot(t, '${w.name}_${m}_filter_more');
      });
      testWidgets('multi-select with bar ${w.name} $m', (t) async {
        final app = await openScene(t, w, dark: dark);
        final done = app.photos.where((p) => p.status.name == 'done' && p.kind.name == 'photo').toList();
        await t.longPress(find.byKey(ValueKey('tile-${done[0].id}')));
        await t.pump(const Duration(milliseconds: 100));
        await t.tap(find.byKey(ValueKey('tile-${done[1].id}')));
        await settle(t);
        await shot(t, '${w.name}_${m}_select');
      });
      testWidgets('recently deleted with an album original ${w.name} $m', (t) async {
        final app = await openScene(t, w, dark: dark);
        final done = app.photos.where((p) => p.status.name == 'done' && p.kind.name == 'photo').toList();
        done[0].uri = 'content://media/external/images/media/101';
        await app.trashPhotos([done[0]]);
        await app.trashPhotos([done[1]]);
        await settle(t);
        await t.pump(const Duration(seconds: 9)); // the undo toast is gone
        await settle(t);
        final entry = find.textContaining('最近删除 ·');
        await t.ensureVisible(entry.first);
        await t.tap(entry.first);
        await settle(t);
        await shot(t, '${w.name}_${m}_trash_list');
      });
      testWidgets('delete toast with undo ${w.name} $m', (t) async {
        final app = await openScene(t, w, dark: dark);
        final done = app.photos.where((p) => p.status.name == 'done' && p.kind.name == 'photo').toList();
        await app.trashPhotos([done[0]]);
        await t.pump(const Duration(milliseconds: 400));
        await shot(t, '${w.name}_${m}_toast_undo');
        await t.pump(const Duration(seconds: 10));
      });
      testWidgets('empty first run ${w.name} $m', (t) async {
        await openScene(t, w, dark: dark, sc: DemoScenario.empty);
        await shot(t, '${w.name}_${m}_empty_first');
      });
      testWidgets('empty no results ${w.name} $m', (t) async {
        final app = await openScene(t, w, dark: dark);
        app.selectFilter(LibraryFilter.exported);
        for (final p in app.allPhotos) {
          p.exported = false;
        }
        app.selectFilter(null);
        app.selectFilter(LibraryFilter.exported);
        await settle(t);
        await shot(t, '${w.name}_${m}_empty_results');
      });
      testWidgets('tools page ${w.name} $m', (t) async {
        final app = await openScene(t, w, dark: dark);
        final done = app.photos.where((p) => p.status.name == 'done' && p.kind.name == 'photo').toList();
        app.enterSelect(done[0].id);
        app.toggleSelect(done[1].id);
        app.toggleSelect(done[2].id);
        final ctx = t.element(find.byType(Scaffold).first);
        // ignore: unawaited_futures
        openComposeFromSelection(ctx, app, ToolKind.hdr);
        await settle(t);
        await shot(t, '${w.name}_${m}_tools');
      });
    }
  }

  for (final dark in [false, true]) {
    testWidgets('text 200 % ${_m(dark)}', (t) async {
      final app = await openScene(t, phone360, dark: dark, text: 2);
      await shot(t, 'phone360_${_m(dark)}_text200');
      final done = app.photos.where((p) => p.status.name == 'done' && p.kind.name == 'photo').toList();
      app.enterSelect(done[0].id);
      await settle(t);
      await shot(t, 'phone360_${_m(dark)}_text200_select');
    });
  }

  testWidgets('delete in the selection bar needs no confirmation (C2)', (t) async {
    final app = await openScene(t, phone360);
    final done = app.photos.where((p) => p.status.name == 'done' && p.kind.name == 'photo').toList();
    await t.longPress(find.byKey(ValueKey('tile-${done[0].id}')));
    await settle(t);
    await t.tap(k('sel-trash'));
    await settle(t);
    expect(find.byKey(const ValueKey('confirm-trash')), findsNothing);
    expect(app.recentlyDeleted.map((p) => p.id), contains(done[0].id));
    expect(app.selectMode, isFalse);
    await t.pump(const Duration(seconds: 10));
  });
}
