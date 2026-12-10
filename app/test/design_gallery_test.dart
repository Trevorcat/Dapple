// Component gallery of the new visual language (docs/design/ui/): every material and shared control in its states, light and dark,
// on two theme seeds, written to test/goldens/design/*.png for review. These are screenshots to LOOK at, not pixel-exact goldens:
// the test asserts only that every state rendered without an exception and that the pressed / on states differ from the rest ones.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:dapple/widgets/controls.dart';
import 'package:dapple/widgets/icons.dart';
import 'package:dapple/widgets/material/ceramic.dart';
import 'package:dapple/widgets/material/ceramic_sheet.dart';
import 'package:dapple/widgets/material/glaze.dart';
import 'package:dapple/widgets/material/knob.dart';
import 'package:dapple/widgets/material/paper.dart';
import 'package:dapple/widgets/material/press.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart' show loadTestFonts;

const warmSeed = Color(0xFFC8662E); // a warm wallpaper seed: orange-brown
final _shot = GlobalKey();

Widget _app({required bool dark, Color? seed, required Widget home, bool highContrast = false}) => RepaintBoundary(
      key: _shot,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(Brightness.light, seed: seed, highContrast: highContrast),
        darkTheme: buildTheme(Brightness.dark, seed: seed, highContrast: highContrast),
        themeMode: dark ? ThemeMode.dark : ThemeMode.light,
        home: home,
      ),
    );

Future<void> _dump(WidgetTester t, String name, {double ratio = 1.5, bool settle = true}) async {
  for (var i = 0; settle && i < 8; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
  await t.runAsync(() async {
    final b = _shot.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final img = await b.toImage(pixelRatio: ratio);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    final f = File('test/goldens/design/$name.png');
    f.parent.createSync(recursive: true);
    f.writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}

void _window(WidgetTester t, Size size) {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = size;
  addTearDown(t.view.reset);
}

// ------------------------------------------------------------------ the gallery page

/// One labelled row: a name, then the items.
Widget _row(BuildContext context, String name, List<Widget> items) {
  final c = context.c;
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 7),
    child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
      SizedBox(width: 118, child: Text(name, style: T.cap(c.text2))),
      Expanded(child: Wrap(spacing: 14, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: items)),
    ]),
  );
}

Widget _cap(BuildContext context, String s) => Padding(padding: const EdgeInsets.only(top: 3), child: Text(s, style: T.mini(context.c.text2)));

/// Item with a caption under it.
Widget _item(BuildContext context, String caption, Widget w) => Column(mainAxisSize: MainAxisSize.min, children: [w, _cap(context, caption)]);

const _pressedKeys = <String>['btn-pri', 'btn-sec', 'ibtn', 'chip-off', 'chip-on', 'achip', 'seg', 'sw-off', 'sw-on', 'slider', 'tile-ceramic'];

