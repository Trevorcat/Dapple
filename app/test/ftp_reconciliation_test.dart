import 'dart:async';
import 'dart:io';

import 'package:dapple/models.dart';import 'package:dapple/camera/receiver/ftp_backend.dart';
import 'package:dapple/services/ingest.dart';
import 'package:dapple/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';

class InboxBackend implements FtpBackend {
  List<IncomingFile> files = [];
  Completer<List<IncomingFile>>? gate;
  bool fail = false;
  int calls = 0, active = 0, maxActive = 0;
  @override
  Future<List<IncomingFile>> listInbox() async {
    calls++;
    active++;
    if (active > maxActive) maxActive = active;
    try {
      if (fail) {
        fail = false;
        throw StateError('listInbox failed');
      }
      final pending = gate;
      gate = null;
      return pending == null ? List.of(files) : await pending.future;
    } finally {
      active--;
    }
  }

  @override
  void clearError() {}
  @override
  Stream<FtpEvent> get events => const Stream.empty();
  @override
  Future<FtpStatus> status() async => FtpStatus();
  @override
  Future<void> start({
    required int port,
    required String user,
    required String pass,
  }) async {}
  @override
  Future<void> stop() async {}
}

IncomingFile file(String name, [int time = 1]) => IncomingFile(
  id: 'ftp:$name',
  name: name,
  addedMs: time,
  path: '/completed/$name',
  size: 42000000,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppState app;
  late InboxBackend backend;
  late Directory temp;
  bool disposed = false;
  setUp(() {
    disposed = false;
    temp = Directory.systemTemp.createTempSync('dapple-ftp-reconcile-');
    backend = InboxBackend();
    app = AppState()
      ..useFoldersForTest(temp)
      ..ftpBackend = backend
      ..ftpPlatform = true
      ..nativeOk = false;
  });
  tearDown(() async {
    if (!disposed) app.dispose();
    await temp.delete(recursive: true);
  });

  test('reconciliation reaches all completed rows beyond 100 known/excluded without reviving excluded originals', () async {
    backend.files = [
      for (var i = 0; i < 150; i++)
        file(
          'DSC${i.toString().padLeft(5, '0')}${i >= 100 ? '_2' : ''}.ARW',
          i + 1,
        ),
    ];
    for (final f in backend.files.take(100)) {
      app.simulatePhotoForTest(
        Photo(
          id: f.id,
          name: f.name,
          addedMs: f.addedMs,
          path: f.path,
          status: PhotoStatus.done,
        ),
      );
    }
    final excluded = backend.files.take(99).map((f) => f.id).toList();
    await app.deletePhotos(excluded);
    await app.scanFtpInbox();
    expect(app.allPhotos.length, 51);
    for (final f in backend.files.skip(100)) {
      expect(app.photoById(f.id), isNotNull, reason: f.id);
    }
    for (final id in excluded) {
      expect(app.photoById(id), isNull);
      expect(app.isLibraryExcluded(id), isTrue);
    }
  });
  test('50 completed sends ingest directly and clear sourceName placeholders without listing the directory', () async {
    for (var i = 0; i < 50; i++) {
      final source = 'DSC${i.toString().padLeft(5, '0')}.ARW';
      final stored =
          'DSC${i.toString().padLeft(5, '0')}_${i.isEven ? 2 : 3}.ARW';
      app.simulateFtpEventForTest(FtpEvent('start', name: source));
      app.simulateFtpEventForTest(
        FtpEvent(
          'done',
          name: stored,
          sourceName: source,
          path: '/completed/$stored',
          size: 42000000,
        ),
      );
    }
    expect(
      app.allPhotos.where((p) => p.status == PhotoStatus.arriving),
      isEmpty,
    );
    expect(app.allPhotos.length, 50);
    expect(app.ftpReceived, 50);
    expect(
      backend.calls,
      0,
      reason: 'a complete single-file payload must not wait behind a full directory scan',
    );
    expect(app.allPhotos.map((p) => p.name).toSet().length, 50);
  });
  test('an in-flight reconciliation coalesces fallback events and never loses a concurrent completed send', () async {
    final gate = Completer<List<IncomingFile>>();
    backend.gate = gate;
    final running = app.scanFtpInbox();
    final direct = file('DSC00001_3.ARW');
    app.simulateFtpEventForTest(
      FtpEvent(
        'done',
        name: direct.name,
        sourceName: 'DSC00001.ARW',
        path: direct.path,
        size: direct.size,
      ),
    );
    backend.files = [file('DSC00002_3.ARW')];
    for (var i = 0; i < 50; i++) {
      app.simulateFtpEventForTest(FtpEvent('done'));
    }
    expect(backend.calls, 1);
    gate.complete([]);
    await running;
    expect(backend.calls, 2);
    expect(backend.maxActive, 1);
    expect(app.photoById(direct.id), isNotNull);
    expect(app.photoById(backend.files.single.id), isNotNull);
  });
  test('a failed list is retryable and hidden partial uploads are never reconciled', () async {
    backend.fail = true;
    await app.scanFtpInbox();
    backend.files = [file('.DSC00001.ARW.upload'), file('DSC00001_2.ARW')];
    await app.scanFtpInbox();
    expect(backend.calls, 2);
    expect(app.photoById('ftp:.DSC00001.ARW.upload'), isNull);
    expect(app.photoById('ftp:DSC00001_2.ARW'), isNotNull);
  });
  testWidgets(
    'resume scan also reconciles FTP when gallery listing permission is unavailable',
    (t) async {
      backend.files = [file('DSC00003_2.ARW')];
      app.permissionPlatform = false;
      await app.scan();
      await t.pump();
      await t.pump();
      expect(app.photoById(backend.files.single.id), isNotNull);
      app.dispose();
      disposed = true;
    },
  );
}
