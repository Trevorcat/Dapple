import 'package:dapple/services/ingest.dart';

import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:dapple/models.dart';
import 'package:dapple/services/detection.dart';
import 'package:dapple/services/merge_engine.dart';
import 'package:dapple/services/tool_models.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/screens/tools/merge_tool_page.dart';

import 'support/harness.dart';
import 'tools_test.dart' show FakeEngine;

class IncrementalFocusDetector extends FakeEngine {
  final List<List<String>> scans = [];
  final Map<String, int> captureTime = {};
  String kind = 'focus';
  @override
  Future<Map<String, dynamic>?> detect(
    List<String> paths,
    MergeHandle handle, {
    Map<String, dynamic> options = const {},
  }) async {
    scans.add([...paths]);
    final focus = paths.where((s) => !s.contains('other')).toList();
    final other = paths.where((s) => s.contains('other')).toList();
    return {
      'frames': [
        for (final path in paths)
          {'path': path, 'timestamp': captureTime[path]},
      ],
      'groups': [
        if (focus.length >= 2)
          {
            'kind': kind,
            'confidence': .95,
            'expectedCount': 50,
            'frames': [
              for (final path in focus) {'path': path, 'evStep': 0},
            ],
          },
        if (other.length >= 2)
          {
            'kind': 'bracket',
            'confidence': .95,
            'frames': [
              for (final path in other) {'path': path, 'evStep': 0},
            ],
          },
      ],
    };
  }
}

