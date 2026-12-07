// Tests for the new-visual-language token section of lib/theme/tokens.dart (docs/design/ui/). The pages do not use it yet.

import 'dart:math' as math;

import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart' show SpringSimulation;
import 'package:flutter_test/flutter_test.dart';

String _hex(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).toUpperCase().padLeft(6, '0')}';

double _contrast(Color a, Color b) {
  final la = a.computeLuminance(), lb = b.computeLuminance();
  final hi = la > lb ? la : lb, lo = la > lb ? lb : la;
  return (hi + 0.05) / (lo + 0.05);
}

void main() {
  group('BrushCurve', () {
    const c = BrushCurve();

    test('endpoints are 0 and 1', () {
      expect(c.transform(0), 0);
      expect(c.transform(1), 1);
    });

    test('passes through every listed point', () {
      for (final (x, y) in BrushCurve.points) {
        expect(c.transformInternal(x), closeTo(y, 1e-9), reason: 'at $x');
      }
    });

    test('monotone up to 80 %, then eases back from the ~1 % overshoot', () {
      var prev = 0.0;
      for (var i = 1; i <= 80; i++) {
        final v = c.transform(i / 100);
        expect(v, greaterThanOrEqualTo(prev), reason: 'rising at $i %');
        prev = v;
      }
      expect(prev, closeTo(1.012, 1e-9));
      for (var i = 81; i <= 100; i++) {
        final v = c.transform(i / 100);
        expect(v, lessThanOrEqualTo(prev), reason: 'settling at $i %');
        prev = v;
      }
      var maxV = 0.0;
      for (var i = 0; i <= 1000; i++) {
        final v = c.transform(i / 1000);
        if (v > maxV) maxV = v;
      }
      expect(maxV, closeTo(1.012, 1e-9));
    });

    test('starts slow and is fast in the middle', () {
      expect(c.transform(0.25), lessThan(0.12));
      expect(c.transform(0.5) - c.transform(0.4), greaterThan(0.2));
    });
  });

  group('MatMotion', () {
    test('indicator time grows by 60 ms per cell', () {
      expect(MatMotion.indicator(0).inMilliseconds, 370);
      expect(MatMotion.indicator(1).inMilliseconds, 430);
      expect(MatMotion.indicator(-3).inMilliseconds, 550);
    });

    test('springs are critically damped (no overshoot)', () {
      for (var tier = 0; tier < 3; tier++) {
        final s = MatMotion.spring(tier);
        expect(s.damping, closeTo(2 * math.sqrt(MatMotion.stiffness[tier]), 1e-9));
        final sim = SpringSimulation(s, 0, 1, 0);
        var peak = 0.0;
        for (var ms = 0; ms <= 1500; ms += 5) {
          final x = sim.x(ms / 1000);
          if (x > peak) peak = x;
        }
        expect(peak, lessThanOrEqualTo(1.0 + 1e-6), reason: 'tier $tier overshoots');
        expect(sim.x(1.5), closeTo(1, 1e-3));
      }
    });
  });

  group('radii', () {
    test('concentric pairs add up', () {
      expect(MatRadii.inner(MatRadii.panel, MatRadii.panelGap), MatRadii.panelInner);
      expect(MatRadii.inner(MatRadii.dock, MatRadii.dockGap), MatRadii.dockItem);
      expect(MatRadii.inner(MatRadii.segment, MatRadii.segmentGap), MatRadii.segmentItem);
      expect(MatRadii.inner(MatRadii.menu, MatRadii.menuGap), MatRadii.menuItem);
    });
  });

  group('glaze tones for the default seed (TonalSpot)', () {
    test('light and dark tones are derived; print them for the doc table', () {
      for (final dark in [false, true]) {
        final g = buildGlaze(kDefaultSeed, dark: dark);
        // ignore: avoid_print
        print('${dark ? 'dark ' : 'light'} action ${g.action.stops.map(_hex).join(' ')} ink ${_hex(g.action.ink)} text ${_hex(g.action.text)}'
            ' | on ${g.on.stops.map(_hex).join(' ')} ink ${_hex(g.on.ink)} text ${_hex(g.on.text)}');
      }
      final l = buildGlaze(kDefaultSeed, dark: false);
      final d = buildGlaze(kDefaultSeed, dark: true);
      expect(l.action.ink, const Color(0xFFFFFFFF));
      expect(l.on.ink, const Color(0xFFFFFFFF));
      // the lighter end of a light glaze keeps white text at 4.5:1 (walkthrough R5 of the design repository)
      for (final t in [l.action, l.on]) {
        for (final s in t.stops) {
          expect(_contrast(t.ink, s), greaterThanOrEqualTo(4.5), reason: _hex(s));
        }
      }
      // dark glaze: tone-20 ink on tone 70..85 stops
      for (final t in [d.action, d.on]) {
        for (final s in t.stops) {
          expect(_contrast(t.ink, s), greaterThanOrEqualTo(4.5), reason: _hex(s));
        }
      }
      // light stops darken downwards, dark stops likewise
      expect(l.action.a.computeLuminance(), greaterThan(l.action.c.computeLuminance()));
      expect(d.action.a.computeLuminance(), greaterThan(d.action.c.computeLuminance()));
    });

    test('primary and tertiary differ in hue (about 60 degrees apart)', () {
      final g = buildGlaze(kDefaultSeed, dark: false);
      final hp = HSLColor.fromColor(g.action.b).hue, ht = HSLColor.fromColor(g.on.b).hue;
      var diff = (hp - ht).abs();
      if (diff > 180) diff = 360 - diff;
      expect(diff, inInclusiveRange(30, 100));
    });
  });
}

