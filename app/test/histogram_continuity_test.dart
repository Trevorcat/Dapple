import 'dart:ui' as ui;

import 'package:dapple/models.dart';
import 'package:dapple/screens/editor/editor_controller.dart';
import 'package:dapple/screens/editor/fold_panels.dart';
import 'package:dapple/services/editor_engine.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

List<double> peak(int bin) =>
    List.generate(64, (i) => (1 - (i - bin).abs() / 8).clamp(0.0, 1.0));
Analysis analysis(List<double> hist) => Analysis(hist, .1, .5, .9, 'mid-mid');

class HistogramCtl implements EditorController {
  HistogramCtl(this.app, this.engine);
  @override
  final AppState app;
  @override
  final EditorEngine engine;
  int fallbackReads = 0;
  List<double> demo = peak(18);
  @override
  Analysis Function() get analysis => () {
    if (!engine.live) return Analysis(demo, .1, .5, .9, 'mid-mid');
    if (engine.analysis != null) return engine.analysis!;
    fallbackReads++;
    return Analysis(List.filled(64, 1 / 64), .1, .5, .9, 'mid-mid');
  };
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final boundary = GlobalKey();
  late AppState app;
  late EditorEngine engine;
  late HistogramCtl ctl;
  setUp(() {
    app = AppState.demo();
    app.sessions.testAvailable = false;
    engine = EditorEngine(app)
      ..attach(Photo(id: 'a', name: 'a.jpg', addedMs: 1));
    ctl = HistogramCtl(app, engine);
    app.sessions.testAvailable = true;
  });
  Future<void> host(WidgetTester t, {bool reduce = false}) => t.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.light),
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: reduce),
        child: Center(
          child: RepaintBoundary(
            key: boundary,
            child: SizedBox(
              width: 256,
              height: 100,
              child: HistogramCard(ctl: ctl),
            ),
          ),
        ),
      ),
    ),
  );
  List<double> visible(WidgetTester t) {
    final paint = t.widget<CustomPaint>(
      find
          .descendant(
            of: find.byKey(const ValueKey('histogram')),
            matching: find.byType(CustomPaint),
          )
          .first,
    );
    return List<double>.from((paint.painter as dynamic).hist as List<double>);
  }

  Future<List<int>> pixels(WidgetTester t) async => (await t.runAsync(() async {
    final render =
        boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final image = await render.toImage(pixelRatio: 1);
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final result = data!.buffer.asUint8List().toList();
    image.dispose();
    return result;
  }))!;
  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    engine.dispose();
  }

  testWidgets(
    'pending new photo retains plotted pixels without reading the uniform fallback as real data',
    (t) async {
      final semantics = t.ensureSemantics();
      engine.analysis = analysis(peak(18));
      await host(t);
      final before = await pixels(t);
      app.sessions.testAvailable = false;
      engine.attach(Photo(id: 'b', name: 'b.jpg', addedMs: 2));
      app.sessions.testAvailable = true;
      engine.notifyListeners();
      await t.pump();
      final pending = await pixels(t);
      final changed = List.generate(
        before.length,
        (i) => i,
      ).where((i) => before[i] != pending[i]).length;
      expect(
        changed,
        0,
        reason: 'the synthetic 64-bin plateau must never replace the last drawn real curve',
      );
      expect(ctl.fallbackReads, 0);
      expect(find.bySemanticsLabel('直方图，更新中'), findsOneWidget);
      expect(
        engine.analysis,
        isNull,
        reason: 'display continuity must not publish old-photo analysis to classification',
      );
      semantics.dispose();
      await close(t);
    },
  );
  testWidgets(
    'first pending histogram paints only its grid, without a fabricated plateau',
    (t) async {
      await host(t);
      expect(visible(t).every((v) => v == 0), isTrue);
      expect(ctl.fallbackReads, 0);
      await close(t);
    },
  );
  testWidgets(
    'new 64-bin results morph from the visible curve and interrupted results start continuously',
    (t) async {
      final a = peak(18), b = peak(46), c = peak(8);
      engine.analysis = analysis(a);
      await host(t);
      engine.analysis = analysis(b);
      engine.notifyListeners();
      await t.pump();
      expect(
        visible(t),
        a,
        reason: 'a real update starts at the currently displayed bins',
      );
      await t.pump(const Duration(milliseconds: 75));
      final mid = visible(t);
      expect(mid.length, 64);
      expect(mid, isNot(a));
      expect(mid, isNot(b));
      expect(mid[18] + mid[46], closeTo(1, .001));
      expect(mid[18], lessThan(.75));
      expect(mid[46], lessThan(.75));
      engine.analysis = analysis(c);
      engine.notifyListeners();
      await t.pump();
      expect(
        visible(t),
        mid,
        reason: 'rapid updates redirect from the actual intermediate curve',
      );
      await t.pump(const Duration(milliseconds: 180));
      expect(visible(t), c);
      await close(t);
    },
  );
  testWidgets(
    'demo edits still update their real curve and reduced motion resolves immediately',
    (t) async {
      app.sessions.testAvailable = false;
      await host(t, reduce: true);
      expect(visible(t), ctl.demo);
      ctl.demo = peak(44);
      app.editTick.value++;
      await t.pump();
      expect(visible(t), ctl.demo);
      await close(t);
    },
  );
  testWidgets(
    'only a long pending interval shows 更新中 and a real result clears it immediately',
    (t) async {
      await host(t);
      expect(find.text('更新中'), findsNothing);
      await t.pump(const Duration(milliseconds: 399));
      expect(find.text('更新中'), findsNothing);
      await t.pump(const Duration(milliseconds: 1));
      expect(find.text('更新中'), findsOneWidget);
      engine.analysis = analysis(peak(28));
      engine.notifyListeners();
      await t.pump();
      expect(find.text('更新中'), findsNothing);
      expect(
        visible(t),
        peak(28),
        reason: 'the first true result appears directly',
      );
      engine.analysis = null;
      engine.notifyListeners();
      await t.pump();
      await t.pump(const Duration(milliseconds: 40));
      engine.analysis = analysis(peak(40));
      engine.notifyListeners();
      await t.pump();
      expect(find.text('更新中'), findsNothing);
      await close(t);
      await t.pump(const Duration(seconds: 1));
      expect(t.takeException(), isNull);
    },
  );
}
