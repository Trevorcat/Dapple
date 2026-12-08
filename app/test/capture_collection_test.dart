import 'package:dapple/services/detection.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/screens/home/photo_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'support/harness.dart';
import 'tools_test.dart' show FakeEngine;
import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'package:dapple/models.dart';
import 'package:dapple/screens/editor/editor_page.dart';
import 'package:dapple/screens/home/capture_collection_page.dart';
import 'package:dapple/screens/tools/merge_tool_page.dart';
import 'package:dapple/services/tool_models.dart';
import 'package:dapple/services/merge_engine.dart';

class CollectionDetector extends FakeEngine {
  int scans = 0;
  final List<List<String>> pathsByScan = [];
  Completer<void>? detectGate;
  bool failDetection = false;
  @override
  Future<Map<String, dynamic>?> detect(List<String> paths, MergeHandle handle, {Map<String, dynamic> options = const {}}) async {
    scans++;
    pathsByScan.add([...paths]);
    final waiting = detectGate;
    detectGate = null;
    if (waiting != null) await waiting.future;
    if (failDetection) throw StateError('test detector failure');
    return {'groups': [{'kind': 'burst', 'confidence': .95, 'frames': [for (final path in paths) {'path': path, 'evStep': 0}]}]};
  }
}


void main() {
  Map<String, dynamic> group(String kind, List<String> paths) => {'kind': kind, 'confidence': .95,
    'frames': [for (final path in paths) {'path': path, 'evStep': 0}]};
  test('burst is a distinct collection kind and unknown detections never become panoramas', () {
    final groups = parseDetection({'groups': [group('burst', ['a', 'b', 'c']), group('unknown', ['d', 'e'])]},
      {for (final id in ['a', 'b', 'c', 'd', 'e']) id: id}, {});
    expect(groups.length, 1);
    expect(groups.single.kind, 'burst');
    expect(groups.single.title, isNot(contains('全景')));
    expect(DetectedGroup.fromJson(groups.single.toJson()).kind, 'burst');
  });
  test('members are unique and bracket ownership takes priority over overlapping burst suggestions', () {
    final groups = parseDetection({'groups': [group('burst', ['a', 'a', 'b', 'c']), group('bracket', ['a', 'b'])]},
      {'a': 'a', 'b': 'b', 'c': 'c'}, {});
    final all = groups.expand((g) => g.photoIds).toList();
    expect(all.toSet().length, all.length);
    expect(groups.singleWhere((g) => g.isBracket).photoIds, ['a', 'b']);
  });
  testWidgets('a capture collection defaults to one counted cover and selection exposes every original', (t) async {
    useWindow(t, phoneSize);
    final app = AppState.demo();
    final members = app.photos.take(3).map((p) => p.id).toList();
    final g = DetectedGroup(kind: 'burst', confidence: .95, photoIds: members, evSteps: [0, 0, 0], startMs: 1);
    app.detected = [g];
    await pumpDapple(t, app); await t.pump(const Duration(milliseconds: 200));
    expect(find.byKey(ValueKey('collection-cover-${g.key}')), findsOneWidget);
    final tiles = t.widgetList<PhotoTile>(find.byType(PhotoTile)).where((tile) => members.contains(tile.photo.id));
    expect(tiles.length, lessThan(members.length));
    app.enterSelect(members.first); await t.pump();
    expect(find.byKey(ValueKey('collection-cover-${g.key}')), findsNothing);
    expect(t.widgetList<PhotoTile>(find.byType(PhotoTile)).where((tile) => members.contains(tile.photo.id)).length, 3);
  });
  test('ungroup persists separately from suggestions and undo restores after restart', () async {
    final dir = Directory.systemTemp.createTempSync('dapple-collections-');
    AppState state() => AppState()..useFoldersForTest(dir)..nativeOk = false;
    final app = state();
    void populate(AppState a) {
      for (var i = 0; i < 3; i++) { a.simulatePhotoForTest(Photo(id: '$i', name: '$i.jpg', addedMs: i + 1, status: PhotoStatus.done)); }
    }
    populate(app);
    final g = DetectedGroup(kind: 'burst', confidence: .95, photoIds: ['0', '1', '2'], evSteps: [0, 0, 0], startMs: 1);
    app.detected = [g];
    app.dismissDetected(g);
    expect(app.captureCollections, hasLength(1));
    await app.ungroupCollection(g);
    expect(app.allPhotos, hasLength(3));
    expect(app.captureCollections, isEmpty);
    final restored = state(); populate(restored); await restored.loadDetectionForTest();
    expect(restored.captureCollections, isEmpty);
    expect(jsonDecode(File('${dir.path}/detected1.json').readAsStringSync())['ungrouped'], ['0', '1', '2']);
    final undo = app.toast!.onAction!();
    expect(undo, isA<Future<void>>(), reason: 'undo completes after its collection state is persisted');
    await undo;
    await restored.loadDetectionForTest();
    expect(app.captureCollections, hasLength(1));
    expect(restored.captureCollections, hasLength(1));
    app.dispose(); restored.dispose(); await dir.delete(recursive: true);
  });
  test('missing members project to survivors and singleton expands; bracket wins overlap', () {
    final app = AppState.demo();
    final ids = app.photos.take(3).map((p) => p.id).toList();
    DetectedGroup g(String kind, List<String> members) => DetectedGroup(kind: kind, confidence: .95, photoIds: members, evSteps: List.filled(members.length, 0), startMs: 1);
    app.detected = [g('burst', [ids[0], ids[1], 'gone']), g('bracket', [ids[0], ids[2]])];
    expect(app.captureCollections.single.kind, 'bracket');
    app.detected = [g('burst', [ids[0], ids[1], 'gone'])];
    expect(app.captureCollections.single.photoIds, ids.take(2));
    app.detected = [g('burst', [ids[0], 'gone'])];
    expect(app.captureCollections, isEmpty);
    app.dispose();
  });
  test('detection version upgrade rescans imports without reviving a user-ungrouped collection', () async {
    final dir = Directory.systemTemp.createTempSync('dapple-collection-upgrade-');
    final detector = CollectionDetector();
    final app = AppState()..useFoldersForTest(dir)..nativeOk = false..engine = detector;
    for (var i = 0; i < 3; i++) {
      final path = '${dir.path}/DSC0000$i.jpg'; File(path).writeAsBytesSync([1]);
      app.simulatePhotoForTest(Photo(id: '$i', name: 'DSC0000$i.jpg', addedMs: i + 1, status: PhotoStatus.done, path: path));
    }
    File('${dir.path}/detected1.json').writeAsStringSync(jsonEncode({'scanned': ['0', '1', '2'], 'dismissed': ['old-card'], 'ungrouped': ['0', '1', '2'], 'groups': []}));
    await app.loadDetectionForTest();
    await app.runDetection();
    expect(detector.scans, 1);
    expect(app.detected.single.kind, 'burst');
    expect(app.captureCollections, isEmpty);
    final saved = jsonDecode(File('${dir.path}/detected1.json').readAsStringSync());
    expect(saved['version'], 4);
    expect(saved['dismissed'], ['old-card']);
    expect(saved['ungrouped'], ['0', '1', '2']);
    await app.runDetection(); expect(detector.scans, 1);
    app.dispose(); await dir.delete(recursive: true);
  });
  test('tail detection includes the complete intersecting collection beyond the 30 second window', () async {
    final dir = Directory.systemTemp.createTempSync('dapple-collection-tail-');
    final detector = CollectionDetector();
    final app = AppState()..useFoldersForTest(dir)..nativeOk = false..engine = detector;
    void add(int i) {
      final path = '${dir.path}/DSC0000$i.jpg'; File(path).writeAsBytesSync([1]);
      app.simulatePhotoForTest(Photo(id: '$i', name: 'DSC0000$i.jpg', addedMs: i * 20000 + 1, status: PhotoStatus.done, path: path));
    }
    for (var i = 0; i < 3; i++) { add(i); }
    await app.runDetection();
    expect(app.captureCollections.single.photoIds.toSet(), {'0', '1', '2'});
    add(3); await app.runDetection();
    expect(detector.pathsByScan.last.toSet(), detector.pathsByScan.first.toSet().union({'${dir.path}/DSC00003.jpg'}));
    expect(app.captureCollections.single.photoIds.toSet(), {'0', '1', '2', '3'});
    app.dispose(); await dir.delete(recursive: true);
  });
  test('an arrival requested during detection triggers one follow-up without another user action', () async {
    final dir = Directory.systemTemp.createTempSync('dapple-collection-busy-');
    final gate = Completer<void>();
    final detector = CollectionDetector()..detectGate = gate;
    final app = AppState()..useFoldersForTest(dir)..nativeOk = false..engine = detector;
    void add(int i) {
      final path = '${dir.path}/DSC0000$i.jpg'; File(path).writeAsBytesSync([1]);
      app.simulatePhotoForTest(Photo(id: '$i', name: 'DSC0000$i.jpg', addedMs: i + 1, status: PhotoStatus.done, path: path));
    }
    add(0); add(1);
    final first = app.runDetection();
    expect(detector.scans, 1);
    add(2); await app.runDetection();
    gate.complete(); await first;
    for (var i = 0; i < 100 && app.detecting; i++) { await Future<void>.delayed(const Duration(milliseconds: 2)); }
    expect(detector.scans, 2);
    expect(app.captureCollections.single.photoIds.toSet(), {'0', '1', '2'});
    app.dispose(); await dir.delete(recursive: true);
  });
  test('failed detection does not retry without a request and disposal drops pending follow-up', () async {
    final dir = Directory.systemTemp.createTempSync('dapple-collection-stop-');
    final path = '${dir.path}/DSC00001.jpg'; File(path).writeAsBytesSync([1]);
    AppState state(CollectionDetector detector) => AppState()..useFoldersForTest(dir)..nativeOk = false..engine = detector
      ..simulatePhotoForTest(Photo(id: 'one', name: 'DSC00001.jpg', addedMs: 1, status: PhotoStatus.done, path: path));
    final failedEngine = CollectionDetector()..failDetection = true;
    final failed = state(failedEngine);
    await failed.runDetection(); await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(failedEngine.scans, 1); expect(failed.detecting, isFalse);
    failed.dispose();
    final gate = Completer<void>();
    final heldEngine = CollectionDetector()..detectGate = gate;
    final held = state(heldEngine);
    final job = held.runDetection();
    await held.runDetection();
    held.dispose(); gate.complete(); await job;
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(heldEngine.scans, 1); expect(held.detecting, isFalse);
    await dir.delete(recursive: true);
  });
  testWidgets('collection opens originals scoped to members and compose requires an explicit kind', (t) async {
    useWindow(t, phoneSize);
    final app = AppState.demo()..engine = FakeEngine();
    final ids = app.editable.take(3).map((p) => p.id).toList();
    final g = DetectedGroup(kind: 'burst', confidence: .95, photoIds: ids, evSteps: [0, 0, 0], startMs: 1);
    app.detected = [g];
    await pumpDapple(t, app);
    await t.tap(find.byKey(ValueKey('collection-cover-${g.key}')));
    await t.pump(); await t.pump(const Duration(milliseconds: 500));
    expect(find.byType(CaptureCollectionPage), findsOneWidget);
    expect(find.byType(MergeToolPage), findsNothing);
    final tiles = t.widgetList<PhotoTile>(find.byType(PhotoTile)).where((tile) => tile.viewerIds != null).toList();
    expect(tiles, hasLength(3));
    expect(tiles.first.viewerIds, ids);
    await t.tap(find.byKey(ValueKey('tile-${ids.first}')).last);
    await t.pump(); await t.pump(const Duration(milliseconds: 500));
    expect(t.widget<EditorPage>(find.byType(EditorPage)).viewerIds, ids);
    final dynamic pageState = t.state(find.byType(EditorPage));
    for (var i = 0; i < ids.length + 1; i++) {
      pageState.ctl.onSwipe(1);
      await t.pump(); await t.pump(const Duration(milliseconds: 400));
      expect(pageState.id, ids[(i + 1) % ids.length]);
    }
    pageState.ctl.onSwipe(-1);
    await t.pump(); await t.pump(const Duration(milliseconds: 400));
    expect(pageState.id, ids.first);
    Navigator.of(t.element(find.byType(EditorPage))).pop(); await t.pump(); await t.pump(const Duration(milliseconds: 500));
    await t.tap(find.byKey(const ValueKey('collection-compose'))); await t.pump(); await t.pump(const Duration(milliseconds: 500));
    expect(find.text('HDR 合成'), findsOneWidget);
    expect(find.text('全景拼接'), findsOneWidget);
    expect(find.text('景深合成'), findsOneWidget);
    await t.tap(find.text('景深合成')); await t.pump(); await t.pump(const Duration(milliseconds: 500));
    final draft = t.widget<MergeToolPage>(find.byType(MergeToolPage)).draft;
    expect(draft.kind.engineKind, 'focus');
    expect(draft.checked.map((s) => s.photoId).toSet(), ids.toSet());
    expect(t.takeException(), isNull);
  });
  testWidgets('one cover owns cross-date members and narrow large-text actions remain reachable', (t) async {
    useWindow(t, const Size(320, 640));
    t.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    final app = AppState.demo()..engine = FakeEngine();
    final members = app.editable.take(3).toList();
    final originalCount = app.allPhotos.length;
    for (var i = 0; i < members.length; i++) {
      members[i] = Photo.fromJson({...members[i].toJson(), 'addedMs': app.now.subtract(Duration(days: i)).millisecondsSinceEpoch});
      app.simulatePhotoForTest(members[i]);
    }
    final g = DetectedGroup(kind: 'burst', confidence: .95, photoIds: members.map((p) => p.id).toList(), evSteps: [0, 0, 0], startMs: 1);
    app.detected = [g];
    await pumpDapple(t, app);
    // at 1.8x the taller group header pushes the cover below the first screen of the lazy list: scroll to it
    await t.scrollUntilVisible(find.byType(CollectionCover), 200, scrollable: find.descendant(of: find.byKey(const ValueKey('home-scroll')), matching: find.byType(Scrollable)).first);
    expect(find.byType(CollectionCover), findsOneWidget);
    expect(t.widgetList<PhotoTile>(find.byType(PhotoTile)).where((p) => g.photoIds.contains(p.photo.id)), isEmpty);
    await t.ensureVisible(find.byKey(ValueKey('collection-cover-${g.key}')));
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.byKey(ValueKey('collection-cover-${g.key}')));
    await t.pump(); await t.pump(const Duration(milliseconds: 500));
    await t.tap(find.byKey(const ValueKey('collection-compose')));
    await t.pump(); await t.pump(const Duration(milliseconds: 500));
    await t.ensureVisible(find.text('景深合成'));
    expect(t.takeException(), isNull);
    Navigator.of(t.element(find.text('景深合成'))).pop();
    await t.pump(); await t.pump(const Duration(milliseconds: 500));
    await t.tap(find.byKey(const ValueKey('collection-select')));
    await t.pump(); await t.pump(const Duration(milliseconds: 500));
    expect(app.selectedIds.toSet(), g.photoIds.toSet());
    expect(app.allPhotos.length, originalCount);
    expect(find.byType(CollectionCover), findsNothing);
    expect(t.takeException(), isNull);
  });
}
