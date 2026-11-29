import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:dapple/models.dart';
import 'package:dapple/services/merge_check.dart';
import 'package:dapple/services/tool_models.dart';
import 'package:dapple/screens/tools/merge_tool_page.dart';
import 'package:dapple/state/app_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'tools_test.dart' show FakeEngine;
import 'support/harness.dart';

ToolKind get focus =>
    ToolKind.values.firstWhere((kind) => kind.name == 'focus');
Finder key(String value) => find.byKey(ValueKey(value));
Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(milliseconds: 150));
  }
}

void main() {
  test('focus has its own engine/options and never inherits panorama cropping or HDR deghost', () {
    final d =
        MergeDraft(
            kind: focus,
            sources: [
              DraftSource(photoId: 'a', label: '', timeMs: 1),
              DraftSource(photoId: 'b', label: '', timeMs: 2),
            ],
          )
          ..crop = true
          ..fill = true
          ..deghost = 'high'
          ..align = false;
    expect(d.kind.engineKind, 'focus');
    expect(d.kind.photoKind.name, 'focus');
    expect(d.options(), {
      'base': 1,
      'align': false,
      'quality': 'full',
      'longEdge': 0,
    });
  });
  test(
    'focus accepts the same framing/exposure but warns for unrelated scenes',
    () {
      FrameProbe scene(int seed) {
        final random = Random(seed);
        return FrameProbe(
          64,
          48,
          Float32List.fromList(
            List.generate(64 * 48, (_) => random.nextDouble()),
          ),
          ev: 0,
        );
      }

      final a = scene(7), b = scene(8000);
      expect(checkFrames('focus', [a, a]).isOk, isTrue);
      expect(checkFrames('focus', [a, b]).problem, MergeProblem.notSameScene);
    },
  );
  testWidgets('the import menu offers independent 景深合成 and opens its picker', (
    t,
  ) async {
    useWindow(t, phoneSize);
    final app = AppState.demo()..engine = FakeEngine();
    await pumpDapple(t, app);
    await t.tap(key('import-button'));
    await settle(t);
    expect(key('tool-focus'), findsOneWidget);
    await t.tap(key('tool-focus'));
    await settle(t);
    expect(find.byType(MergeToolPage), findsOneWidget);
    expect(
      t.widget<MergeToolPage>(find.byType(MergeToolPage)).draft.kind.engineKind,
      'focus',
    );
    expect(find.byType(BottomSheet), findsOneWidget);
  });
  testWidgets(
    'selection composition offers focus with only align/base controls and focus guidance',
    (t) async {
      useWindow(t, phoneSize);
      final app = AppState.demo()..engine = FakeEngine();
      await pumpDapple(t, app);
      final done = app.photos
          .where((p) => p.status == PhotoStatus.done)
          .take(2)
          .toList();
      app.enterSelect(done[0].id);
      app.toggleSelect(done[1].id);
      await t.pump();
      await t.tap(key('sel-compose'));
      await settle(t);
      expect(find.text('景深合成'), findsOneWidget);
      await t.tap(find.text('景深合成'));
      await settle(t);
      final page = t.widget<MergeToolPage>(find.byType(MergeToolPage));
      expect(page.draft.kind.engineKind, 'focus');
      expect(page.draft.checked.length, 2);
      expect(key('tool-align'), findsOneWidget);
      for (final id in [
        'tool-deghost',
        'tool-projection',
        'tool-crop',
        'tool-fill',
      ]) {
        expect(key(id), findsNothing);
      }
      expect(find.textContaining('不同对焦'), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );
  testWidgets(
    'focus job uses the phone output cap and persists a separate editable result with provenance',
    (t) async {
      final app = AppState.demo();
      final engine = FakeEngine();
      app.engine = engine;
      final inputs = app.photos.take(2).toList();
      final draft = app.draftForPhotos(focus, inputs);
      final job = await app.startMerge(draft);
      await t.pump();
      await t.pump();
      expect(engine.merges.single.kind, 'focus');
      expect(engine.merges.single.options['longEdge'], AppState.hdrLongEdge);
      expect(engine.merges.single.options.containsKey('crop'), isFalse);
      expect(engine.merges.single.dngOut, startsWith('FOCUS_'));
      expect(job.status, JobStatus.done);
      final result = job.result!;
      expect(result.kind.name, 'focus');
      expect(result.edit.auto, isFalse);
      final saved = result.toJson();
      expect(saved['kind'], 'focus');
      expect(
        saved['mergeSources'],
        draft.checked.map((s) => s.photoId).toList(),
      );
      expect(saved['mergeReport'], {'kind': 'focus'});
      final restored = Photo.fromJson(saved);
      expect(restored.kind.name, 'focus');
      expect(restored.isMerged, isTrue);
      expect(restored.mergeSources, result.mergeSources);
      expect(restored.mergeReport, result.mergeReport);
      for (final input in inputs) {
        expect(app.photoById(input.id), same(input));
      }
    },
  );
  testWidgets('focus cancellation retains all sources and creates no result', (
    t,
  ) async {
    final app = AppState.demo();
    final engine = FakeEngine()..gate = Completer<void>();
    app.engine = engine;
    final count = app.photos.length;
    final job = await app.startMerge(
      app.draftForPhotos(focus, app.photos.take(2).toList()),
    );
    app.cancelJob(job);
    engine.gate!.complete();
    await t.pump();
    await t.pump();
    expect(job.status, JobStatus.cancelled);
    expect(job.result, isNull);
    expect(app.photos.length, count);
  });
}
