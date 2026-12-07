import 'dart:io';
import 'dart:async';
import 'package:dapple/models.dart';
import 'package:dapple/services/photo_deletion.dart';import 'package:dapple/camera/receiver/ftp_backend.dart';
import 'package:dapple/services/ingest.dart';
import 'package:dapple/services/library_persistence.dart';
import 'package:dapple/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';

class _Album extends AlbumDeletionBackend {
  _Album(this.outcome);
  final PhotoDeletionResult outcome;
  List<AlbumDeleteItem> received = [];
  @override bool get available => true;
  @override Future<PhotoDeletionResult> deleteItems(List<AlbumDeleteItem> items) async { received = items; return outcome; }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('library-only deletion cleans selection, keeps an external original, and suppresses reimport', () async {
    final tmp = await Directory.systemTemp.createTemp('dapple-delete-');
    addTearDown(() => tmp.delete(recursive: true));
    final source = File('${tmp.path}/outside/source.jpg')..createSync(recursive: true)..writeAsBytesSync([1, 2]);
    final app = AppState.demo();
    addTearDown(app.dispose);
    final photo = Photo(id: 'ms:42', name: 'source.jpg', addedMs: 1, path: source.path, status: PhotoStatus.done);
    app.simulatePhotoForTest(photo);
    app.enterSelect(photo.id);
    final result = await app.deletePhotos([photo.id]);
    expect(result.deleted, {photo.id});
    expect(app.photoById(photo.id), isNull);
    expect(app.selectedIds, isEmpty);
    expect(source.existsSync(), isTrue);
    expect(app.isLibraryExcluded(photo.id), isTrue);
  });

  test('album cancel and partial failure retain their library entries', () async {
    final app = AppState.demo();
    addTearDown(app.dispose);
    final photos = [for (var n = 1; n <= 3; n++) Photo(id: 'ms:$n', name: '$n.jpg', addedMs: n, status: PhotoStatus.done)];
    for (final photo in photos) { app.simulatePhotoForTest(photo); }
    final album = _Album(PhotoDeletionResult(deleted: {'ms:1'}, cancelled: {'ms:2'}, failed: {'ms:3': '拒绝'}));
    app.albumDeletion = album;
    final result = await app.deletePhotos(photos.map((e) => e.id).toList(), deleteOriginals: true);
    expect(result.deleted, {'ms:1'});
    expect(app.photoById('ms:1'), isNull);
    expect(app.photoById('ms:2'), isNotNull);
    expect(app.photoById('ms:3'), isNotNull);
    expect(album.received.map((e) => e.mediaId), ['1', '2', '3']);
    expect(app.isLibraryExcluded('ms:2'), isFalse);
  });

  test('managed file cleanup is bounded and keeps shared files', () async {
    final tmp = await Directory.systemTemp.createTemp('dapple-delete-files-');
    addTearDown(() => tmp.delete(recursive: true));
    final owned = Directory('${tmp.path}/app')..createSync();
    final a = File('${owned.path}/source.arw')..writeAsBytesSync([1]);
    final shared = File('${owned.path}/shared.jpg')..writeAsBytesSync([2]);
    final outside = File('${tmp.path}/app-other/original.jpg')..createSync(recursive: true)..writeAsBytesSync([3]);
    final warnings = await deleteManagedPhotoFiles([a.path, shared.path, outside.path], roots: [owned.path], keep: {shared.path});
    expect(warnings, isEmpty);
    expect(a.existsSync(), isFalse);
    expect(shared.existsSync(), isTrue);
    expect(outside.existsSync(), isTrue);
  });

  test('managed copies and previews are deleted and the library exclusion is persisted', () async {
    final tmp = await Directory.systemTemp.createTemp('dapple-delete-owned-');
    addTearDown(() => tmp.delete(recursive: true));
    final source = File('${tmp.path}/inbox/source.jpg')..createSync(recursive: true)..writeAsBytesSync([1]);
    final preview = File('${tmp.path}/previews/view.jpg')..createSync(recursive: true)..writeAsBytesSync([2]);
    final app = AppState()..useFoldersForTest(tmp);
    addTearDown(app.dispose);
    final photo = Photo(id: 'imp:1', name: 'source.jpg', addedMs: 1, path: source.path, previewPath: preview.path, status: PhotoStatus.done);
    app.simulatePhotoForTest(photo);
    final result = await app.deletePhotos([photo.id]);
    expect(result.failed, isEmpty);
    expect(result.deleted, {photo.id});
    expect(source.existsSync(), isFalse);
    expect(preview.existsSync(), isFalse);
    expect(File('${tmp.path}/library_excluded.json').readAsStringSync(), contains('imp:1'));
    expect(File('${tmp.path}/library2.json').readAsStringSync(), '[]');
  });

  test('an explicit camera re-send restores a deleted photo, while a passive inbox scan does not', () async {
    final app = AppState.demo()..nativeOk = false;
    addTearDown(app.dispose);
    final file = IncomingFile(id: 'ftp:DSC99999.ARW', name: 'DSC99999.ARW', addedMs: 1, path: '/inbox/DSC99999.ARW', size: 10);
    app.ingestFtpFiles([file]);
    await app.deletePhotos([file.id]);
    app.ingestFtpFiles([file]);
    expect(app.photoById(file.id), isNull);
    app.simulateFtpEventForTest(FtpEvent('done', name: file.name, sourceName: file.name));
    app.ingestFtpFiles([file]);
    expect(app.photoById(file.id), isNotNull);
    expect(app.isLibraryExcluded(file.id), isFalse);
  });

  test('a retained symbolic-link reference protects the shared source file', () async {
    final tmp = await Directory.systemTemp.createTemp('dapple-delete-link-');
    addTearDown(() => tmp.delete(recursive: true));
    final source = File('${tmp.path}/shared.jpg')..writeAsBytesSync([7]);
    final link = Link('${tmp.path}/retained.jpg');
    try { await link.create(source.path); } on FileSystemException catch (e) {
      if (Platform.isWindows && e.osError?.errorCode == 1314) { markTestSkipped('Host does not allow symbolic links'); return; }
      rethrow;
    }
    await deleteManagedPhotoFiles([source.path], roots: [tmp.path], keep: {link.path});
    expect(source.existsSync(), isTrue);
    expect(File(link.path).readAsBytesSync(), [7]);
  });

  test('an older in-flight library save cannot overwrite a later deletion snapshot', () async {
    final tmp = await Directory.systemTemp.createTemp('dapple-library-writes-');
    addTearDown(() => tmp.delete(recursive: true));
    final started = Completer<void>(), release = Completer<void>();
    var writes = 0;
    final store = LibraryPersistence(tmp.path, writer: (file, text) async {
      writes++;
      if (writes == 1) { started.complete(); await release.future; }
      await file.writeAsString(text);
    });
    final old = store.save(library: '["old"]', excluded: '[]');
    await started.future;
    final deleted = store.save(library: '[]', excluded: '["old"]');
    await Future<void>.delayed(Duration.zero);
    expect(writes, 1);
    release.complete();
    await Future.wait([old, deleted]);
    expect(File('${tmp.path}/library_excluded.json').readAsStringSync(), '["old"]');
    expect(File('${tmp.path}/library2.json').readAsStringSync(), '[]');
  });
}