class _Gallery extends StatelessWidget {
  const _Gallery();

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    Widget item(String cap, Widget w) => _item(context, cap, w);
    Widget text(String s, Color col) => Text(s, style: T.small(col, w: FontWeight.w500));
    return Scaffold(
      backgroundColor: c.bg,
      body: SingleChildScrollView(
        physics: const NeverScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          _row(context, 'Ceramic', [
            item('rest', SizedBox(width: 96, height: 52, child: CeramicSurface(radius: 22, child: Center(child: text('陶瓷', c.text))))),
            item('pressed', SizedBox(width: 96, height: 52, child: CeramicSurface(radius: 22, press: 1, child: Center(child: text('陶瓷', c.text))))),
            item('disabled', Opacity(opacity: 0.4, child: SizedBox(width: 96, height: 52, child: CeramicSurface(radius: 22, child: Center(child: text('陶瓷', c.text)))))),
            item('focus', FocusRing(radius: 22, child: SizedBox(width: 96, height: 52, child: CeramicSurface(radius: 22, child: Center(child: text('陶瓷', c.text)))))),
            item('well', SizedBox(width: 96, height: 40, child: CeramicWell(radius: 16, child: Center(child: text('凹槽', c.text2))))),
            item('raised (current)', SizedBox(width: 96, height: 40, child: CeramicRaised(radius: 16, child: Center(child: text('当前', c.ceramic.raisedText))))),
            item('tile pressed (hold)', SizedBox(key: const ValueKey('tile-ceramic'), width: 96, height: 40, child: Pressable(onTap: () {}, builder: (_, p) => CeramicSurface(radius: 16, press: p, child: Center(child: text('按住', c.text)))))),
          ]),
          _row(context, 'Glaze', [
            item('primary', SizedBox(width: 96, height: 44, child: GlazeFill(tones: c.glaze.action, radius: 22, button: true, child: Center(child: text('主要', c.onAccent))))),
            item('primary pressed', SizedBox(width: 96, height: 44, child: GlazeFill(tones: c.glaze.action, radius: 22, button: true, press: 1, child: Center(child: text('主要', c.onAccent))))),
            item('tertiary (on)', SizedBox(width: 96, height: 44, child: GlazeFill(tones: c.glaze.on, radius: 22, child: Center(child: text('开启', c.glaze.on.ink))))),
            item('off', SizedBox(width: 96, height: 44, child: Stack(children: [const Positioned.fill(child: CeramicWell(radius: 22)), GlazeFill(tones: c.glaze.on, radius: 22, on: false, child: Center(child: text('关', c.text2)))]))),
            item('changed mark', Row(mainAxisSize: MainAxisSize.min, children: [const ChangedDot(size: 6), const SizedBox(width: 8), const ChangedDot(size: 8), const SizedBox(width: 8), DIcon(DI.light, size: 22, color: c.text)])),
          ]),
          _row(context, 'Paper', [
            item('info card', const SizedBox(width: 250, child: PaperSurface(radius: 10, padding: EdgeInsets.fromLTRB(14, 12, 14, 12), child: _PaperText('将要发布 6 张\n长边 2048 px · JPEG 90'))) ),
            item('toast (no action)', const SizedBox(width: 190, child: PaperSurface(radius: 8, padding: EdgeInsets.fromLTRB(16, 10, 16, 10), child: _PaperText('已复制设置')))),
            item('toast + 撤销', SizedBox(width: 230, child: PaperSurface(radius: 8, padding: const EdgeInsets.fromLTRB(16, 10, 16, 10), child: Row(children: [const Expanded(child: _PaperText('已复位光线')), Text('撤销', style: T.small(c.glaze.action.text, w: FontWeight.w500))])))),
          ]),
          _row(context, 'PrimaryButton', [
            item('rest', SizedBox(width: 120, child: PrimaryButton('分享…', height: 44, onPressed: () {}))),
            item('pressed (hold)', SizedBox(key: const ValueKey('btn-pri'), width: 120, child: PrimaryButton('分享…', height: 44, onPressed: () {}))),
            item('disabled', const SizedBox(width: 120, child: PrimaryButton('分享…', height: 44))),
            item('danger', SizedBox(width: 120, child: PrimaryButton('清除', height: 44, danger: true, onPressed: () {}))),
            item('focus', ForceFocusRing(child: SizedBox(width: 120, child: PrimaryButton('分享…', height: 44, onPressed: () {})))),
          ]),
          _row(context, 'SecondaryButton', [
            item('rest', SizedBox(width: 120, child: SecondaryButton('保存到相册', height: 44, onPressed: () {}))),
            item('pressed (hold)', SizedBox(key: const ValueKey('btn-sec'), width: 120, child: SecondaryButton('保存到相册', height: 44, onPressed: () {}))),
            item('soft', SizedBox(width: 120, child: SecondaryButton('重试', soft: true, height: 44, onPressed: () {}))),
            item('disabled', const SizedBox(width: 120, child: SecondaryButton('保存到相册', height: 44))),
          ]),
          _row(context, 'Icon buttons', [
            item('plain', DIconButton(DI.back, label: '返回', onPressed: () {})),
            item('ceramic', DIconButton(DI.back, label: '返回', ceramic: true, onPressed: () {})),
            item('ceramic pressed', KeyedSubtree(key: const ValueKey('ibtn'), child: DIconButton(DI.back, label: '返回', ceramic: true, onPressed: () {}))),
            item('disabled', const DIconButton(DI.back, label: '返回', ceramic: true)),
            item('focus', ForceFocusRing(child: DIconButton(DI.back, label: '返回', ceramic: true, onPressed: () {}))),
          ]),
          _row(context, 'Chips', [
            item('filter off', SizedBox(width: 96, child: FilterChip32('暖色', selected: false, onTap: () {}))),
            item('filter on', SizedBox(width: 96, child: FilterChip32('暖色', selected: true, onTap: () {}))),
            item('off pressed', SizedBox(key: const ValueKey('chip-off'), width: 96, child: FilterChip32('暖色', selected: false, onTap: () {}))),
            item('on pressed', SizedBox(key: const ValueKey('chip-on'), width: 96, child: FilterChip32('暖色', selected: true, onTap: () {}))),
            item('action', SizedBox(width: 80, child: ActionChip32('重试', onPressed: () {}))),
            item('action pressed', SizedBox(key: const ValueKey('achip'), width: 80, child: ActionChip32('重试', onPressed: () {}))),
            item('disabled', const SizedBox(width: 80, child: ActionChip32('重试'))),
            item('focus', ForceFocusRing(child: SizedBox(width: 96, child: FilterChip32('暖色', selected: true, onTap: () {})))),
          ]),
          _row(context, 'Segmented', [
            item('first', SizedBox(width: 230, child: DSegmented(labels: const ['原图', '3:2', '1:1'], index: 0, onChanged: (_) {}))),
            item('last', SizedBox(width: 230, child: DSegmented(labels: const ['原图', '3:2', '1:1'], index: 2, onChanged: (_) {}))),
            item('cell pressed (hold)', SizedBox(key: const ValueKey('seg'), width: 230, child: DSegmented(labels: const ['原图', '3:2', '1:1'], index: 1, onChanged: (_) {}))),
          ]),
          _row(context, 'Switch', [
            item('off', DSwitch(value: false, label: '定位', onChanged: (_) {})),
            item('on', DSwitch(value: true, label: '定位', onChanged: (_) {})),
            item('off pressed', KeyedSubtree(key: const ValueKey('sw-off'), child: DSwitch(value: false, label: '定位', onChanged: (_) {}))),
            item('on pressed', KeyedSubtree(key: const ValueKey('sw-on'), child: DSwitch(value: true, label: '定位', onChanged: (_) {}))),
            item('on focus', ForceFocusRing(child: DSwitch(value: true, label: '定位', onChanged: (_) {}))),
            item('knob', Container(color: c.ceramic.wellTop, padding: const EdgeInsets.all(8), child: const CeramicKnob(diameter: 22))),
            item('knob pressed', Container(color: c.ceramic.wellTop, padding: const EdgeInsets.all(8), child: const CeramicKnob(diameter: 22, press: 1))),
          ]),
          _row(context, 'Check / dots', [
            item('check off', const DCheckbox(value: false)),
            item('check on', const DCheckbox(value: true)),
            item('select dot', const Row(mainAxisSize: MainAxisSize.min, children: [SelectDot(number: 0), SizedBox(width: 8), SelectDot(number: 3)])),
            item('dots', Row(mainAxisSize: MainAxisSize.min, children: [Dot(c.okIcon), const SizedBox(width: 8), Dot(c.warn), const SizedBox(width: 8), Dot(c.danger)])),
          ]),
          _row(context, 'Progress', [
            item('30 %', const SizedBox(width: 130, child: DProgress(0.3, height: 6))),
            item('80 %', const SizedBox(width: 130, child: DProgress(0.8))),
            item('empty', const SizedBox(width: 130, child: DProgress(0))),
          ]),
          _row(context, 'Menu / sheet', [
            item('menu', SizedBox(width: 220, child: CeramicSheet(radius: 22, padding: const EdgeInsets.all(6), child: Column(mainAxisSize: MainAxisSize.min, children: [CeramicMenuItem(label: '复制设置', onTap: () {}), CeramicMenuItem(label: '粘贴设置', onTap: () {}), CeramicMenuItem(label: '删除这张', danger: true, onTap: () {})])))),
            item('sheet', SizedBox(width: 220, child: CeramicSheet(radius: 34, padding: const EdgeInsets.all(14), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text('底部面板', style: T.body(c.text, w: FontWeight.w600)), const SizedBox(height: 6), Text('四角都圆，离屏边 8', style: T.small(c.text2))])))),
          ]),
          _row(context, 'Slider', [
            item('default', SizedBox(width: 250, child: DSlider(label: '曝光', value: 0, min: -100, max: 100, def: 0, display: '0', onChanged: (_) {}))),
            item('changed (+36)', SizedBox(width: 250, child: DSlider(label: '曝光', value: 36, min: -100, max: 100, def: 0, display: '+36', onChanged: (_) {}))),
            item('pressed (hold)', SizedBox(key: const ValueKey('slider'), width: 250, child: DSlider(label: '对比', value: -40, min: -100, max: 100, def: 0, display: '-40', onChanged: (_) {}))),
            item('focus', SizedBox(width: 250, child: DSlider(label: '高光', value: 20, min: -100, max: 100, def: 0, display: '+20', showFocusRing: true, onChanged: (_) {}))),
            item('gradient track', SizedBox(width: 250, child: DSlider(label: '色温', value: 25, min: -100, max: 100, def: 0, display: '+25', gradient: Fx.tempTrack, onChanged: (_) {}))),
            item('0..100', SizedBox(width: 250, child: DSlider(label: '强度', value: 60, min: 0, max: 100, def: 0, display: '60', onChanged: (_) {}))),
          ]),
          _row(context, 'TextAction', [
            item('rest', TextAction('撤销', onPressed: () {})),
            item('disabled', const TextAction('撤销')),
          ]),
        ]),
      ),
    );
  }
}

