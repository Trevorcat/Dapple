import 'package:flutter/material.dart' show TextField, ValueKey;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/state/app_state.dart';

import 'editor_v2_test.dart' show settle;
import 'fold_layout_test.dart' show openFold;
import 'support/harness.dart' show useWindow;

class _DesktopLibrary extends AppState {
  _DesktopLibrary() : super.demo();
  @override
  bool get usesDesktopFiles => true;
}

void main() {
  test('desktop film export skips skin planes when segmentation is unavailable', () {
    final app = _DesktopLibrary();
    final photo = app.editable.first;
    app.applyEdit(photo.id, (e) => e.copyWith(film: 'kodak_portra_400', filmSkin: true));
    expect(app.wireParams(photo)['film_skin'], 0);
  });

  testWidgets('desktop editor keeps edits and shortcuts across a window resize', (t) async {
    late String nextName;
    final (app, id) = await openFold(t, const Size(1280, 800), before: (app, id) {
      final photos = app.editable;
      final next = photos[(photos.indexWhere((p) => p.id == id) + 2) % photos.length];
      app.desktopSelection = [id, next.id];
      nextName = next.name;
    });
    final title = app.photoById(id)!.name;
    expect(find.byTooltip('显示或隐藏照片'), findsOneWidget);
    expect(find.text(title), findsOneWidget);
    app.applyEdit(id, (e) => e.withValue('exposure', 10));
    await t.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyZ);
    expect(app.editOf(id).value('exposure'), isNot(10));
    await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    expect(app.editOf(id).value('exposure'), 10);
    useWindow(t, const Size(800, 600), top: 0, bottom: 0);
    await settle(t, 8);
    expect(find.byTooltip('显示或隐藏照片'), findsNothing);
    expect(find.text('导出 JPEG'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await settle(t, 4);
    expect(find.text(nextName), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await settle(t, 4);
    expect(find.text(title), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('items-button')));
    await settle(t, 6);
    await t.tap(find.byKey(const ValueKey('ruler-value')));
    await settle(t, 3);
    await t.enterText(find.byType(TextField), '0.5');
    await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    expect(find.text(title), findsOneWidget);
    await t.testTextInput.receiveAction(TextInputAction.done);
    await settle(t, 3);
    expect(app.editOf(id).value('exposure'), 10);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}
