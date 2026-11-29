import 'dart:async';

import 'package:dapple/models.dart';
import 'package:dapple/native/dapple_session.dart';
import 'package:dapple/services/editor_engine.dart';
import 'package:dapple/services/library_prune.dart';
import 'package:dapple/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';

Photo raw(String id) => Photo(id: id, name: '$id.raf', addedMs: 1, status: PhotoStatus.done);

void main() {
  for (final latestOnly in [false, true]) {
    testWidgets('attach during a blocked open resumes ${latestOnly ? 'only latest C' : 'B'} after stale A finishes', (t) async {
      final app = AppState.demo();
      final a = raw('a'), b = raw('b'), c = raw('c');
      for (final p in [a, b, c]) { app.simulatePhotoForTest(p); }
      final gate = Completer<DappleSession?>();
      final opened = <String>[];
      app.sessions.testAvailable = true;
      app.sessions.testOpener = (p) {
        opened.add(p.id);
        if (p.id == a.id) return gate.future;
        throw (p.id == b.id ? '找不到原始文件' : 'cannot decode');
      };
      final opening = app.sessions.get(a); // A is already claimed; no placeholder/native IO is needed.
      final engine = EditorEngine(app);
      engine.attach(a);
      await t.pump();
      expect(engine.rendering, isTrue);
      engine.attach(b);
      if (latestOnly) engine.attach(c);
      expect(opened, ['a']);
      gate.complete(null);
      await opening;
      await t.pump();
      await t.pump();
      expect(opened, ['a', latestOnly ? 'c' : 'b']);
      expect(engine.photo!.id, latestOnly ? 'c' : 'b');
      expect(engine.openFailure, latestOnly ? SourceFailure.unreadable : SourceFailure.gone);
      expect(engine.previewOnly, isFalse, reason: 'the newest open completed, so no permanent loading hint');
      expect(engine.rendering, isFalse);
      engine.dispose();
      await t.pump(const Duration(seconds: 5));
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('disposing a blocked open does not restart queued attach or notify a disposed engine', (t) async {
    final app = AppState.demo();
    final a = raw('a'), b = raw('b');
    final gate = Completer<DappleSession?>();
    final opened = <String>[];
    app.sessions.testAvailable = true;
    app.sessions.testOpener = (p) { opened.add(p.id); return gate.future; };
    final opening = app.sessions.get(a);
    final engine = EditorEngine(app);
    var notifications = 0;
    engine.addListener(() => notifications++);
    engine.attach(a);
    await t.pump();
    engine.attach(b);
    engine.dispose();
    final atDispose = notifications;
    gate.complete(null);
    await opening;
    await t.pump();
    await t.pump(const Duration(seconds: 5));
    expect(opened, ['a']);
    expect(notifications, atDispose);
    expect(engine.rendering, isFalse);
    expect(t.takeException(), isNull);
  });
}
