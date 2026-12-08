// Evidence dumps of the renovated editor (step B): the same scenes before and after. Run with
//   flutter test test/editor_v3_dumps_test.dart --dart-define=DUMP_TAG=after
// and the PNGs land in test/goldens/editor_v3/<tag>_<window>_<mode>_<state>.png. Without the define nothing is written (the test
// only checks that every scene builds without an exception, which keeps it cheap in the full run).
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:dapple/model/params.dart';
import 'package:dapple/screens/editor/editor_page.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'editor_v2_test.dart' show Finger, settle;
import 'local_ai_test.dart' show FakeLocalAi;
import 'support/film_fixture.dart';
import 'support/harness.dart';

const _tag = String.fromEnvironment('DUMP_TAG');

class Win {
  const Win(this.name, this.size, {this.fold, this.half = false});
  final String name;
  final Size size;
  final ui.Rect? fold;
  final bool half;
}

const phone360 = Win('phone360', Size(360, 780));
const phone412 = Win('phone412', Size(412, 915));
const outer351 = Win('outer351', Size(351, 805));
final inner904 = Win('inner904', const Size(904, 832), fold: const ui.Rect.fromLTWH(452, 0, 0, 832));
final half412 = Win('half412', const Size(412, 1004), fold: const ui.Rect.fromLTWH(0, 502, 412, 0), half: true);
const land805 = Win('land805', Size(805, 351));

Future<(AppState, String)> openScene(WidgetTester t, Win w, {bool dark = false, EGroup group = EGroup.light, double text = 1, FakeLocalAi? ai, String title = '外滩夕阳'}) async {
  const dpr = 3.0;
  t.view.devicePixelRatio = dpr;
  t.view.physicalSize = w.size * dpr;
  t.view.padding = const FakeViewPadding(top: 32 * dpr, bottom: 20 * dpr);
  t.view.viewPadding = const FakeViewPadding(top: 32 * dpr, bottom: 20 * dpr);
  t.view.displayFeatures = [
    if (w.fold != null)
      ui.DisplayFeature(bounds: w.fold!, type: ui.DisplayFeatureType.fold, state: w.half ? ui.DisplayFeatureState.postureHalfOpened : ui.DisplayFeatureState.postureFlat),
  ];
  t.platformDispatcher.textScaleFactorTestValue = text;
  addTearDown(() {
    t.view.reset();
    t.platformDispatcher.clearTextScaleFactorTestValue();
  });
  await loadTestFonts();
  final app = AppState.demo();
  app.film = testFilmCatalog;
  final id = app.photos.firstWhere((p) => p.title == title && p.id.startsWith('d')).id;
  await t.pumpWidget(RepaintBoundary(
    key: shotKey,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildTheme(Brightness.light),
      darkTheme: buildTheme(Brightness.dark),
      themeMode: dark ? ThemeMode.dark : ThemeMode.light,
      home: EditorPage(app: app, photoId: id, resamplePointers: false, initialGroup: group, localAi: ai ?? FakeLocalAi()),
    ),
  ));
  await settle(t, 8);
  expect(t.takeException(), isNull);
  return (app, id);
}

