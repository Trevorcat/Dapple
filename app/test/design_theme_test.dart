// Colour roles of the new visual language (docs/design/ui/color.md): the stage / ceramic / paper base, glazes derived from the
// system seed, high contrast, and no leftovers of the platform-copied values.
import 'package:dapple/theme/system_seed.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:dapple/widgets/controls.dart';
import 'package:dapple/widgets/material/press.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

String _hex(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).toUpperCase().padLeft(6, '0')}';

double _contrast(Color a, Color b) {
  final la = a.computeLuminance(), lb = b.computeLuminance();
  return ((la > lb ? la : lb) + 0.05) / ((la > lb ? lb : la) + 0.05);
}

void main() {
  test('the base: stage is the page colour, text and text2 are the ceramic ones (color.md 1.1)', () {
    expect(_hex(DC.light.bg), '#E5E5E4');
    expect(_hex(DC.darkTheme.bg), '#0D0D0D');
    expect(_hex(DC.light.text), '#24221E');
    expect(_hex(DC.light.text2), '#66625A');
    expect(_hex(DC.darkTheme.text), '#ECEAE5');
    expect(_hex(DC.darkTheme.text2), '#ADA9A1');
    expect(_hex(DC.light.paperBg), '#F5F1E8');
    expect(_hex(DC.darkTheme.paperBg), '#23211E');
  });

  test('the default-seed glazes are the doc table (primary mid = accent button, tertiary = on / selected)', () {
    expect(_hex(DC.light.accentBtn), '#126B56');
    expect(_hex(DC.light.accent), '#126B56'); // text-level accent, tone 40
    expect(_hex(DC.light.glaze.on.b), '#416276');
    expect(_hex(DC.darkTheme.accentBtn), '#82D0B7');
    expect(_hex(DC.darkTheme.accent), '#95E4CA'); // text-level accent, tone 85
    expect(_hex(DC.darkTheme.glaze.on.b), '#A3C6DC');
    expect(_hex(DC.light.onAccent), '#FFFFFF');
    expect(_hex(DC.darkTheme.onAccent), '#00382B');
  });

  test('semantic colours and the fixed red are the doc values', () {
    expect(_hex(DC.light.warn), '#8A4B00');
    expect(_hex(DC.light.danger), '#C62828');
    expect(_hex(DC.darkTheme.danger), '#F2736D');
    expect(_hex(DC.light.okIcon), '#1E7A3D');
    expect(DC.light.changedGlaze.map(_hex), ['#E8735C', '#C23A26', '#A92F1E']);
    expect(DC.darkTheme.changedGlaze.map(_hex), ['#F4886F', '#D94933', '#BC3B27']);
    expect(_hex(DC.light.scrim.withValues(alpha: 1)), '#000000');
    expect(DC.light.scrim.a, closeTo(0.32, 0.01));
    expect(DC.darkTheme.scrim.a, closeTo(0.6, 0.01));
  });

  test('nothing is left of the platform-copied colours', () {
    const gone = {0x1F5FD1, 0x2D6BDB, 0x1C1C1E, 0x34C759, 0xFF3B30, 0x007AFF, 0xAF52DE, 0xFFD60A, 0x8E8E93, 0x4C8DFF, 0x6B9BF2, 0xF2F2F2, 0x0E0E0F};
    final seen = <int>{};
    for (final c in [DC.light, DC.darkTheme]) {
      for (final col in [c.bg, c.surface, c.surfaceHi, c.text, c.text2, c.accent, c.accentBtn, c.accentSoft, c.chip, c.track, c.stage, c.snackBg, c.snackAct, c.primaryContainer, c.secContainer, c.navAnd, c.glass]) {
        seen.add(col.toARGB32() & 0xFFFFFF);
      }
    }
    for (final col in [Fx.adjusted, Fx.star, Fx.chRgb, ...Fx.hueTrack]) {
      seen.add(col.toARGB32() & 0xFFFFFF);
    }
    expect(seen.intersection(gone), isEmpty);
    expect(Fx.hueTrack.length, 7);
    expect(Fx.hueTrack.first.toARGB32(), Fx.hueTrack.last.toARGB32(), reason: 'the hue bar closes the circle');
  });

  test('text on every surface it sits on reads at 4.5:1 or better (color.md 2)', () {
    for (final c in [DC.light, DC.darkTheme]) {
      for (final bg in [c.bg, c.surface, c.ceramic.glaze.first, c.ceramic.glaze.last, c.ceramic.wellTop, c.paperBg]) {
        expect(_contrast(c.text, bg), greaterThan(4.5), reason: '${c.dark} text on ${_hex(bg)}');
      }
      for (final bg in [c.bg, c.surface, c.ceramic.glaze.first, c.ceramic.glaze.last, c.ceramic.wellTop]) {
        expect(_contrast(c.text2, bg), greaterThan(4.5), reason: '${c.dark} text2 on ${_hex(bg)}');
      }
      expect(_contrast(c.ceramic.raisedText, c.ceramic.raisedTop), greaterThan(c.dark ? 4.5 : 10));
      expect(_contrast(c.paperText, c.paperBg), greaterThan(4.5));
    }
  });

  group('other system seeds (the delivery check of color.md 2: four and more wallpaper colours)', () {
    const seeds = {
      'default green': kDefaultSeed,
      'warm orange': Color(0xFFC8662E),
      'blue': Color(0xFF1E66D0),
      'purple': Color(0xFF7B4FA8),
      'pink': Color(0xFFD8457A),
      'yellow': Color(0xFFC9A400),
    };
    for (final e in seeds.entries) {
      for (final dark in [false, true]) {
        test('${e.key} ${dark ? 'dark' : 'light'}: ink on every stop of both glazes >= 4.5, and accent text on the page', () {
          final c = DC.build(seed: e.value, dark: dark);
          for (final g in [c.glaze.action, c.glaze.on]) {
            for (final s in g.stops) {
              expect(_contrast(g.ink, s), greaterThanOrEqualTo(4.5), reason: '${e.key} ${_hex(g.ink)} on ${_hex(s)}');
            }
          }
          expect(_contrast(c.accent, c.surface), greaterThanOrEqualTo(4.5), reason: 'accent text on the ceramic');
          expect(_contrast(c.glaze.action.text, c.paperBg), greaterThanOrEqualTo(4.5), reason: 'the toast action on paper');
        });
      }
    }

    test('a different seed gives a different primary; the theme carries it', () {
      final a = buildTheme(Brightness.light);
      final b = buildTheme(Brightness.light, seed: const Color(0xFFC8662E));
      expect(a.colorScheme.primary, isNot(b.colorScheme.primary));
      expect(b.extension<DC>()!.glaze.action.b, buildGlaze(const Color(0xFFC8662E), dark: false).action.b);
    });
  });

  group('increase contrast (material.md 3)', () {
    test('glaze is flat (light tone 30 / dark tone 90) with the ink of the same rule', () {
      for (final dark in [false, true]) {
        final c = DC.build(dark: dark, highContrast: true);
        expect(c.highContrast, isTrue);
        for (final g in [c.glaze.action, c.glaze.on]) {
          expect(g.a, g.b);
          expect(g.b, g.c);
          expect(_contrast(g.ink, g.b), greaterThanOrEqualTo(7), reason: 'flat glaze reads at AAA');
        }
      }
    });

    test('badges on photos go to 0.75 opacity (reduce transparency)', () {
      expect(DC.build(dark: false, highContrast: true).badge(Fx.overlay35).a, closeTo(0.75, 0.01));
      expect(DC.light.badge(Fx.overlay35).a, closeTo(0.35, 0.01));
    });
  });

  group('system seed channel', () {
    testWidgets('no plugin (iOS, desktop, old Android): null, never an error', (t) async {
      expect(await t.runAsync(SystemSeed.read), isNull);
    });

    testWidgets('Android 12+: the colour the platform sends', (t) async {
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('dapple/theme'), (call) async => 0xFFC8662E);
      addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('dapple/theme'), null));
      expect(await t.runAsync(SystemSeed.read), const Color(0xFFC8662E));
    });
  });

  testWidgets('keyboard focus: Tab onto a button draws the ring around it, 2 dp in the primary text colour', (t) async {
    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
    addTearDown(() => FocusManager.instance.highlightStrategy = FocusHighlightStrategy.automatic);
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(body: Center(child: SizedBox(width: 160, child: PrimaryButton('分享', onPressed: () {})))),
    ));
    expect(find.byType(FocusRing), findsNothing);
    await t.sendKeyEvent(LogicalKeyboardKey.tab);
    await t.pump();
    expect(find.byType(FocusRing), findsOneWidget);
    // Enter activates it
    var hits = 0;
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(body: Center(child: SizedBox(width: 160, child: PrimaryButton('分享', onPressed: () => hits++)))),
    ));
    await t.sendKeyEvent(LogicalKeyboardKey.tab);
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pump();
    expect(hits, 1);
  });

  testWidgets('the slider: arrow keys step the focused slider and its knob shows the focus ring', (t) async {
    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
    addTearDown(() => FocusManager.instance.highlightStrategy = FocusHighlightStrategy.automatic);
    var v = 0.0;
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, set) => Center(
            child: SizedBox(width: 300, child: DSlider(label: '曝光', value: v, min: -100, max: 100, def: 0, display: '${v.round()}', onChanged: (x) => set(() => v = x))),
          ),
        ),
      ),
    ));
    await t.sendKeyEvent(LogicalKeyboardKey.tab);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.pump();
    expect(v, 2);
    expect(find.byType(FocusRing), findsOneWidget);
  });
}
