// Evidence dumps of the renovated publish and settings pages (step D): the same scenes before and after. Run with
//   flutter test test/rest_v3_dumps_test.dart --dart-define=DUMP_TAG=after
// and the PNGs land in test/goldens/rest_v3/<tag>_<window>_<mode>_<state>.png. Without the define nothing is written (the test only
// checks that every scene builds without an exception). The camera pages' dumps come from the camera tests (test/goldens/camera/).
// The scenes use only APIs that existed before the renovation so the same file runs on the old code.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dapple/models.dart';
import 'package:dapple/screens/library/ftp_password_dialog.dart';
import 'package:dapple/screens/library/settings_page.dart';
import 'package:dapple/screens/publish/publish_page.dart';
import 'package:dapple/services/share_service.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:dapple/widgets/d_slider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

const _tag = String.fromEnvironment('DUMP_TAG');

class Win {
  const Win(this.name, this.size);
  final String name;
  final Size size;
}

const phone360 = Win('phone360', Size(360, 780));
const outer351 = Win('outer351', Size(351, 805));
const inner904 = Win('inner904', Size(904, 832));
const land805 = Win('land805', Size(805, 351));

class _Share implements ShareService {
  @override
  Future<bool> shareFiles(List<String> paths) async => true;
  @override
  Future<bool> openApp(String package) async => true;
}

/// Export throws for the second of the first three photos, every time.
class _FailApp extends AppState {
  _FailApp() : super.demo();
  @override
  Future<String> exportJpeg(Photo ph, {int? longEdge, String? cropOverride, bool hdr = false, bool? stripLocation, bool wideGamut = false}) async {
    final first = editable.where((p) => p.status == PhotoStatus.done).take(3).toList();
    if (first.length > 1 && first[1].id == ph.id) throw Exception('No space left on device');
    return '/demo/${ph.id}.jpg';
  }
}

void _window(WidgetTester t, Win w, double text) {
  const dpr = 3.0;
  t.view.devicePixelRatio = dpr;
  t.view.physicalSize = w.size * dpr;
  t.view.padding = const FakeViewPadding(top: 32 * dpr, bottom: 20 * dpr);
  t.view.viewPadding = const FakeViewPadding(top: 32 * dpr, bottom: 20 * dpr);
  t.platformDispatcher.textScaleFactorTestValue = text;
  addTearDown(() {
    t.view.reset();
    t.platformDispatcher.clearTextScaleFactorTestValue();
  });
}

Future<void> shot(WidgetTester t, String name) async {
  await t.pump(const Duration(milliseconds: 300));
  expect(t.takeException(), isNull, reason: name);
  if (_tag.isEmpty) return;
  await t.runAsync(() async {
    final b = shotKey.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final img = await b.toImage(pixelRatio: 1.5);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    File('test/goldens/rest_v3/${_tag}_$name.png')
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}

Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 120));
  }
}

String _m(bool dark) => dark ? 'dark' : 'light';

Future<void> hostApp(WidgetTester t, Widget home, bool dark) async {
  await loadTestFonts();
  await t.pumpWidget(RepaintBoundary(
    key: shotKey,
    child: MaterialApp(debugShowCheckedModeBanner: false, theme: buildTheme(dark ? Brightness.dark : Brightness.light), home: home),
  ));
  await t.pump(const Duration(milliseconds: 200));
}

class _Host extends StatelessWidget {
  const _Host(this.onOpen);
  final void Function(BuildContext) onOpen;
  @override
  Widget build(BuildContext context) => Scaffold(
        body: Center(child: Builder(builder: (ctx) => TextButton(key: const ValueKey('host-open'), onPressed: () => onOpen(ctx), child: const Text('open')))),
      );
}

Future<AppState> openPublishScene(WidgetTester t, Win w, {bool dark = false, double text = 1, AppState? app, int n = 3}) async {
  ShareService.instance = _Share();
  _window(t, w, text);
  final a = app ?? AppState.demo();
  final ids = a.editable.where((p) => p.status == PhotoStatus.done).take(n).map((e) => e.id).toList();
  await hostApp(t, _Host((ctx) => openPublish(ctx, a, ids)), dark);
  await t.tap(find.byKey(const ValueKey('host-open')));
  await settle(t);
  expect(t.takeException(), isNull);
  return a;
}