Future<void> shot(WidgetTester t, String name) async {
  await settle(t, 4);
  expect(t.takeException(), isNull, reason: name);
  if (_tag.isEmpty) return;
  await t.runAsync(() async {
    final b = shotKey.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final img = await b.toImage(pixelRatio: 1.5);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    File('test/goldens/editor_v3/${_tag}_$name.png')
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}

Finder k(String key) => find.byKey(ValueKey(key));

Future<void> tapK(WidgetTester t, String key) async {
  await t.tap(k(key));
  await settle(t, 6);
}

void main() {
  measures();
  for (final w in [phone360, phone412, outer351, inner904, half412, land805]) {
    for (final dark in [false, true]) {
      if (!dark || w.name.startsWith('phone')) {
        testWidgets('default ${w.name} ${dark ? 'dark' : 'light'}', (t) async {
          await openScene(t, w, dark: dark);
          await shot(t, '${w.name}_${dark ? 'dark' : 'light'}_default');
        });
      }
    }
  }

  for (final dark in [false, true]) {
    final m = dark ? 'dark' : 'light';
    testWidgets('colour pad dragging $m', (t) async {
      await openScene(t, phone360, dark: dark);
      await tapK(t, 'dock-${EGroup.color}');
      final r = t.getRect(k('pad-color'));
      final f = await Finger.down(t, r.center);
      await f.drag(const Offset(40, -30));
      await shot(t, 'phone360_${m}_colorpad_drag');
      await f.up();
    });
    testWidgets('film window $m', (t) async {
      await openScene(t, phone360, dark: dark);
      await tapK(t, 'dock-${EGroup.style}');
      await tapK(t, 'stock-button');
      await shot(t, 'phone360_${m}_film');
    });
    testWidgets('local chip and action card $m', (t) async {
      await openScene(t, phone360, dark: dark, group: EGroup.local);
      await tapK(t, 'kind-radial');
      await shot(t, 'phone360_${m}_local_chip');
      await tapK(t, 'local-chip-0');
      await shot(t, 'phone360_${m}_action_card');
    });
    testWidgets('more menu $m', (t) async {
      await openScene(t, phone360, dark: dark);
      await tapK(t, 'toolbar-more');
      await shot(t, 'phone360_${m}_more_menu');
    });
    testWidgets('changed dot on a non-current dock item $m', (t) async {
      await openScene(t, phone360, dark: dark);
      await tapK(t, 'dock-${EGroup.color}');
      await shot(t, 'phone360_${m}_dock_changed_noncurrent');
    });
    testWidgets('toast with undo $m', (t) async {
      final (app, _) = await openScene(t, phone360, dark: dark);
      app.showToast('已还原为自动结果', actionLabel: '撤销', onAction: () {});
      await t.pump(const Duration(milliseconds: 400));
      await shot(t, 'phone360_${m}_toast_undo');
    });
    testWidgets('text 200 % $m', (t) async {
      await openScene(t, phone360, dark: dark, text: 2);
      await shot(t, 'phone360_${m}_text200');
      await tapK(t, 'dock-${EGroup.color}');
      await shot(t, 'phone360_${m}_text200_color');
    });
  }
}

double _lum(Color c) {
  double f(double v) => v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * f(c.r) + 0.7152 * f(c.g) + 0.0722 * f(c.b);
}

double _contrast(Color a, Color b) {
  final x = _lum(a), y = _lum(b);
  return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
}

/// The measurable part of the walkthrough (design repo docs/methods/walkthrough.md, step 4): hit areas and contrast, both themes.
void measures() {
  testWidgets('measure: hit areas of the top bar and the dock', (t) async {
    await openScene(t, phone360);
    for (final id in ['toolbar-back', 'toolbar-undo', 'toolbar-more', 'toolbar-save']) {
      final r = t.getRect(k(id));
      expect(r.width, greaterThanOrEqualTo(48), reason: id);
      expect(r.height, greaterThanOrEqualTo(48), reason: id);
    }
    for (final g in [EGroup.light, EGroup.color, EGroup.style, EGroup.effects, EGroup.local]) {
      final r = t.getRect(k('dock-$g'));
      expect(r.width, greaterThanOrEqualTo(48), reason: '$g');
      expect(r.height, greaterThanOrEqualTo(48), reason: '$g');
    }
  });

  test('measure: contrast of the editor chrome, both themes', () {
    for (final b in [Brightness.light, Brightness.dark]) {
      final c = buildTheme(b).extension<DC>()!;
      final cer = c.ceramic;
      final rows = <String, double>{
        'dock current word on the raised block (top)': _contrast(cer.raisedText, cer.raisedTop),
        'dock current word on the raised block (bottom)': _contrast(cer.raisedText, cer.raisedBottom),
        'dock other words (text2) on the well (top)': _contrast(c.text2, cer.wellTop),
        'dock other words (text2) on the well (bottom)': _contrast(c.text2, cer.wellBottom),
        'panel text on the ceramic': _contrast(c.text, cer.glaze[1]),
        'panel readout text2 on the ceramic': _contrast(c.text2, cer.glaze[1]),
        'raised block against the well (non-text, 3:1)': _contrast(cer.raisedTop, cer.wellTop),
        'knob against the well track': _contrast(cer.knobTop, cer.wellTop),
        'on-glaze ink on the tertiary glaze (b)': _contrast(c.glaze.on.ink, c.glaze.on.b),
        'danger text on the ceramic': _contrast(c.danger, cer.glaze[1]),
      };
      rows.forEach((k, v) => debugPrint('CONTRAST ${b.name} | $k | ${v.toStringAsFixed(2)}'));
    }
  });
}
