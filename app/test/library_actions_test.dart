import 'dart:convert';
import 'dart:io';

import 'package:dapple/model/params.dart';
import 'package:dapple/models.dart';
import 'package:dapple/state/app_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory docs;
  late AppState app;
  // Every AppState a test makes: all are disposed and their queued library
  // saves finish before the folder is deleted (a save landing in a deleted
  // folder is an error after the test has completed on Linux).
  final extra = <AppState>[];
  setUp(() {
    docs = Directory.systemTemp.createTempSync('dapple-library-');
    app = AppState()..useFoldersForTest(docs);
  });
  tearDown(() async {
    for (final a in [app, ...extra]) {
      a.dispose();
      await a.librarySavesSettled;
    }
    extra.clear();
    // an async library snapshot may still hold a handle on Windows: retry briefly
    for (var i = 0; i < 20; i++) {
      try {
        docs.deleteSync(recursive: true);
        return;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });
  Photo owned(String stem) {
    app.inbox.createSync(recursive: true);
    final raw = File('${app.inbox.path}/$stem.dng')..writeAsStringSync('RAW');
    final jpg = File('${app.inbox.path}/$stem.jpg')
      ..writeAsStringSync('camera JPEG');
    final ph = Photo(
      id: 'cap:$stem',
      name: '$stem.dng',
      path: raw.path,
      pairedJpeg: jpg.path,
      addedMs: 1,
      edit: EditState.empty.copyWith(rot: 1),
      status: PhotoStatus.done,
    );
    app.simulatePhotoForTest(ph);
    return ph;
  }

  test(
    'a private pair is recoverable after restarting, with its edit and heart',
    () async {
      final ph = owned('pair');
      await app.favouritePhotos([ph]);
      expect(await app.trashPhotos([ph]), isTrue);
      expect(File(ph.path!).existsSync(), isFalse);
      expect(File(ph.pairedJpeg!).existsSync(), isFalse);
      expect(app.allPhotos, isEmpty);
      final restarted = AppState()..useFoldersForTest(docs);
      extra.add(restarted);
      await restarted.loadLibraryForTest();
      final item = restarted.recentlyDeleted.single;
      expect(item.favourite, isTrue);
      expect(item.edit.rot, 1);
      await restarted.restorePhotos([item]);
      expect(restarted.allPhotos.single.edit.rot, 1);
      expect(File(ph.path!).readAsStringSync(), 'RAW');
      expect(File(ph.pairedJpeg!).readAsStringSync(), 'camera JPEG');
    },
  );
  test('30-day expiry removes only private payload, preview and identified AI cache', () async {
    final ph = owned('expires');
    final preview = File('${docs.path}/previews/p.jpg')
      ..createSync(recursive: true);
    ph.previewPath = preview.path;
    app.rememberAiPlanes(ph.id, ['ai:1234567890abcdef:faceskin']);
    final ai = File('${docs.path}/cache/ai_masks/1234567890abcdef/p')
      ..createSync(recursive: true);
    final export = File('${docs.path}/Pictures/Dapple/p.jpg')
      ..createSync(recursive: true);
    await app.trashPhotos([ph]);
    await app.recoverLibraryTrash(
      at: DateTime.now().add(const Duration(days: 29)),
    );
    expect(app.recentlyDeleted, hasLength(1));
    await app.recoverLibraryTrash(
      at: DateTime.now().add(const Duration(days: 31)),
    );
    expect(app.recentlyDeleted, isEmpty);
    expect(preview.existsSync(), isFalse);
    expect(ai.existsSync(), isFalse);
    expect(export.existsSync(), isTrue);
  });
  test(
    'restore refuses a reused filename and never overwrites either photo',
    () async {
      final ph = owned('collision');
      await app.trashPhotos([ph]);
      File(ph.path!).writeAsStringSync('new original');
      await app.restorePhotos([ph]);
      expect(File(ph.path!).readAsStringSync(), 'new original');
      expect(app.recentlyDeleted, hasLength(1));
      File(ph.path!).deleteSync();
      await app.restorePhotos([ph]);
      expect(File(ph.path!).readAsStringSync(), 'RAW');
    },
  );
  test(
    'legacy rows migrate, favourites persist in the library document',
    () async {
      final file = File('${docs.path}/library2.json')
        ..writeAsStringSync('[{"id":"x","addedMs":1,"name":"x.jpg"}]');
      await app.loadLibraryForTest();
      final ph = app.allPhotos.single;
      expect(ph.favourite, isFalse);
      await app.favouritePhotos([ph]);
      expect(
        (jsonDecode(file.readAsStringSync()) as List).single['favourite'],
        isTrue,
      );
    },
  );
  test('gallery consent batches exact items, cancellation preserves state, undo restores edits', () async {
    const channel = MethodChannel('dapple/media');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    var reply = 'cancelled';
    var state = 'active';
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'libraryStates') {
        return {for (final r in call.arguments['rows']) r['uri']: state};
      }
      return reply;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final photos = [
      for (final i in [7, 9])
        Photo(
          id: 'ms:$i',
          name: '$i.jpg',
          addedMs: 1,
          uri: 'content://media/external/file/$i',
          status: PhotoStatus.done,
          edit: EditState.empty.copyWith(rot: 1),
        ),
    ];
    for (final ph in photos) {
      app.simulatePhotoForTest(ph);
    }
    expect(await app.trashPhotos(photos), isFalse);
    expect(app.photos, hasLength(2));
    reply = 'ok';
    expect(await app.favouritePhotos(photos), isTrue);
    expect(calls.last.arguments['operation'], 'favourite');
    expect(calls.last.arguments['rows'], hasLength(2));
    expect(await app.trashPhotos(photos), isTrue);
    expect(app.photos, isEmpty);
    // C4: the album originals are listed in 最近删除 too (their 恢复 goes through the system)
    expect(app.recentlyDeleted, hasLength(2));
    expect(app.recentlyDeleted.every(app.isAlbumOriginal), isTrue);
    state = 'trashed';
    await app.reconcileGallery();
    expect(app.photos, isEmpty);
    await app.restorePhotos(photos);
    expect(calls.last.arguments['on'], isFalse);
    expect(app.photos.first.edit.rot, 1);
    state = 'gone';
    await app.reconcileGallery();
    expect(app.photos, isEmpty);
  });
  test('filter predicates and intersections', () {
    final p = Photo(
      id: 'a',
      name: 'a.DNG',
      addedMs: 1,
      camera: 'Camera A',
      favourite: true,
      exported: true,
      flag: true,
      edit: EditState.empty.copyWith(rot: 1),
    );
    for (final f in LibraryFilter.values) {
      expect(
        f.matches(p),
        [
          LibraryFilter.raw,
          LibraryFilter.favourite,
          LibraryFilter.exported,
          LibraryFilter.flagged,
          LibraryFilter.edited,
        ].contains(f),
        reason: f.name,
      );
    }
    final jpeg = Photo(id: 'b', name: 'b.HEIF', addedMs: 2);
    expect(LibraryFilter.jpeg.matches(jpeg), isTrue);
    expect(LibraryFilter.unedited.matches(jpeg), isTrue);
    for (final k in PhotoKind.values) {
      jpeg.kind = k;
      expect(
        LibraryFilter.motion.matches(jpeg),
        [PhotoKind.live, PhotoKind.video].contains(k),
      );
      expect(
        LibraryFilter.composite.matches(jpeg),
        [
          PhotoKind.hdr,
          PhotoKind.pano,
          PhotoKind.bracket,
          PhotoKind.frame,
        ].contains(k),
      );
    }
    final demo = AppState.demo()
      ..simulatePhotoForTest(p)
      ..simulatePhotoForTest(jpeg);
    addTearDown(demo.dispose);
    demo.selectFilter(LibraryFilter.favourite);
    demo.selectFilter(LibraryFilter.raw);
    demo.selectCamera('Camera A');
    expect(demo.groups.expand((g) => g.photos).map((ph) => ph.id), ['a']);
    demo.enterSelect();
    for (final g in demo.groups) {
      demo.selectAll(g.photos);
    }
    expect(demo.selectedIds, ['a']);
    demo.selectCamera('Camera B');
    expect(demo.selectedIds, isEmpty);
    expect(demo.groups, isEmpty);
    demo.selectFilter(null);
    expect(demo.filtered, isFalse);
  });
  testWidgets(
    'narrow phone at 1.3 can clear an empty filter and undo a deletion (no confirmation, C2)',
    (t) async {
      useWindow(t, const Size(351, 805));
      t.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      final demo = AppState.demo();
      await pumpDapple(t, demo);
      demo.selectFilter(LibraryFilter.favourite);
      await t.pump();
      expect(find.text('清除筛选'), findsOneWidget);
      await t.tap(find.text('清除筛选'));
      final ph = demo.photos.firstWhere((p) => p.status == PhotoStatus.done);
      demo.enterSelect(ph.id);
      await t.pump();
      await t.tap(find.byKey(const ValueKey('sel-trash')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 430));
      // no question: it is already in 最近删除, with an undo on the toast
      expect(find.byKey(const ValueKey('confirm-trash')), findsNothing);
      expect(demo.recentlyDeleted.single.id, ph.id);
      await t.tap(find.text('撤销'));
      await t.pump();
      expect(demo.recentlyDeleted, isEmpty);
      expect(t.takeException(), isNull);
    },
  );
}
