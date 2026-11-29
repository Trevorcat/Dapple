import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:dapple/services/tool_models.dart';

import 'tools_test.dart' show FakeEngine;

import 'package:dapple/models.dart';
import 'package:dapple/native/dapple_session.dart';
import 'package:dapple/services/merge_engine.dart';
import 'package:dapple/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';

class CountSession implements DappleSession {
  int closes = 0;
  @override
  Future<void> close() async {
    closes++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class ResultSession extends CountSession {
  ResultSession(this.failure);
  final String? failure;
  bool exportedHdr = false;
  String? exportMetadata;
  @override
  Future<double> exportRange(Map<String, dynamic> params, {required bool hdr}) async => hdr ? 2.5 : .25;
  @override
  Future<Map<String, dynamic>> info() async => {
    'width': 9000,
    'height': 6000,
    'model': 'fixture',
  };
  @override
  Future<Map<String, dynamic>> auto(double strength) async => {
    'correction': <String, dynamic>{},
  };
  @override
  Future<Map<String, dynamic>?> analyze([Map<String, dynamic>? params]) async =>
      {'nearest': 'fixture'};
  @override
  Future<void> exportJpeg(
    Map<String, dynamic> params, {
    String? lutPath,
    int longEdge = 0,
    int quality = 92,
    required String outPath,
    bool hdr = false,
    bool skinPlanes = false,
    String? exportJson,
  }) async {
    exportedHdr = hdr;
    exportMetadata = exportJson;
    if (failure == 'preview') throw StateError('preview');
    await File(outPath).writeAsBytes(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC',
      ),
    );
  }

  @override
  Future<void> archiveLinear(String path) async {
    await File(path).writeAsString('archive');
    if (failure == 'archive') throw StateError('archive');
  }
}

class ResultEngine extends FakeEngine {
  ResultEngine(this.session);
  final ResultSession session;
  final returned = Completer<void>(), release = Completer<void>();
  @override
  Future<MergeOutcome> merge(MergeRequest r) async {
    final result = await r.finishOwned(session, {'accepted': 2});
    returned.complete();
    await release.future;
    return result;
  }
}

class ResultApp extends AppState {
  Future<({String path, bool temp})> Function(Photo)? sourceForTest;
  @override
  Future<({String path, bool temp})> resolveSource(Photo ph) async =>
      sourceForTest == null
      ? (path: ph.name, temp: false)
      : await sourceForTest!(ph);
  @override
  void changed({bool save = true}) => notifyListeners();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('closing drains borrowers before native destruction and refuses later binds', () async {
    final events = <String>[];
    final s = DappleSession.forTest(
      42,
      nativeClose: (_) async {
        events.add('destroy');
      },
    );
    void old() => events.add('old view');
    void current() => events.add('drain');
    expect(s.attachView(old), true);
    s.detachView(old);
    expect(s.attachView(current), true);
    final closed = s.close();
    expect(events, ['drain']);
    expect(s.attachView(old), false);
    await Future.wait([closed, s.close()]);
    expect(events, ['drain', 'destroy']);
  });

  test(
    'late source cleanup deletes only the detached entry temporary path',
    () async {
      final temp = await Directory.systemTemp.createTemp('dapple-cache-');
      final old = File('${temp.path}/old')..writeAsStringSync('old');
      final replacement = File('${temp.path}/new')..writeAsStringSync('new');
      final first = Completer<({String path, bool temp})>();
      final app = ResultApp();
      final cache = app.sessions..testAvailable = true;
      final ph = Photo(id: 'same', name: 'photo.dng', addedMs: 0);
      var calls = 0;
      app.sourceForTest = (_) async => ++calls == 1
          ? await first.future
          : (path: replacement.path, temp: true);
      try {
        final earlyPreview = cache.preview(ph);
        final closing = cache.close(ph.id);
        await cache.preview(ph);
        first.complete((path: old.path, temp: true));
        await earlyPreview;
        await closing;
        expect(old.existsSync(), false);
        expect(replacement.existsSync(), true);
        await cache.close(ph.id);
        expect(replacement.existsSync(), false);
      } finally {
        app.dispose();
        await temp.delete(recursive: true);
      }
    },
  );

