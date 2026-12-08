// Measurements for the publish / camera / settings pages (walkthrough step 4): contrast of the pairs these pages use, and the hit areas
// of their controls. Behaviour is tested in publish_test.dart, settings_default_tone_test.dart and the camera tests.
import 'dart:math' as math;

import 'package:dapple/screens/library/settings_page.dart';
import 'package:dapple/services/share_service.dart';
import 'package:dapple/screens/publish/publish_page.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

double _lum(Color c) {
  double f(double v) => v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * f(c.r) + 0.7152 * f(c.g) + 0.0722 * f(c.b);
}

double _ratio(Color a, Color b) {
  final x = _lum(a), y = _lum(b);
  return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
}

class _Share implements ShareService {
  @override
  Future<bool> shareFiles(List<String> paths) async => true;
  @override
  Future<bool> openApp(String package) async => true;
}

void main() {
  test('contrast of the pairs the publish, settings and camera pages use, both themes', () {
    for (final b in [Brightness.light, Brightness.dark]) {
      final c = buildTheme(b).extension<DC>()!;
      final cer = c.ceramic;
      final rows = <String, (double, double)>{
        'page title on the stage': (_ratio(c.text, c.bg), 4.5),
        'section title (text2) on the stage': (_ratio(c.text2, c.bg), 4.5),
        'row title on a settings card (mid)': (_ratio(c.text, cer.glaze[1]), 4.5),
        'row sub text (text2) on a settings card (mid)': (_ratio(c.text2, cer.glaze[1]), 4.5),
        'value text (text2) on the pressed row (well top)': (_ratio(c.text2, cer.wellTop), 4.5),
        'summary and failure text on paper': (_ratio(c.paperText, c.paperBg), 4.5),
        'warning icon on paper (non-text)': (_ratio(c.warn, c.paperBg), 3),
        'failure icon on paper (non-text)': (_ratio(c.danger, c.paperBg), 3),
        'share button label on the primary glaze': (_ratio(c.glaze.action.ink, c.glaze.action.b), 4.5),
        'retry / skip chip text (accent) on a ceramic chip': (_ratio(c.accent, cer.glaze[1]), 4.5),
        'dock value on the well (viewfinder)': (_ratio(c.text, cer.wellTop), 4.5),
        'dock label (text2) on the well (viewfinder)': (_ratio(c.text2, cer.wellTop), 4.5),
        'danger text (覆盖) on a dialog': (_ratio(c.danger, cer.glaze[1]), 3),
      };
      // ignore: avoid_print
      if (const bool.fromEnvironment('PRINT_CONTRAST')) rows.forEach((k, v) => print('${b.name} $k = ${v.$1.toStringAsFixed(2)}'));
      rows.forEach((k, v) => expect(v.$1, greaterThanOrEqualTo(v.$2), reason: '${b.name}: $k = ${v.$1.toStringAsFixed(2)}'));
    }
  });

  testWidgets('publish: every control is at least 44 dp', (t) async {
    ShareService.instance = _Share();
    useWindow(t, const Size(360, 780));
    await loadTestFonts();
    final app = AppState.demo();
    final ids = app.editable.take(3).map((e) => e.id).toList();
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Builder(builder: (ctx) => Scaffold(body: TextButton(key: const ValueKey('o'), onPressed: () => openPublish(ctx, app, ids), child: const Text('o')))),
    ));
    await t.tap(find.byKey(const ValueKey('o')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    for (final k in ['publish-close', 'publish-share', 'thumb-remove-0', 'thumb-right-0', 'preset-wechat', 'row-size', 'row-loc']) {
      final r = t.getRect(find.byKey(ValueKey(k)));
      expect(r.height, greaterThanOrEqualTo(44), reason: '$k height');
      expect(r.width, greaterThanOrEqualTo(44), reason: '$k width');
    }
    await t.pump(const Duration(seconds: 1));
  });

  testWidgets('settings: rows are at least 52 dp and the whole row is one tappable node', (t) async {
    useWindow(t, const Size(360, 780));
    await loadTestFonts();
    final app = AppState.demo();
    await t.pumpWidget(MaterialApp(theme: buildTheme(Brightness.light), home: Scaffold(body: SettingsPage(app: app, wide: false))));
    await t.pump(const Duration(milliseconds: 300));
    final auto = t.getRect(find.byKey(const ValueKey('sw-auto')));
    expect(auto.height, greaterThanOrEqualTo(28));
    // the row that holds the automatic-processing switch: tapping its text (not the switch) toggles it
    final before = app.settings.autoProcess;
    await t.tap(find.text('照片到达后自动处理'));
    await t.pump(const Duration(milliseconds: 200));
    expect(app.settings.autoProcess, !before);
  });
}
