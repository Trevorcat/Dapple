// C9 (ux/settings.md): the default 明暗强度 reaches photos already edited, so the row says so and the change is one undoable toast.
import 'package:dapple/screens/library/settings_page.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:dapple/widgets/d_slider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

void main() {
  testWidgets('default tone strength: scope line with the count; one toast with 撤销 puts the old value back', (t) async {
    useWindow(t, phoneSize);
    await loadTestFonts();
    final app = AppState.demo();
    await t.pumpWidget(MaterialApp(theme: buildTheme(Brightness.light), home: Scaffold(body: SettingsPage(app: app, wide: false))));
    await t.pump(const Duration(milliseconds: 300));
    final scope = find.byKey(const ValueKey('tone-scope'));
    await t.ensureVisible(scope);
    await t.pump();
    expect(find.textContaining('影响所有没有单独调过明暗强度的照片'), findsOneWidget);
    expect(find.textContaining('包括已处理的'), findsOneWidget);
    final before = app.settings.toneStrength;
    final slider = t.widget<DSlider>(find.byType(DSlider));
    // a drag: several steps, then the end event; one toast, naming the old and the new value and the count
    slider.onChanged(before + 5);
    slider.onChanged(before + 10);
    expect(app.toast, isNull);
    slider.onChangeEnd!(before + 10);
    await t.pump();
    final toast = app.toast!;
    final n = app.photos.where((p) => p.edit.toneStrength == null && p.kind.name == 'photo').length;
    expect(toast.message, contains('影响 $n 张照片'));
    expect(toast.actionLabel, '撤销');
    await toast.onAction!();
    expect(app.settings.toneStrength, before);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 2));
  });

  testWidgets('a screen-reader step (no end event) still ends in the toast', (t) async {
    useWindow(t, phoneSize);
    await loadTestFonts();
    final app = AppState.demo();
    await t.pumpWidget(MaterialApp(theme: buildTheme(Brightness.light), home: Scaffold(body: SettingsPage(app: app, wide: false))));
    await t.pump(const Duration(milliseconds: 300));
    await t.ensureVisible(find.byKey(const ValueKey('tone-scope')));
    t.widget<DSlider>(find.byType(DSlider)).onChanged(app.settings.toneStrength + 5);
    expect(app.toast, isNull);
    await t.pump(const Duration(seconds: 1));
    expect(app.toast?.actionLabel, '撤销');
    await t.pumpWidget(const SizedBox());
  });
}
