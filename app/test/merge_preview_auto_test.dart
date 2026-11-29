import 'package:dapple/models.dart';
import 'package:dapple/services/tool_models.dart';
import 'package:dapple/screens/tools/merge_tool_page.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'tools_test.dart' show FakeEngine;

class PreviewApp extends AppState {
  @override
  String get scratchPath => 'build';
  @override
  Future<({String path, bool temp})> resolveSource(Photo photo) async =>
      (path: photo.id, temp: false);
}

void main() {
  for (final kind in [ToolKind.hdr, ToolKind.pano, ToolKind.focus]) {
    for (final enabled in [false, true]) {
      testWidgets(
        '${kind.name} preview honors explicit auto=$enabled and strength',
        (t) async {
          final app = PreviewApp();
          final fake = FakeEngine();
          app.engine = fake;
          app.settings.autoProcess = enabled;
          app.settings.toneStrength = 75;
          for (final id in ['a', 'b']) {
            app.simulatePhotoForTest(
              Photo(
                id: id,
                name: '$id.jpg',
                addedMs: 1,
                status: PhotoStatus.done,
              ),
            );
          }
          final draft = app.draftForPhotos(kind, app.photos);
          await t.pumpWidget(
            MaterialApp(
              theme: buildTheme(Brightness.light),
              home: MergeToolPage(app: app, draft: draft),
            ),
          );
          await t.pump(const Duration(milliseconds: 901));
          await t.pump();
          expect(fake.merges.length, 1);
          final dynamic request = fake.merges.single;
          expect(request.autoPreview, enabled);
          expect(request.autoStrength, .75);
          await t.pumpWidget(const SizedBox());
        },
      );
    }
  }
  testWidgets(
    'merged result initializes the same explicit arrival auto choice as its preview',
    (t) async {
      final app = AppState.demo()..engine = FakeEngine();
      app.settings.autoProcess = true;
      final job = await app.startMerge(
        app.draftForPhotos(ToolKind.focus, app.photos.take(2).toList()),
      );
      await t.pump();
      await t.pump();
      expect(job.result!.edit.auto, isTrue);
      app.settings.autoProcess = false;
      expect(
        job.result!.edit.auto,
        isTrue,
        reason: 'later arrival preference changes must not rewrite this result',
      );
    },
  );
}
