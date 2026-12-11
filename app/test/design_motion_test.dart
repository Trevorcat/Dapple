// Motion of the new visual language (docs/design/ui/motion.md): the brush curve on a real indicator, press timings (70 ms in,
// at least 80 ms visible, 180 ms back, 50 ms delay inside scrollables), the dry-brush trail, and the toast's pause logic
// (>= 8 s, paused while the user works in the same area, 2 s left after a pause, own semantics node for the action).
// All of it runs on the fake clock: `pump(duration)` advances the timers.
import 'package:dapple/app.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:dapple/widgets/controls.dart';
import 'package:dapple/widgets/material/brush.dart';
import 'package:dapple/widgets/material/ceramic.dart';
import 'package:dapple/widgets/material/press.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _host(Widget child, {bool reduce = false}) => MaterialApp(
      theme: buildTheme(Brightness.light),
      home: MediaQuery(data: MediaQueryData(disableAnimations: reduce), child: Scaffold(body: Center(child: child))),
    );

Future<void> ms(WidgetTester t, int n) => t.pump(Duration(milliseconds: n));

/// Lets [n] ms pass in 50 ms frames (one big pump is a single frame: an animation that starts inside it has not moved yet).
Future<void> run(WidgetTester t, int n) async {
  for (var i = 0; i < n; i += 50) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  group('brush curve on a real indicator', () {
    Widget seg(ValueNotifier<int> idx) => ValueListenableBuilder<int>(
          valueListenable: idx,
          builder: (_, i, _) => SizedBox(width: 300, child: DSegmented(labels: const ['a', 'b', 'c'], index: i, onChanged: (v) => idx.value = v)),
        );

    testWidgets('crossing two cells takes 490 ms along the curve: slow start, fast middle, lands on the cell', (t) async {
      final idx = ValueNotifier(0);
      await t.pumpWidget(_host(seg(idx)));
      final raised = find.byType(CeramicRaised);
      final x0 = t.getTopLeft(raised).dx;
      await t.tapAt(t.getCenter(find.text('c')));
      await ms(t, 1);
      // the curve's value at progress p, mapped onto the 196 dp between cell 0 and cell 2
      double at(int elapsed) => (t.getTopLeft(raised).dx - x0) / 196;
      await ms(t, 99); // 100 ms = 20 % of 490 ms
      expect(at(100), closeTo(const BrushCurve().transform(100 / 490), 0.02));
      expect(at(100), lessThan(0.12), reason: 'slow start');
      await ms(t, 145); // 245 ms = 50 %
      expect(at(245), closeTo(const BrushCurve().transform(0.5), 0.02));
      await ms(t, 300);
      expect(at(545), closeTo(1, 0.002), reason: 'lands on the cell');
    });

    final trailFinder = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is DryBrushTrail);
    DryBrushTrail painter(WidgetTester t) => (t.widget<CustomPaint>(trailFinder).painter as DryBrushTrail);

    testWidgets('one cell takes 430 ms (370 + 60); the trail is drawn while it moves and gone 120 ms after', (t) async {
      expect(MatMotion.indicator(1), const Duration(milliseconds: 430));
      expect(MatMotion.indicator(3), const Duration(milliseconds: 550));
      expect(MatMotion.trailDryMs, 120);
      final idx = ValueNotifier(0);
      await t.pumpWidget(_host(seg(idx)));
      expect(trailFinder, findsNothing, reason: 'nothing at rest');
      await t.tapAt(t.getCenter(find.text('b')));
      await ms(t, 1);
      expect(trailFinder, findsOneWidget, reason: 'the trail is drawn while it moves');
      expect(painter(t).length, lessThan(0.5), reason: 'zero length at the start');
      await run(t, 250);
      expect(painter(t).length, greaterThan(2), reason: 'a trail mid-move');
      await run(t, 200); // 451 ms: the move (430 ms) has ended, the trail is drying
      expect(trailFinder, findsOneWidget, reason: 'the after-glow is still there');
      await run(t, 150); // 600 ms > 430 + 120
      expect(trailFinder, findsNothing);
    });

    testWidgets('the trail head is the block\'s trailing edge at every frame', (t) async {
      final idx = ValueNotifier(0);
      await t.pumpWidget(_host(seg(idx)));
      await t.tapAt(t.getCenter(find.text('c')));
      await ms(t, 1);
      for (var i = 0; i < 9; i++) {
        await ms(t, 50);
        if (trailFinder.evaluate().isEmpty) break;
        final p = painter(t);
        final origin = t.getTopLeft(trailFinder).dx;
        expect(origin + p.head, closeTo(t.getTopLeft(find.byType(CeramicRaised)).dx, 0.5), reason: 'frame $i');
      }
    });

    testWidgets('moving back left: the head follows the block\'s right edge', (t) async {
      final idx = ValueNotifier(2);
      await t.pumpWidget(_host(seg(idx)));
      await t.tapAt(t.getCenter(find.text('a')));
      await ms(t, 1);
      for (var i = 0; i < 9; i++) {
        await ms(t, 50);
        if (trailFinder.evaluate().isEmpty) break;
        final p = painter(t);
        final origin = t.getTopLeft(trailFinder).dx;
        expect(origin + p.head, closeTo(t.getTopRight(find.byType(CeramicRaised)).dx, 0.5), reason: 'frame $i');
      }
    });

    testWidgets('reduce motion: the indicator is there at once, no trail', (t) async {
      final idx = ValueNotifier(0);
      await t.pumpWidget(_host(seg(idx), reduce: true));
      final x0 = t.getTopLeft(find.byType(CeramicRaised)).dx;
      await t.tapAt(t.getCenter(find.text('c')));
      await ms(t, 1);
      expect(t.getTopLeft(find.byType(CeramicRaised)).dx - x0, closeTo(196, 1));
      expect(trailFinder, findsNothing);
    });

    test('the trail is faint and tied to the motion: peak <= 0.28, nothing at start and rest, longest while fast', () {
      expect(MatMotion.trailPeakOpacity, 0.28);
      const dur = 430.0;
      double maxOp = 0, maxLen = 0, lenAtMax = 0;
      for (var e = 0.0; e <= dur + 120; e += 5) {
        final f = TrailFrame.at(e, dur, 0, 1);
        expect(f.opacity, lessThanOrEqualTo(0.28 + 1e-9));
        if (f.length > maxLen) {
          maxLen = f.length;
          lenAtMax = e;
        }
        maxOp = f.opacity > maxOp ? f.opacity : maxOp;
      }
      expect(maxOp, greaterThan(0.2), reason: 'reaches near the peak at top speed');
      expect(lenAtMax, inInclusiveRange(150, 330), reason: 'longest while the block is fast');
      expect(TrailFrame.at(0, dur, 0, 1).length, 0);
      expect(TrailFrame.at(dur + 120, dur, 0, 1).opacity, 0);
      expect(TrailFrame.at(dur + 120, dur, 0, 1).length, closeTo(0, 1e-9), reason: 'the tail has caught up with the head');
      expect(TrailFrame.at(dur * 0.9, dur, 0, 1).opacity, lessThan(maxOp * 0.7), reason: 'fades as it slows');
    });

    testWidgets('BrushGlide: a knob glides 0.46 s along the curve, jumps while dragged', (t) async {
      late BrushGlide g;
      await t.pumpWidget(_host(_Glide(onReady: (v) => g = v)));
      g.glideTo(1);
      await ms(t, 1);
      await ms(t, 229); // 230 ms = 50 %
      expect(g.value, closeTo(const BrushCurve().transform(0.5), 0.02));
      await ms(t, 240);
      expect(g.value, closeTo(1, 1e-9));
      g.jump(0.2);
      expect(g.value, 0.2);
      expect(g.isGliding, isFalse);
    });
  });

  group('press', () {
    Widget host(void Function(double) sink, {bool inList = false, VoidCallback? onTap}) {
      final p = Pressable(
        onTap: onTap ?? () {},
        builder: (context, v) {
          sink(v);
          return const SizedBox(width: 120, height: 48, child: ColoredBox(color: Colors.white));
        },
      );
      return _host(inList ? SizedBox(height: 300, child: ListView(children: [p, const SizedBox(height: 900)])) : p);
    }

    testWidgets('pressed on pointer DOWN: 70 ms to the bottom, stays at least 80 ms, 180 ms back, no overshoot', (t) async {
      var v = 0.0, max = 0.0;
      await t.pumpWidget(host((x) {
        v = x;
        if (x > max) max = x;
      }));
      final g = await t.startGesture(t.getCenter(find.byType(Pressable)));
      await ms(t, 1); // the first frame starts the clock of the animation
      await ms(t, 35);
      expect(v, inExclusiveRange(0.0, 0.5), reason: 'cubic-bezier(.5,0,1,1) is slow at first');
      await ms(t, 40); // 75 ms in
      expect(v, closeTo(1, 0.005), reason: '70 ms to the bottom');
      await g.up(); // the finger lifts at about 76 ms, before the 80 ms minimum
      await ms(t, 2);
      expect(v, closeTo(1, 0.005), reason: 'still down: the minimum visible time (80 ms) has not passed');
      await ms(t, 40); // well after 80 ms: the return has started
      await ms(t, 30);
      expect(v, lessThan(0.95));
      await ms(t, 300);
      expect(v, 0);
      expect(max, lessThanOrEqualTo(1.0), reason: 'never past the bottom');
    });

    testWidgets('a quick tap still shows the pressed state for at least 80 ms', (t) async {
      var v = 0.0;
      var taps = 0;
      await t.pumpWidget(host((x) => v = x, onTap: () => taps++));
      await t.tap(find.byType(Pressable)); // down and up in the same instant
      expect(taps, 1);
      await ms(t, 1);
      await ms(t, 60);
      expect(v, greaterThan(0.5));
      await ms(t, 40); // 100 ms: the 80 ms minimum is over, it returns
      expect(v, lessThan(1));
      await run(t, 400);
      expect(v, 0);
    });

    testWidgets('inside a scrollable the press starts after 50 ms (a scroll never flashes it); a tap still shows it', (t) async {
      var v = 0.0;
      var taps = 0;
      await t.pumpWidget(host((x) => v = x, inList: true, onTap: () => taps++));
      final g = await t.startGesture(t.getCenter(find.byType(Pressable)));
      await ms(t, 30);
      expect(v, 0, reason: 'before 50 ms nothing is pressed');
      await ms(t, 30); // 60 ms: the delay fired
      await ms(t, 30);
      expect(v, greaterThan(0));
      await g.up();
      await run(t, 600);
      expect(v, 0, reason: 'released and settled');
      // a scroll takes the gesture before 50 ms: it never presses
      final g2 = await t.startGesture(t.getCenter(find.byType(Pressable)));
      await g2.moveBy(const Offset(0, -60));
      await ms(t, 20);
      await g2.moveBy(const Offset(0, -60));
      await ms(t, 100);
      expect(v, 0, reason: 'the scroll won the gesture');
      await g2.up();
      await run(t, 600);
      await t.drag(find.byType(ListView), const Offset(0, 300)); // back to the top
      await run(t, 800);
      // a quick tap (down and up within 50 ms) presses for the minimum time
      await t.tap(find.byType(Pressable));
      expect(taps, 2);
      await ms(t, 1);
      await ms(t, 60);
      expect(v, greaterThan(0.5), reason: 'a tap that ends before the delay still shows');
      await run(t, 600);
    });
  });

  group('toast', () {
    Future<AppState> pumpToast(WidgetTester t) async {
      final app = AppState.demo();
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(body: Stack(children: [ToastLayer(app: app, bottom: 40)])),
      ));
      return app;
    }

    testWidgets('with an action it stays 8 s, and is gone right after', (t) async {
      final app = await pumpToast(t);
      app.showToast('已复位光线', actionLabel: '撤销', onAction: () {});
      await ms(t, 1);
      await ms(t, 7400);
      expect(app.toast, isNotNull, reason: 'still there at 7.4 s: the old 4 s is gone');
      await ms(t, 700);
      expect(app.toast, isNull);
      await ms(t, 300);
      expect(find.text('已复位光线'), findsNothing);
    });

    testWidgets('a plain toast stays 2.4 s', (t) async {
      final app = await pumpToast(t);
      app.showToast('已复制设置');
      await ms(t, 2300);
      expect(app.toast, isNotNull);
      await ms(t, 200);
      expect(app.toast, isNull);
      await ms(t, 300);
    });

    testWidgets('the timer is paused while the user works in the area the action came from, then leaves at least 2 s', (t) async {
      final app = await pumpToast(t);
      app.showToast('已复位光线', actionLabel: '撤销', onAction: () {});
      await ms(t, 6500);
      app.toastHolds.value = 1; // a finger went down on the photo
      await ms(t, 30000);
      expect(app.toast, isNotNull, reason: 'paused for as long as the finger is there');
      app.toastHolds.value = 0;
      await ms(t, 1800);
      expect(app.toast, isNotNull, reason: 'at least 2 s are left to reach the action');
      await ms(t, 500);
      expect(app.toast, isNull);
      await ms(t, 300);
    });

    testWidgets('a ToastPauseRegion counts pointers down in it', (t) async {
      final app = AppState.demo();
      await t.pumpWidget(MaterialApp(
        theme: buildTheme(Brightness.light),
        home: Scaffold(body: Stack(children: [
          ToastPauseRegion(app: app, child: const SizedBox.expand(key: ValueKey('photo'))),
          ToastLayer(app: app, bottom: 40),
        ])),
      ));
      app.showToast('已粘贴设置', actionLabel: '撤销', onAction: () {});
      await ms(t, 1000);
      final g = await t.startGesture(const Offset(200, 200));
      expect(app.toastHolds.value, 1);
      await ms(t, 20000);
      expect(app.toast, isNotNull);
      await g.up();
      expect(app.toastHolds.value, 0);
      await ms(t, 8000);
      expect(app.toast, isNull);
      await ms(t, 300);
    });

    testWidgets('a finger on the toast pauses it too', (t) async {
      final app = await pumpToast(t);
      app.showToast('已复位光线', actionLabel: '撤销', onAction: () {});
      await ms(t, 1000);
      final g = await t.startGesture(t.getCenter(find.text('已复位光线')));
      await ms(t, 20000);
      expect(app.toast, isNotNull);
      await g.up();
      await ms(t, 8100);
      expect(app.toast, isNull);
      await ms(t, 300);
    });

    testWidgets('screen-reader focus on the toast pauses it; the action is its own button node', (t) async {
      final handle = t.ensureSemantics();
      final app = await pumpToast(t);
      app.showToast('已复位光线', actionLabel: '撤销', onAction: () {});
      await ms(t, 1);
      await ms(t, 1000); // the fade-in has run
      final node = t.getSemantics(find.ancestor(of: find.byKey(const ValueKey('toast-action')), matching: find.byType(Semantics)).first);
      expect(node.label, '撤销');
      expect(node.flagsCollection.isButton, isTrue);
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      t.semantics.performAction(find.semantics.byLabel('撤销'), SemanticsAction.didGainAccessibilityFocus);
      await ms(t, 20000);
      expect(app.toast, isNotNull, reason: 'the reader is on the action: no timeout');
      t.semantics.performAction(find.semantics.byLabel('撤销'), SemanticsAction.didLoseAccessibilityFocus);
      await ms(t, 8100);
      expect(app.toast, isNull);
      await ms(t, 300);
      handle.dispose();
    });

    testWidgets('after the toast is gone the top bar undo still reverts the same paste', (t) async {
      final app = await pumpToast(t);
      final ids = app.photos.map((p) => p.id).take(2).toList();
      final (a, b) = (ids[0], ids[1]);
      app.applyEdit(a, (e) => e.copyWith(film: 'kodak_portra_400'));
      final before = app.editOf(b);
      app.copySettings(a);
      app.pasteSettings(b);
      expect(app.editOf(b).sameAs(before), isFalse);
      expect(app.toast?.actionLabel, '撤销');
      await ms(t, 9000);
      expect(app.toast, isNull, reason: 'the toast timed out');
      expect(app.canUndo(b), isTrue, reason: 'the edit history still has the step');
      app.undo(b); // what the top bar's 撤销 calls
      expect(app.editOf(b).sameAs(before), isTrue);
      await ms(t, 300);
    });

    testWidgets('the toast action is tappable, runs the undo and clears the toast', (t) async {
      final app = await pumpToast(t);
      var undone = 0;
      app.showToast('已复位光线', actionLabel: '撤销', onAction: () => undone++);
      await ms(t, 300);
      await t.tap(find.byKey(const ValueKey('toast-action')));
      await run(t, 400);
      expect(undone, 1);
      expect(app.toast, isNull);
    });
  });

  testWidgets('the app re-reads the system seed when it resumes, and only then', (t) async {
    var calls = 0;
    var next = 0xFF2F6656;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('dapple/theme'), (call) async {
      calls++;
      return next;
    });
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('dapple/theme'), null));
    final app = AppState.demo();
    await t.pumpWidget(DappleApp(state: app));
    await t.pump();
    expect(calls, 1, reason: 'once on start');
    await t.pump(const Duration(seconds: 5));
    expect(calls, 1, reason: 'not per frame, not per photo');
    next = 0xFFC8662E;
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump();
    await t.pump();
    expect(calls, 2);
    await t.pump(const Duration(milliseconds: 300)); // MaterialApp fades between themes
    final ctx = t.element(find.byType(Scaffold).first);
    expect(Theme.of(ctx).extension<DC>()!.glaze.action.b, buildGlaze(const Color(0xFFC8662E), dark: false).action.b);
  });
}

class _Glide extends StatefulWidget {
  const _Glide({required this.onReady});
  final void Function(BrushGlide) onReady;
  @override
  State<_Glide> createState() => _GlideState();
}

class _GlideState extends State<_Glide> with SingleTickerProviderStateMixin {
  late final BrushGlide g = BrushGlide(this);
  @override
  void initState() {
    super.initState();
    widget.onReady(g);
  }

  @override
  void dispose() {
    g.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox();
}
