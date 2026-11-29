import 'package:dapple/screens/editor/editor_page.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'editor_v2_test.dart' show settle;
import 'fold_layout_test.dart' show openFold, hFold, vFold;
import 'support/harness.dart' show useWindow, loadTestFonts;

void main() {
  for (final half in [false, true]) {
    testWidgets('updated fold keeps panel actions without shortcut balls: half=$half', (t) async {
      const size = Size(904, 832);
      await openFold(t, size, fold: half ? hFold(size) : vFold(size), half: half);
      for (final key in ['fold-cluster', 'cluster-ball', 'cluster-ring', 'cluster-items', 'cluster-grip']) {
        expect(find.byKey(ValueKey(key)), findsNothing);
      }
      expect(find.bySemanticsLabel(RegExp('浮球')), findsNothing);
      expect(find.byKey(const ValueKey('pad-light')).hitTestable(), findsOneWidget);
      expect(find.byKey(const ValueKey('strip-light')).hitTestable(), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('items-button')));
      await settle(t);
      expect(find.byKey(const ValueKey('radar')), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('header-back')));
      await settle(t);
      await t.tap(find.byKey(const ValueKey('fold-cat-color')));
      await settle(t);
      expect(find.byKey(const ValueKey('pad-color')), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }
  for (final size in [
    const Size(320, 740),
    const Size(360, 780),
    const Size(412, 1004),
    const Size(826.7, 749.3),
    const Size(805, 351),
  ]) {
    for (final ratio in [1.5, 1 / 3, 0.1]) {
      testWidgets('more is reachable at $size, photo $ratio', (t) async {
        useWindow(t, size);
        await loadTestFonts();
        final app = AppState.demo();
        final photo = app.photos.first;
        photo.edit = photo.edit.copyWith(
          crop: ratio == 0.1
              ? '1:10'
              : ratio < 1
              ? '1:3'
              : '3:2',
        );
        await t.pumpWidget(
          MaterialApp(
            theme: buildTheme(Brightness.light),
            home: EditorPage(
              app: app,
              photoId: photo.id,
              resamplePointers: false,
            ),
          ),
        );
        await settle(t);
        final more = find.byKey(const ValueKey('toolbar-more'));
        final r = t.getRect(more);
        expect(r.width, greaterThanOrEqualTo(44));
        expect(r.height, greaterThanOrEqualTo(44));
        expect(r.left, greaterThanOrEqualTo(0));
        expect(r.right, lessThanOrEqualTo(size.width));
        expect(more.hitTestable(), findsOneWidget);
        await t.tap(more);
        await settle(t);
        final publish = find.byKey(const ValueKey('menu-publish'));
        expect(publish.hitTestable(), findsOneWidget);
        final menuRect = t.getRect(publish);
        expect(menuRect.top, greaterThanOrEqualTo(36));
        expect(menuRect.bottom, lessThanOrEqualTo(size.height - 24));
        // Exercise a real menu action without leaving the editor.
        final copy = find.byKey(const ValueKey('menu-copy'));
        await t.ensureVisible(copy);
        await t.tap(copy);
        await settle(t);
        expect(find.byKey(const ValueKey('menu-scrim')), findsNothing);
        expect(t.takeException(), isNull);
      });
    }
  }
  testWidgets('collapsed history remains usable from more', (t) async {
    useWindow(t, const Size(320, 740));
    final app = AppState.demo();
    final photo = app.photos.first;
    app.applyEdit(photo.id, (e) => e.copyWith(auto: true));
    await t.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: EditorPage(app: app, photoId: photo.id, resamplePointers: false),
      ),
    );
    await settle(t);
    expect(find.byKey(const ValueKey('toolbar-undo')), findsNothing);
    await t.tap(find.byKey(const ValueKey('toolbar-more')));
    await settle(t);
    final undo = find.byKey(const ValueKey('menu-undo'));
    await t.ensureVisible(undo);
    await t.tap(undo);
    await settle(t);
    expect(app.editOf(photo.id).auto, isFalse);
    expect(find.byKey(const ValueKey('menu-scrim')), findsNothing);
    expect(t.takeException(), isNull);
  });
}
