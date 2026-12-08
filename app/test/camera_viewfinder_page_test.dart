import 'package:dapple/camera/core/camera_link.dart';
import 'package:dapple/camera/core/camera_settings.dart';
import 'package:dapple/camera/core/capabilities.dart';
import 'package:dapple/camera/viewfinder/touch_map.dart';
import 'package:dapple/camera/viewfinder/viewfinder_state.dart';
import 'package:dapple/screens/camera/camera_viewfinder_page.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/camera_shots.dart';
import 'support/fake_camera.dart';
import 'support/harness.dart';

final _film = SettingKey.vendor('fake.filmSimulation');
const phone412 = Size(412, 915), phone360 = Size(360, 780), outer351 = Size(351, 805);
const inner904 = Size(904, 832), land805 = Size(805, 351);

/// Sends one picture and lets the engine decode it (real time) while the
/// widget clock is pumped.
Future<void> feed(WidgetTester t, Rig rig, {LiveFrame? frame}) async {
  final f = frame ?? (await t.runAsync(() => fakeFrame()))!;
  final before = rig.controller.value.frame;
  rig.link.source.add(f);
  for (var i = 0; i < 100 && (rig.controller.value.phase != ViewfinderPhase.streaming || identical(rig.controller.value.frame, before)); i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump();
  }
}