void main() {
  for (final oldVersion in [2, 3]) {
    for (final userUngrouped in [false, true]) {
      test(
        'revision $oldVersion cache rescans with focus engine and preserves user choices (ungrouped=$userUngrouped)',
        () async {
          final dir = await Directory.systemTemp.createTemp(
            'focus-cache-upgrade',
          );
          final detector = IncrementalFocusDetector();
          final app = AppState()
            ..useFoldersForTest(dir)
            ..nativeOk = false
            ..engine = detector;
          final ids = ['0', '1', '2'];
          for (final id in ids) {
            final path = '${dir.path}/capture$id.ARW';
            File(path).writeAsBytesSync([1]);
            detector.captureTime[path] = 1700000000 + int.parse(id);
            app.simulatePhotoForTest(
              Photo(
                id: id,
                name: 'capture$id.ARW',
                path: path,
                addedMs: 1700000000000 + int.parse(id),
              ),
            );
          }
          final cached = DetectedGroup(
            kind: 'burst',
            confidence: .95,
            photoIds: ids,
            evSteps: [0, 0, 0],
            startMs: 1700000000000,
          );
          final file = File('${dir.path}/detected1.json');
          await file.writeAsString(
            jsonEncode({
              'version': oldVersion,
              'scanned': ids,
              'dismissed': ['closed-card'],
              'ungrouped': userUngrouped ? ids : [],
              'groups': [cached.toJson()],
            }),
          );
          try {
            await app.loadDetectionForTest();
            await app.runDetection();
            expect(detector.scans.length, 1);
            expect(app.detected.single.isFocus, true);
            expect(app.captureCollections.isEmpty, userUngrouped);
            final saved = jsonDecode(await file.readAsString());
            expect(saved['version'], 4);
            expect(saved['dismissed'], ['closed-card']);
            expect(saved['ungrouped'], userUngrouped ? ids : []);
            await app.loadDetectionForTest();
            await app.runDetection();
            expect(
              detector.scans.length,
              1,
              reason: 'current revision must reuse the completed scan',
            );
          } finally {
            app.dispose();
            await dir.delete(recursive: true);
          }
        },
      );
    }
  }
  test(
    'continuous FTP completions cannot postpone metadata detection forever',
    () async {
      final dir = await Directory.systemTemp.createTemp('focus-throttle');
      final engine = IncrementalFocusDetector();
      final app = AppState()
        ..useFoldersForTest(dir)
        ..nativeOk = false
        ..engine = engine
        ..ready = true;
      IncomingFile file(int i) {
        final path = '${dir.path}/capture$i.ARW';
        File(path).writeAsBytesSync([1]);
        engine.captureTime[path] = 1700000000 + i;
        return IncomingFile(
          id: 'ftp:$i',
          name: 'capture$i.ARW',
          addedMs: 1700010000000 + i,
          path: path,
        );
      }

      try {
        app.ingestFtpFiles([file(1), file(2)]);
        await Future<void>.delayed(const Duration(seconds: 2));
        app.ingestFtpFiles([file(3)]);
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        expect(engine.scans.length, 1);
        for (var i = 0; i < 100 && app.detecting; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
      } finally {
        app.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 25));
        await dir.delete(recursive: true);
      }
    },
  );
  test('incremental focus sequence grows 1 to 12 to 33 to 50 without claiming missing originals', () async {
    final dir = await Directory.systemTemp.createTemp('focus-batches');
    final engine = IncrementalFocusDetector();
    final app = AppState()
      ..useFoldersForTest(dir)
      ..nativeOk = false
      ..engine = engine;
    var received = 0;
    Future<void> receive(int total) async {
      while (received < total) {
        final i = ++received, path = '${dir.path}/capture$i.ARW';
        File(path).writeAsBytesSync([1]);
        engine.captureTime[path] = 1700000000 + i;
        app.simulatePhotoForTest(
          Photo(
            id: '$i',
            name: 'capture$i.ARW',
            path: path,
            addedMs: 1700010000000 + i * 10000,
          ),
        );
      }
      await app.runDetection();
    }

    try {
      await receive(1);
      expect(app.captureCollections, isEmpty);
      await receive(12);
      expect(app.captureCollections.single.length, 12);
      expect(app.captureCollections.single.countLabel, '12/50 张');
      await receive(33);
      expect(app.captureCollections.single.length, 33);
      expect(app.captureCollections.single.countLabel, '33/50 张');
      await receive(50);
      expect(app.captureCollections.single.length, 50);
      expect(app.captureCollections.single.countLabel, '50 张');
      expect(app.captureCollections.single.isFocus, true);
      expect(engine.scans.last.length, 50);
      await app.ungroupCollection(app.captureCollections.single);
      expect(app.captureCollections, isEmpty);
      await app.runDetection();
      expect(app.captureCollections, isEmpty);
    } finally {
      app.dispose();
      await dir.delete(recursive: true);
    }
  });
  test(
    'focus detections retain expected count and originals stay original',
    () {
      final photos = {
        for (final id in ['a', 'b'])
          id: Photo(id: id, name: '$id.ARW', addedMs: 1),
      };
      final groups = parseDetection(
        {
          'groups': [
            {
              'kind': 'focus',
              'confidence': .95,
              'expectedCount': 50,
              'frames': [
                {'path': 'a'},
                {'path': 'b'},
              ],
            },
          ],
        },
        {'a': 'a', 'b': 'b'},
        {},
      );
      final g = groups.single;
      expect(g.isFocus, true);
      expect(g.expectedCount, 50);
      expect(g.title, contains('对焦包围'));
      expect(g.title, contains('2/50'));
      expect(DetectedGroup.fromJson(g.toJson()).expectedCount, 50);
      applyGroupBadges(groups, (id) => photos[id]);
      expect(photos['a']!.kind, PhotoKind.focusBracket);
      expect(photos['a']!.isMerged, false);
    },
  );
  test('unknown arrival times include old capture group and EXIF timestamps are filled immediately', () async {
    final dir = await Directory.systemTemp.createTemp('focus-incremental');
    final engine = IncrementalFocusDetector()..kind = 'burst';
    final app = AppState()
      ..useFoldersForTest(dir)
      ..nativeOk = false
      ..engine = engine;
    void add(int i, {bool other = false}) {
      final id = other ? 'other$i' : '$i', path = '${dir.path}/$id.ARW';
      File(path).writeAsBytesSync([1]);
      engine.captureTime[path] = 1700000000 + i;
      app.simulatePhotoForTest(
        Photo(
          id: id,
          name: '$id.ARW',
          path: path,
          addedMs: 1700010000000 + i * 10000,
        ),
      );
    }

    try {
      add(0);
      add(1);
      add(7, other: true);
      add(8, other: true);
      await app.runDetection();
      expect(app.photoById('0')!.takenMs, 1700000000000);
      final unrelated = app.captureCollections
          .singleWhere((g) => g.isBracket)
          .photoIds
          .toSet();
      add(2);
      await app.runDetection();
      expect(app.captureCollections.singleWhere((g) => g.isBurst).length, 3);
      expect(
        app.captureCollections.singleWhere((g) => g.isBracket).photoIds.toSet(),
        unrelated,
      );
      await app.ungroupCollection(
        app.captureCollections.singleWhere((g) => g.isBurst),
      );
      add(3);
      await app.runDetection();
      expect(app.captureCollections.where((g) => g.isBurst), isEmpty);
    } finally {
      app.dispose();
      await dir.delete(recursive: true);
    }
  });
  testWidgets(
    'focus collection opens a focus draft and follows newly received members',
    (t) async {
      useWindow(t, phoneSize);
      final app = AppState.demo()..engine = FakeEngine();
      final ids = app.editable.take(4).map((p) => p.id).toList();
      DetectedGroup group(int count) => DetectedGroup(
        kind: 'focus',
        confidence: .95,
        photoIds: ids.take(count).toList(),
        evSteps: List.filled(count, 0),
        startMs: 1,
        expectedCount: 50,
      );
      app.detected = [group(2)];
      await pumpDapple(t, app);
      await t.tap(
        find.byKey(ValueKey('collection-cover-${app.detected.single.key}')),
      );
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
      app.detected = [group(4)];
      app.notifyListeners();
      await t.pump();
      expect(find.textContaining('4/50'), findsWidgets);
      await t.tap(find.byKey(const ValueKey('collection-focus')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
      expect(
        t.widget<MergeToolPage>(find.byType(MergeToolPage)).draft.kind,
        ToolKind.focus,
      );
      expect(
        t
            .widget<MergeToolPage>(find.byType(MergeToolPage))
            .draft
            .sources
            .length,
        4,
      );
      await t.pumpWidget(const SizedBox.shrink());
      app.dispose();
    },
  );
}