  for (final scenario in ['success', 'cancel', 'preview', 'archive']) {
    test('application merge handoff: $scenario', () async {
      final app = ResultApp(),
          dir = await Directory.systemTemp.createTemp('dapple-ownership-');
      final session = ResultSession(scenario);
      final engine = ResultEngine(session);
      app.merged = dir;
      app.previews = dir;
      app.exports = dir;
      app.engine = engine;
      app.sessions.testAvailable = true;
      try {
        final photos = [
          for (final id in ['a', 'b'])
            Photo(id: id, name: '$id.dng', addedMs: 1),
        ];
        for (final ph in photos) {
          app.simulatePhotoForTest(ph);
        }
        final job = await app.startMerge(
          app.draftForPhotos(ToolKind.focus, photos),
        );
        if (scenario == 'cancel') {
          await engine.returned.future.timeout(const Duration(seconds: 3));
          app.cancelJob(job);
        }
        engine.release.complete();
        await (() async {
          while (job.handle != null) {
            await Future<void>.delayed(const Duration(milliseconds: 2));
          }
        })().timeout(const Duration(seconds: 5));
        if (scenario == 'success') {
          final ph = job.result!;
          expect(job.status, JobStatus.done);
          expect(ph.pxW, 9000);
          expect(ph.nearest, 'fixture');
          expect(ph.edit.auto, false);
          expect(File(ph.path!).existsSync(), true);
          expect(File(ph.previewPath!).existsSync(), true);
          expect(await app.sessions.get(ph), same(session));
          expect(session.closes, 0);
          expect(await app.wideGamutOf(ph), .25);
          expect(await app.hdrHeadroomOf(ph), 2.5);
          final output = await app.exportStill(ph, longEdge: 2000, hdr: true, wideGamut: true);
          expect(File(output).existsSync(), true);
          expect(session.exportedHdr, true);
          expect(jsonDecode(session.exportMetadata!)['metaSource'], ph.path);
          expect(jsonDecode(session.exportMetadata!)['colorSpace'], 'p3');
          await app.sessions.closeAll();
          expect(Photo.fromJson(ph.toJson()).path, ph.path);
        } else {
          expect(job.result, isNull);
          expect(
            job.status,
            scenario == 'cancel' ? JobStatus.cancelled : JobStatus.failed,
          );
          expect(dir.listSync(), isEmpty);
        }
        expect(session.closes, 1);
      } finally {
        app.dispose();
        await dir.delete(recursive: true);
      }
    });
  }
  test(
    'merge result transfers once and abandoned result closes once',
    () async {
      final session = CountSession();
      final result = MergeOutcome.ok({}, session: session);
      expect(result.takeSession(), same(session));
      expect(result.takeSession(), isNull);
      await result.discard();
      expect(session.closes, 0);
      final abandoned = MergeOutcome.ok({}, session: session);
      await abandoned.discard();
      await abandoned.discard();
      expect(session.closes, 1);
    },
  );

  test('late failed open cannot remove adopted session; only one full result is retained', () async {
    final cache = AppState.demo().sessions..testAvailable = true;
    final a = Photo(id: 'a', name: 'a.dng', addedMs: 1);
    final old = Completer<DappleSession?>();
    cache.testOpener = (_) => old.future;
    final pending = cache.get(a);
    final first = CountSession(), second = CountSession();
    cache.adoptMerged(a.id, first);
    old.completeError(StateError('old open failed'));
    await pending;
    expect(await cache.get(a), same(first));
    cache.adoptMerged('b', second);
    await Future<void>.delayed(Duration.zero);
    expect(first.closes, 1);
    expect(cache.has(a.id), isFalse);
    await cache.closeAll();
    expect(second.closes, 1);
  });
}