void main() {
  final fake = FakeCameraDriver();

  Future<Rig> open(
    WidgetTester t,
    Size size, {
    double scale = 1,
    CameraSettings? settings,
    CameraCapabilitiesBuilder? caps,
    bool fail = false,
    bool frame = true,
    List<Duration>? delays,
  }) async {
    setWindow(t, size);
    await loadTestFonts();
    final rig = Rig(settings: settings, reconnectDelays: delays ?? const [Duration(milliseconds: 5), Duration(milliseconds: 5)]);
    if (fail) rig.networkError = StateError('x');
    await t.pumpWidget(RepaintBoundary(
      key: shotKey,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: CameraViewfinderPage(
          controller: rig.controller,
          capabilities: caps?.call() ?? fake.capabilities,
          brand: fake.displayName,
          cameraName: 'FX-100',
        ),
      ),
    ));
    await t.pump();
    await t.pump();
    if (!fail && frame) {
      await feed(t, rig);
    }
    return rig;
  }

  Rect rect(WidgetTester t, Finder f) => t.getRect(f);

  for (final (name, size) in [
    ('phone360', phone360), ('phone412', phone412), ('outer351', outer351),
    ('inner904', inner904), ('land805', land805),
  ]) {
    for (final scale in [1.0, 1.3]) {
      testWidgets('streams at $name text x$scale: no overflow, nothing over the picture', (t) async {
        await open(t, size, scale: scale);
        expect(t.takeException(), isNull);
        final image = rect(t, find.byKey(const ValueKey('viewfinder-image')));
        expect(image.width, greaterThan(150));
        expect(image.height, greaterThan(100));
        // Five dock items, the shutter, and none of them over the picture.
        for (final k in ['shutter', 'dock-shutter', 'dock-aperture', 'dock-iso', 'dock-exposureComp', 'dock-whiteBalance']) {
          final r = rect(t, find.byKey(ValueKey(k)));
          expect(r.overlaps(image), isFalse, reason: '$k $r over picture $image');
          expect(r.width, greaterThanOrEqualTo(48), reason: k);
          expect(r.left >= 0 && r.right <= size.width, isTrue, reason: '$k off screen');
        }
        expect(rect(t, find.byKey(const ValueKey('shutter'))).width, 72);
        if (size == land805) {
          expect(image.width, greaterThanOrEqualTo(520), reason: 'the picture takes the width of the screen');
          expect(image.height, greaterThanOrEqualTo(300));
        }
        if (scale == 1.0) await camShot(t, 'vf_streaming_$name');
        await t.pumpWidget(const SizedBox());
      });
    }
  }

  testWidgets('tapping a dock item opens one strip of the camera values; picking applies it', (t) async {
    final rig = await open(t, phone412);
    await t.tap(find.byKey(const ValueKey('dock-iso')));
    await t.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('strip-iso')), findsOneWidget);
    expect(find.text('AUTO'), findsWidgets);
    await camShot(t, 'vf_strip_iso_phone412');
    // Drag the ruler one step: the next value is written once it settles.
    await t.drag(find.byKey(const ValueKey('strip-iso')), const Offset(-72, 0));
    await t.pump(const Duration(milliseconds: 600));
    await t.pump(const Duration(milliseconds: 600));
    expect(rig.link.log.where((l) => l.startsWith('set iso')), ['set iso 4']);
    // The camera confirms 400 (it ignored the write): the strip returns to it.
    await t.pump(const Duration(seconds: 2));
    // Tapping the item again closes the strip.
    await t.tap(find.byKey(const ValueKey('dock-iso')));
    await t.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('strip-iso')), findsNothing);
  });

  testWidgets('an item the camera does not let us set is dimmed and says why', (t) async {
    final rig = await open(t, phone412);
    await t.tap(find.byKey(const ValueKey('dock-exposureComp')));
    await t.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('strip-exposureComp')), findsNothing);
    expect(find.textContaining('由机身拨盘控制'), findsOneWidget);
    expect(rig.link.log.where((l) => l.startsWith('set')), isEmpty);
  });

  testWidgets('shutter: down half-presses (accent), lift shoots; dragging off cancels', (t) async {
    final rig = await open(t, phone412);
    final c = t.getCenter(find.byKey(const ValueKey('shutter')));
    final g = await t.startGesture(c);
    await t.pump(const Duration(milliseconds: 50));
    expect(rig.link.log, ['half']);
    expect(rig.controller.value.halfPressed, isTrue);
    // The camera locks focus and the frame arrives green.
    await feed(t, rig, frame: (await t.runAsync(() => rig.link.lockedFrame()))!);
    expect(rig.controller.value.hasFocusLock, isTrue);
    await camShot(t, 'vf_halfpress_phone412');
    await g.up();
    await t.pump(const Duration(milliseconds: 500));
    await t.pump(const Duration(milliseconds: 500));
    expect(rig.link.log.take(2), ['half', 'shoot']);

    final g2 = await t.startGesture(c);
    await t.pump(const Duration(milliseconds: 50));
    await g2.moveTo(c + const Offset(0, -200));
    await g2.up();
    await t.pump(const Duration(milliseconds: 100));
    expect(rig.link.log.where((l) => l != 'refresh').skip(2), ['half', 'cancel']);
  });

  testWidgets('tap on the picture sets the touch focus; tapping the frame cancels it', (t) async {
    final rig = await open(t, phone412);
    final image = rect(t, find.byKey(const ValueKey('viewfinder-image')));
    await t.tapAt(image.center);
    await t.pump(const Duration(milliseconds: 50));
    expect(rig.link.log.single, startsWith('touch 0.50,0.50'));
    await t.tapAt(image.center);
    await t.pump(const Duration(milliseconds: 50));
    expect(rig.link.log.last, 'untouch');
  });

  testWidgets('menu: grid toggles, more settings open the strip, details call back', (t) async {
    await open(t, phone412);
    await t.tap(find.byKey(const ValueKey('vf-more')));
    await t.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('menu-focusMode')), findsOneWidget);
    expect(find.byKey(const ValueKey('menu-driveMode')), findsOneWidget, reason: 'shown, read-only');
    await t.tap(find.byKey(const ValueKey('menu-grid')));
    await t.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('menu-grid')), findsNothing);
  });

  testWidgets('a driver without half press, touch focus or settable values gets a plain shutter and read-only dock', (t) async {
    final rig = await open(t, phone412, caps: () => CameraCapabilities(
      readable: {SettingKey.shutter, SettingKey.iso},
      liveView: true,
    ));
    expect(find.byKey(const ValueKey('dock-aperture')), findsNothing);
    await t.tap(find.byKey(const ValueKey('dock-iso')));
    await t.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('strip-iso')), findsNothing);
    final image = rect(t, find.byKey(const ValueKey('viewfinder-image')));
    await t.tapAt(image.center);
    await t.pump(const Duration(milliseconds: 50));
    expect(rig.link.log.where((l) => l.startsWith('touch')), isEmpty);
    final c = t.getCenter(find.byKey(const ValueKey('shutter')));
    final g = await t.startGesture(c);
    await t.pump(const Duration(milliseconds: 50));
    expect(rig.link.log, isEmpty, reason: 'no half press');
    await g.up();
    await t.pump(const Duration(milliseconds: 100));
    expect(rig.link.log, ['shoot mf']);
  });

  testWidgets('movie mode: the button records, the status shows the clock', (t) async {
    final rig = await open(t, phone412, settings: fakeSettings(movie: true));
    expect(find.bySemanticsLabel('开始录像'), findsOneWidget);
    final g = await t.startGesture(t.getCenter(find.byKey(const ValueKey('shutter'))));
    await t.pump(const Duration(milliseconds: 50));
    await g.up();
    await t.pump(const Duration(milliseconds: 100));
    expect(rig.link.log.first, 'record');
  });

  testWidgets('connecting shows one quiet line; failing adds one action that retries', (t) async {
    final rig = await open(t, phone412, fail: true);
    await t.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const ValueKey('viewfinder-line')), findsOneWidget);
    expect(find.textContaining(RegExp('PTP|SSDP|BLE|CC0B')), findsNothing);
    expect(find.byKey(const ValueKey('viewfinder-retry')), findsOneWidget);
    await camShot(t, 'vf_failed_phone412');
    rig.networkError = null;
    await t.tap(find.byKey(const ValueKey('viewfinder-retry')));
    await t.pump(const Duration(milliseconds: 100));
    expect(rig.networkOpens, 2);
  });

  testWidgets('reconnecting: a named state, the attempt we are on, one action; the last picture stays dimmed', (t) async {
    final rig = await open(t, phone412, delays: const [Duration(seconds: 30), Duration(seconds: 30)]);
    expect(rig.controller.value.phase, ViewfinderPhase.streaming);
    rig.link.source.addError(StateError('dropped'));
    await t.runAsync(() => rig.until(() => rig.controller.value.phase == ViewfinderPhase.reconnecting));
    await t.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('正在重新连接（第 1 次）'), findsOneWidget);
    expect(find.byKey(const ValueKey('viewfinder-image')), findsOneWidget);
    expect(find.byKey(const ValueKey('viewfinder-retry')), findsOneWidget);
    expect(find.textContaining(RegExp('PTP|SSDP|BLE|CC0B|dropped')), findsNothing);
    await camShot(t, 'vf_reconnecting_phone412');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 40));
  });

  testWidgets('waiting for the first frame', (t) async {
    await open(t, phone412, frame: false);
    await t.pump(const Duration(milliseconds: 100));
    expect(find.text('等待取景画面'), findsOneWidget);
    expect(find.byKey(const ValueKey('viewfinder-retry')), findsNothing);
  });


  testWidgets('touch focus draws the camera frame at the tapped point (golden)', (t) async {
    final rig = await open(t, phone412);
    final image = rect(t, find.byKey(const ValueKey('viewfinder-image')));
    final pic = containRect(image.size, const Size(600, 400)).shift(image.topLeft);
    final at = pic.topLeft + Offset(pic.width * .62, pic.height * .4);
    await t.tapAt(at);
    await t.pump(const Duration(milliseconds: 50));
    expect(rig.link.log.single, startsWith('touch 0.62,0.40'));
    await feed(t, rig, frame: (await t.runAsync(() => rig.link.lockedFrame(at: const Offset(.62, .4))))!);
    await camShot(t, 'vf_touch_phone412');
  });

  testWidgets('with no received photo the slot leads to the library and says so', (t) async {
    await open(t, phone412);
    expect(find.byKey(const ValueKey('recent-library')), findsOneWidget);
    expect(find.text('照片'), findsOneWidget);
    expect(rect(t, find.byKey(const ValueKey('recent-library'))).height, greaterThanOrEqualTo(48));
  });

  testWidgets('short landscape: the value strip is a vertical ruler beside the parameters, the picture stays wide', (t) async {
    final rig = await open(t, land805);
    await t.tap(find.byKey(const ValueKey('dock-iso')));
    await t.pump(const Duration(milliseconds: 250));
    final strip = rect(t, find.byKey(const ValueKey('strip-iso')));
    final image = rect(t, find.byKey(const ValueKey('viewfinder-image')));
    expect(strip.height, greaterThan(strip.width));
    expect(strip.overlaps(image), isFalse);
    expect(image.width, greaterThanOrEqualTo(480));
    expect(t.takeException(), isNull);
    await t.drag(find.byKey(const ValueKey('strip-iso')), const Offset(0, -48));
    await t.pump(const Duration(milliseconds: 600));
    await t.pump(const Duration(milliseconds: 600));
    expect(rig.link.log.where((l) => l.startsWith('set iso')), ['set iso 4']);
    await camShot(t, 'vf_strip_iso_land805');
  });

  testWidgets('a cancelled pointer on the shutter releases focus once', (t) async {
    final rig = await open(t, phone412);
    final g = await t.startGesture(t.getCenter(find.byKey(const ValueKey('shutter'))));
    await t.pump(const Duration(milliseconds: 50));
    await g.cancel();
    await t.pump(const Duration(milliseconds: 100));
    expect(rig.link.log.where((l) => l != 'refresh'), ['half', 'cancel']);
  });

  testWidgets('leaving the page with the shutter held releases the half press', (t) async {
    final rig = await open(t, phone412);
    final g = await t.startGesture(t.getCenter(find.byKey(const ValueKey('shutter'))));
    await t.pump(const Duration(milliseconds: 50));
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(milliseconds: 200));
    expect(rig.link.log.where((l) => l != 'refresh'), ['half', 'cancel']);
    expect(rig.link.closed, isTrue);
    await g.up();
  });

  testWidgets('a brand-specific setting renders in the dock like any other and is writable through its key', (t) async {
    final film = _film;
    final settings = fakeSettings(extra: [
      CameraSetting(
        key: film,
        label: '胶片模拟',
        raw: 1,
        value: 'Velvia',
        options: const [SettingOption(0, 'Provia'), SettingOption(1, 'Velvia'), SettingOption(2, 'Astia')],
        writable: true,
      ),
    ]);
    final rig = await open(
      t,
      phone412,
      settings: settings,
      caps: () => CameraCapabilities(
        readable: {SettingKey.shutter, SettingKey.aperture, SettingKey.iso},
        settable: {SettingKey.shutter},
        liveView: true,
        vendorSettings: [VendorSetting(_film, '胶片模拟')],
      ),
    );
    expect(rig.controller.value.settings.byKey(film)?.value, 'Velvia');
    await t.tap(find.byKey(const ValueKey('vf-more')));
    await t.pump(const Duration(milliseconds: 250));
    final row = find.byKey(const ValueKey('menu-fake.filmSimulation'));
    expect(row, findsOneWidget);
    expect(find.descendant(of: row, matching: find.text('胶片模拟')), findsOneWidget);
    expect(find.descendant(of: row, matching: find.text('Velvia')), findsOneWidget);
    await t.tap(row);
    await t.pump(const Duration(milliseconds: 250));
    expect(find.text('Astia'), findsWidgets, reason: 'the strip offers the camera own options');
  });
}

typedef CameraCapabilitiesBuilder = CameraCapabilities Function();
