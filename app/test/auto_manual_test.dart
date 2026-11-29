import 'dart:convert';
import 'dart:async';

import 'package:dapple/model/params.dart';
import 'package:dapple/models.dart';
import 'package:dapple/screens/editor/pad_panel.dart';
import 'package:dapple/services/base_swatch_sources.dart';
import 'package:dapple/services/editor_engine.dart';
import 'package:dapple/services/gpu_view_backend.dart';
import 'package:dapple/native/dapple_session.dart';
import 'package:dapple/state/app_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'editor_layout_refinement_test.dart' show openLayout, key;
import 'editor_file_paging_test.dart' show solid;
import 'editor_gpu_identity_test.dart' show FakeGpu, FakeSession;

void main() {
  test('new settings and edits default off while arrival choice initializes only new edits', () {
    expect(AppSettings().autoProcess, isFalse);
    expect(EditState.empty.auto, isFalse);
    expect(EditState.empty.isAdjusted, isFalse);
    final app = AppState.demo();
    app.settings.autoProcess = false;
    expect(app.freshEdit.auto, isFalse);
    app.settings.autoProcess = true;
    expect(app.freshEdit.auto, isTrue);
    app.simulateArrival(0);
    expect(app.photos.firstWhere((p) => p.id.startsWith('demo_new_')).edit.auto, isTrue);
  });
  test('auto state round trips explicitly and legacy missing auto keeps its historical on default', () {
    for (final value in [false, true]) {
      final edit = EditState.empty.copyWith(auto: value);
      expect(edit.toJson()['auto'], value);
      expect(EditState.fromJson(jsonDecode(jsonEncode(edit.toJson())) as Map<String, dynamic>).auto, value);
    }
    expect(EditState.fromJson({'v': 2, 'values': {}}).auto, isTrue);
    final old = {'id': 'old', 'name': 'old.jpg', 'addedMs': 1, 'edit': {'v': 2, 'values': {}}};
    expect(Photo.fromJson(old, legacyAuto: false).edit.auto, isFalse);
    expect(Photo.fromJson(old, legacyAuto: true).edit.auto, isTrue);
    final explicit = {...old, 'edit': {'auto': true}};
    expect(Photo.fromJson(explicit, legacyAuto: false).edit.auto, isTrue);
    final migrated = Photo.fromJson(old, legacyAuto: false);
    expect(Photo.fromJson(migrated.toJson(), legacyAuto: true).edit.auto, isFalse);
  });
  test('manual auto ignores arrival preference and excludes every automatic geometry input', () {
    final app = AppState.demo();
    app.settings.autoProcess = false;
    final photo = app.photos.first;
    photo.correction = {'exposure': 8.0, 'vibrance': 6.0, 'crop': '1:1', 'rot': 90, 'rotate': 90, 'straighten': 12.0,
      'flip': true, 'reshape': {'face': 1}, 'perspective': [1, 2, 3]};
    photo.edit = EditState.empty.copyWith(auto: true);
    final wire = app.wireParams(photo);
    expect(wire['exposure'], 8.0);
    expect(wire['vibrance'], 6.0);
    for (final k in ['crop', 'rot', 'rotate', 'straighten', 'flip', 'reshape', 'perspective']) { expect(wire.containsKey(k), isFalse, reason: k); }
    expect(app.liveEdited(photo), isTrue, reason: 'live export uses the same per-photo auto state');
    photo.edit = photo.edit.copyWith(crop: '4:5', rot: 180, flip: true, values: {'straighten': 2});
    final on = app.wireParams(photo);
    photo.edit = photo.edit.copyWith(auto: false);
    final off = app.wireParams(photo);
    for (final k in ['crop', 'rot', 'flip', 'straighten']) { expect(on[k], off[k], reason: 'auto cannot change user geometry: $k'); }
    final swatch = swatchParams(photo.correction, null, auto: true);
    expect(swatch['exposure'], 8.0);
    expect(swatch.containsKey('crop'), isFalse);
    expect(swatch.containsKey('straighten'), isFalse);
  });
  testWidgets('arrival off still allows repeated manual toolbar auto with single-photo undo and persistent state', (t) async {
    final app = await openLayout(t, const Size(692, 763));
    final ctl = t.widget<PadRow>(find.byType(PadRow)).ctl;
    final id = ctl.photoId();
    final other = app.photos.firstWhere((p) => p.id != id);
    final otherEdit = other.edit;
    app.settings.autoProcess = false;
    app.applyEdit(id, (e) => e.copyWith(auto: false));
    app.changed(); await t.pump();
    final image = key('photo-source-raster').evaluate().single;
    final imageRect = t.getRect(key('photo-source-raster'));
    await t.tap(key('toolbar-auto')); await t.pump();
    expect(app.editOf(id).auto, isTrue);
    expect(other.edit, same(otherEdit));
    expect(key('photo-source-raster').evaluate().single, same(image));
    expect(t.getRect(key('photo-source-raster')), imageRect);
    app.undo(id); await t.pump(); expect(app.editOf(id).auto, isFalse);
    app.redo(id); await t.pump(); expect(app.editOf(id).auto, isTrue);
    await t.tap(key('toolbar-auto')); await t.pump(); expect(app.editOf(id).auto, isFalse);
    expect(EditState.fromJson(app.editOf(id).toJson()).auto, isFalse);
    expect(t.takeException(), isNull);
  });
  test('swatch identity follows the photo auto choice, not the new-arrival setting', () {
    final app = AppState.demo();
    final photo = app.photos.first;
    final source = SessionSwatchSource(app, photo);
    final before = source.key;
    app.settings.autoProcess = !app.settings.autoProcess;
    expect(source.key, before);
    photo.edit = photo.edit.copyWith(auto: !photo.edit.auto);
    expect(source.key, isNot(before));
  });
  testWidgets('manual auto keeps the current native image while its new rendering is pending', (t) async {
    final app = AppState.demo();
    final photo = Photo(id: 'real', name: 'real.jpg', addedMs: 1, status: PhotoStatus.done);
    app.simulatePhotoForTest(photo);
    app.sessions.testAvailable = true;
    final gate = Completer<DappleSession?>();
    app.sessions.testOpener = (_) => gate.future;
    final opening = app.sessions.get(photo);
    final engine = EditorEngine(app)..attach(photo);
    await t.pump();
    final frame = await t.runAsync(() => solid(const Color(0xff123456), 90, 60));
    engine.image = frame;
    final gpu = FakeGpu();
    engine.useGpuForTest(gpu);
    engine.submitGpuForTest(FakeSession());
    gpu.onFrame!(GpuFrameEvent(gpu.seq, 0, 90, 60, 1, 1, 1));
    app.applyEdit(photo.id, (e) => e.copyWith(auto: true));
    engine.edited(); await t.pump();
    expect(engine.image, same(frame));
    expect(engine.gpuTextureId, 777);
    expect(engine.gpuAspect, closeTo(1.5, .001));
    expect(engine.rendering, isTrue);
    engine.dispose(); gate.complete(null); await opening;
    await t.pump(); await t.pump(const Duration(seconds: 5));
    expect(t.takeException(), isNull);
  });
}