void main() {
  for (final w in [phone360, outer351, inner904, land805]) {
    for (final dark in [false, true]) {
      if (dark && w != phone360) continue;
      final m = _m(dark);
      testWidgets('publish default ${w.name} $m', (t) async {
        await openPublishScene(t, w, dark: dark);
        await shot(t, '${w.name}_${m}_publish_default');
      });
    }
  }

  for (final w in [phone360, inner904]) {
    final m = _m(false);
    testWidgets('publish partial failure ${w.name}', (t) async {
      await openPublishScene(t, w, app: _FailApp());
      await t.tap(find.byKey(const ValueKey('publish-share')));
      await settle(t);
      await t.tap(find.byKey(const ValueKey('handoff-system')));
      await settle(t);
      await shot(t, '${w.name}_${m}_publish_failed');
      await t.pump(const Duration(seconds: 10));
    });
  }

  testWidgets('publish partial failure phone360 dark', (t) async {
    await openPublishScene(t, phone360, dark: true, app: _FailApp());
    await t.tap(find.byKey(const ValueKey('publish-share')));
    await settle(t);
    await t.tap(find.byKey(const ValueKey('handoff-system')));
    await settle(t);
    await shot(t, 'phone360_dark_publish_failed');
    await t.pump(const Duration(seconds: 10));
  });

  testWidgets('publish hand-off sheet phone360 light', (t) async {
    await openPublishScene(t, phone360);
    await t.tap(find.byKey(const ValueKey('publish-share')));
    await settle(t);
    await shot(t, 'phone360_light_publish_handoff');
  });

  for (final dark in [false, true]) {
    testWidgets('publish done phone360 ${_m(dark)}', (t) async {
      await openPublishScene(t, phone360, dark: dark);
      await t.tap(find.byKey(const ValueKey('publish-share')));
      await settle(t);
      await t.tap(find.byKey(const ValueKey('handoff-system')));
      await settle(t);
      await shot(t, 'phone360_${_m(dark)}_publish_done');
    });
  }

  testWidgets('publish default 200 % text phone360', (t) async {
    await openPublishScene(t, phone360, text: 2);
    await shot(t, 'phone360_light_publish_text200');
  });

  for (final w in [phone360, outer351, inner904]) {
    for (final dark in [false, true]) {
      if (dark && w != phone360) continue;
      final m = _m(dark);
      testWidgets('settings top ${w.name} $m', (t) async {
        _window(t, w, 1);
        final app = AppState.demo();
        await hostApp(t, Scaffold(body: SettingsPage(app: app, wide: w.size.width >= 600)), dark);
        await settle(t);
        await shot(t, '${w.name}_${m}_settings_top');
      });
    }
  }

  testWidgets('settings 默认明暗强度 change with undo toast phone360', (t) async {
    _window(t, phone360, 1);
    final app = AppState.demo();
    await hostApp(t, Scaffold(body: SettingsPage(app: app, wide: false)), false);
    await settle(t);
    await t.scrollUntilVisible(find.byKey(const ValueKey('tone-slider')), 200, scrollable: find.byType(Scrollable).first);
    final sl = t.widget<DSlider>(find.byType(DSlider));
    sl.onChanged(sl.value + 15);
    sl.onChangeEnd?.call(sl.value + 15);
    await t.pump(const Duration(milliseconds: 100));
    await t.ensureVisible(find.byKey(const ValueKey('tone-slider')));
    await t.pump(const Duration(milliseconds: 1200));
    await shot(t, 'phone360_light_settings_tone_undo');
  });

  testWidgets('settings 200 % text phone360', (t) async {
    _window(t, phone360, 2);
    final app = AppState.demo();
    await hostApp(t, Scaffold(body: SettingsPage(app: app, wide: false)), false);
    await settle(t);
    await shot(t, 'phone360_light_settings_text200');
  });

  for (final dark in [false, true]) {
    testWidgets('ftp password dialog phone360 ${_m(dark)}', (t) async {
      _window(t, phone360, 1);
      final app = AppState.demo();
      await hostApp(t, _Host((ctx) => editFtpPassword(ctx, app)), dark);
      await t.tap(find.byKey(const ValueKey('host-open')));
      await settle(t);
      await shot(t, 'phone360_${_m(dark)}_ftp_password');
    });
  }
}
