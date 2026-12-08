import 'dart:async';

import 'package:dapple/screens/editor/editor_page.dart';
import 'package:dapple/screens/photo_actions.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'editor_v2_test.dart' show settle;
import 'support/harness.dart';

void main() {
  for (final width in [320.0, 360.0]) {
    testWidgets('batch delete fits $width and cancel keeps the selection', (t) async {
      useWindow(t, Size(width, 780));
      final app = AppState.demo();
      final id = app.editable.first.id;
      app.enterSelect(id);
      await pumpDapple(t, app);
      await settle(t);
      expect(find.byKey(const ValueKey('sel-trash')).hitTestable(), findsOneWidget);
      // the permanent deletion is reached from 最近删除 / the editor menu now; the dialog itself is what is measured here
      unawaited(showPhotoDeleteDialog(t.element(find.byType(Scaffold).first), app, [id]));
      await settle(t);
      expect(find.text('删除 1 张照片？'), findsOneWidget);
      await t.tap(find.text('取消'));
      await settle(t);
      expect(app.photoById(id), isNotNull);
      expect(app.selectedIds, [id]);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      app.dispose();
    });
  }

  testWidgets('batch confirm removes only the chosen photos and exits empty selection', (t) async {
    useWindow(t, const Size(360, 780));
    final app = AppState.demo();
    final chosen = app.editable.take(2).map((ph) => ph.id).toList();
    app.enterSelect(chosen.first);
    app.toggleSelect(chosen.last);
    await pumpDapple(t, app);
    await settle(t);
    unawaited(showPhotoDeleteDialog(t.element(find.byType(Scaffold).first), app, chosen));
    await settle(t);
    await t.tap(find.byKey(const ValueKey('confirm-photo-delete')));
    await settle(t);
    expect(chosen.every((id) => app.photoById(id) == null), isTrue);
    expect(app.selectMode, isFalse);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
    app.dispose();
  });

  testWidgets('single editor delete closes its route without committing a removed photo', (t) async {
    useWindow(t, const Size(360, 780));
    await loadTestFonts();
    final app = AppState.demo();
    final id = app.editable.first.id;
    await t.pumpWidget(MaterialApp(theme: buildTheme(Brightness.light), home: Builder(builder: (context) => Scaffold(
      body: TextButton(onPressed: () => openEditor(context, app, id), child: const Text('打开测试照片')),
    ))));
    await t.tap(find.text('打开测试照片'));
    await settle(t);
    await t.tap(find.byKey(const ValueKey('toolbar-more')));
    await settle(t);
    final delete = find.byKey(const ValueKey('menu-delete'));
    await t.ensureVisible(delete);
    await t.tap(delete);
    await settle(t);
    await t.tap(find.byKey(const ValueKey('confirm-photo-delete')));
    await settle(t);
    expect(app.photoById(id), isNull);
    expect(find.byType(EditorPage), findsNothing);
    expect(app.commitCount, 0);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
    app.dispose();
  });
}