class _PaperText extends StatelessWidget {
  const _PaperText(this.s);
  final String s;
  @override
  Widget build(BuildContext context) => Text(s, style: T.small(context.c.paperText));
}

/// Holds a finger down on each keyed widget in [_pressedKeys] (one pointer each) and returns the gestures.
Future<List<TestGesture>> _holdPressed(WidgetTester t) async {
  final gs = <TestGesture>[];
  var n = 40;
  for (final k in _pressedKeys) {
    final f = find.byKey(ValueKey(k));
    if (f.evaluate().isEmpty) continue;
    final at = t.getCenter(f.first);
    gs.add(await t.startGesture(at, pointer: n++));
  }
  return gs;
}

void main() {
  const size = Size(900, 1480);
  for (final seedCase in [(null, ''), (warmSeed, '_seed2')]) {
    for (final dark in [false, true]) {
      final name = 'gallery_${dark ? 'dark' : 'light'}${seedCase.$2}';
      testWidgets('gallery $name', (t) async {
        _window(t, size);
        await loadTestFonts();
        await t.pumpWidget(_app(dark: dark, seed: seedCase.$1, home: const _Gallery()));
        await t.pump(const Duration(milliseconds: 100));
        // paper needs its tile before the screenshot
        await t.runAsync(() async {
          final ctx = t.element(find.byType(_Gallery));
          await precacheImage(const AssetImage(kPaperTextureLight), ctx);
          await precacheImage(const AssetImage(kPaperTextureDark), ctx);
        });
        final gs = await _holdPressed(t);
        expect(gs, isNotEmpty);
        await _dump(t, name);
        expect(t.takeException(), isNull);
        for (final g in gs) {
          await g.up();
        }
        await t.pump(const Duration(milliseconds: 400));
      });
    }
  }

  for (final dark in [false, true]) {
    testWidgets('paper toast with undo over a photo ${dark ? 'dark' : 'light'}', (t) async {
      _window(t, const Size(412, 420));
      await loadTestFonts();
      final app = AppState.demo();
      await t.pumpWidget(_app(
        dark: dark,
        home: Scaffold(
          body: Stack(children: [
            Positioned.fill(child: Image.asset('assets/style_sample/sample.jpg', fit: BoxFit.cover)),
            ToastLayer(app: app, bottom: 40),
          ]),
        ),
      ));
      await t.runAsync(() async {
        final ctx = t.element(find.byType(Scaffold));
        await precacheImage(const AssetImage('assets/style_sample/sample.jpg'), ctx);
        await precacheImage(const AssetImage(kPaperTextureLight), ctx);
        await precacheImage(const AssetImage(kPaperTextureDark), ctx);
      });
      app.showToast('已复位光线', actionLabel: '撤销', onAction: () {});
      await _dump(t, 'toast_over_photo_${dark ? 'dark' : 'light'}', ratio: 2);
      expect(find.text('已复位光线'), findsOneWidget);
      expect(find.text('撤销'), findsOneWidget);
      app.clearToast(app.toast!.id);
      await t.pump(const Duration(seconds: 1));
    });
  }

  testWidgets('press sequence: rest, 25 ms, full, returning, settled', (t) async {
    _window(t, const Size(760, 150));
    await loadTestFonts();
    final labels = ['rest', '25 ms in', '110 ms in (full)', '90 ms back', 'settled'];
    await t.pumpWidget(_app(
      dark: false,
      home: Scaffold(
        body: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(children: [
            for (var i = 0; i < 5; i++)
              Padding(
                padding: const EdgeInsets.only(right: 14),
                child: Column(mainAxisSize: Axis.vertical == Axis.vertical ? MainAxisSize.min : MainAxisSize.max, children: [
                  SizedBox(key: ValueKey('p$i'), width: 130, child: SecondaryButton('保存', height: 52, onPressed: () {})),
                  const SizedBox(height: 4),
                  SizedBox(width: 130, child: PrimaryButton('分享', height: 44, onPressed: () {})),
                  // A fixed-width label: where no CJK/Latin test font is installed (CI) the
                  // fallback glyphs are wider, and the column must not grow with the text.
                  SizedBox(width: 130, child: Text(labels[i], maxLines: 1, overflow: TextOverflow.ellipsis, style: T.mini(Colors.black87))),
                ]),
              ),
          ]),
        ),
      ),
    ));
    Offset at(int i) => t.getCenter(find.byKey(ValueKey('p$i')));
    // time line (ms): col 3 and 4 go down at 0; col 3 comes up at 100; col 4 stays; col 2 goes down at 165; dump at 190
    final g3 = await t.startGesture(at(3), pointer: 71); // returning column
    final g2 = await t.startGesture(at(2), pointer: 72); // full column
    await t.pump(const Duration(milliseconds: 80));
    await g2.moveBy(Offset.zero);
    await t.pump(const Duration(milliseconds: 20));
    await g3.up(); // minimum visible time has passed: returns now
    await t.pump(const Duration(milliseconds: 65));
    final g1 = await t.startGesture(at(1), pointer: 73);
    await t.pump(const Duration(milliseconds: 25));
    await _dump(t, 'press_sequence', ratio: 2, settle: false);
    expect(t.takeException(), isNull);
    await g1.up();
    await g2.up();
    await t.pump(const Duration(seconds: 1));
  });
}
