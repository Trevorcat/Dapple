import 'package:flutter/material.dart' show Brightness, MaterialApp, TextField, ValueKey;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/models.dart';
import 'package:dapple/services/ingest.dart';
import 'package:dapple/screens/home/desktop_library.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:dapple/widgets/desktop_photos.dart';

import 'editor_v2_test.dart' show settle;
import 'fold_layout_test.dart' show openFold;
import 'support/harness.dart' show useWindow;

class _DesktopLibrary extends AppState {
  _DesktopLibrary() : super.demo();
  @override
  bool get usesDesktopFiles => true;
}

void main() {
  test('RAW-only FTP pairs within camera folders and keeps the JPEG as a ready-made preview', () {
    final app = _DesktopLibrary()..nativeOk = false;
    app.settings..ftpAutoExport = true..ftpStyle = 'kodak_portra_400';
    IncomingFile file(String path) => IncomingFile(id: 'ftp:$path', path: path, name: path.split('/').last, addedMs: 1);
    app.ingestFtpFiles([file('/A/SHOT.JPG'), file('/B/SHOT.ARW')]);
    final jpeg = app.photoById('ftp:/A/SHOT.JPG')!;
    expect(jpeg.ftpExport, 'skipped');
    expect(jpeg.previewPath, jpeg.path);
    expect(jpeg.status, PhotoStatus.done);
    expect(app.photoById('ftp:/B/SHOT.ARW')!.pairedJpeg, isNull);

    app.ingestFtpFiles([file('/A/SHOT.ARW')]);
    final raw = app.photoById('ftp:/A/SHOT.ARW')!;
    expect(app.photoById(jpeg.id), isNull);
    expect(raw.pairedJpeg, jpeg.path);
    expect(raw.edit.film, 'kodak_portra_400');
    app.settings.ftpRawOnly = false;
    app.ingestFtpFiles([file('/C/SHOT.JPG'), file('/C/SHOT.ARW')]);
    expect(app.photoById('ftp:/C/SHOT.JPG')!.ftpExport, isNot('skipped'));
    expect(app.photoById('ftp:/C/SHOT.ARW')!.pairedJpeg, isNull);
    raw.ftpExport = 'saving';
    expect(Photo.fromJson(raw.toJson()).ftpExport, 'queued');
    app.dispose();
  });

  test('desktop film export skips skin planes when segmentation is unavailable', () {
    final app = _DesktopLibrary();
    final photo = app.editable.first;
    app.applyEdit(photo.id, (e) => e.copyWith(film: 'kodak_portra_400', filmSkin: true));
    expect(app.wireParams(photo)['film_skin'], 0);
  });

  testWidgets('desktop library filters, sorts and opens with Return or double-click', (t) async {
    final app = AppState.demo();
    useWindow(t, const Size(1080, 700), top: 0, bottom: 0);
    await t.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        home: DesktopLibrary(app: app),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.text('拍摄日期'));
    await t.pumpAndSettle();
    await t.tap(find.text('文件名').last);
    await t.pumpAndSettle();
    final tiles = t.widgetList<DesktopThumbnail>(find.byType(DesktopThumbnail)).toList();
    expect(tiles.length, greaterThan(1));
    expect(tiles.first.photo.name.toLowerCase().compareTo(tiles[1].photo.name.toLowerCase()), lessThanOrEqualTo(0));
    final name = tiles.firstWhere((tile) => tile.photo.openable).photo.name;
    await t.enterText(find.byType(TextField), name.toLowerCase());
    await t.pumpAndSettle();
    expect(find.byType(DesktopThumbnail), findsOneWidget);
    await t.tap(find.byType(DesktopThumbnail));
    await t.pump(const Duration(milliseconds: 350));
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(t, 8);
    expect(find.byKey(const ValueKey('desktop-stage')), findsOneWidget);
    await t.tap(find.byTooltip('返回照片'));
    await settle(t, 8);
    final tile = find.byType(DesktopThumbnail).first;
    await t.tap(tile);
    await t.pump(const Duration(milliseconds: 80));
    await t.tap(tile);
    await settle(t, 8);
    expect(find.byKey(const ValueKey('desktop-stage')), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('desktop editor keeps edits and shortcuts across a window resize', (t) async {
    late String nextName;
    final (app, id) = await openFold(
      t,
      const Size(1280, 800),
      before: (app, id) {
        final photos = app.editable;
        final next = photos[(photos.indexWhere((p) => p.id == id) + 2) % photos.length];
        app.desktopSelection = [id, next.id];
        nextName = next.name;
      },
    );
    final title = app.photoById(id)!.name;
    expect(find.byTooltip('显示或隐藏照片'), findsOneWidget);
    expect(find.text(title), findsWidgets);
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
    final stage = t.getRect(find.byKey(const ValueKey('desktop-stage')));
    final frame = t.getRect(find.byKey(const ValueKey('editor-photo-frame')));
    expect((stage.center - frame.center).distance, lessThan(1));
    expect(frame.width, lessThanOrEqualTo(stage.width - 31));
    await t.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyR);
    await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await t.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await settle(t, 3);
    expect(t.getSize(find.byKey(const ValueKey('desktop-stage'))).height, greaterThan(stage.height));
    expect(find.byTooltip('显示或隐藏照片'), findsOneWidget);
    expect(find.text('导出 JPEG'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await settle(t, 4);
    expect(find.text(nextName), findsWidgets);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await settle(t, 4);
    expect(find.text(title), findsWidgets);
    await t.tap(find.byKey(const ValueKey('items-button')));
    await settle(t, 6);
    await t.ensureVisible(find.byKey(const ValueKey('ruler-value')));
    await settle(t, 2);
    await t.tap(find.byKey(const ValueKey('ruler-value')));
    await settle(t, 3);
    await t.enterText(find.byType(TextField), '0.5');
    await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    expect(find.text(title), findsWidgets);
    await t.testTextInput.receiveAction(TextInputAction.done);
    await settle(t, 3);
    expect(app.editOf(id).value('exposure'), 10);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}
