import 'dart:typed_data';

import 'package:dapple/screens/home/sony_camera_hud.dart';
import 'package:dapple/camera/sony/ptp/sony_frame_metadata.dart';
import 'package:dapple/camera/sony/ptp/sony_properties.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> _le(int n, int width) => [for (var i = 0; i < width; i++) (n >> (8 * i)) & 255];
SonyPropertyDataset _properties(List<(int, int, bool)> values) =>
    SonyPropertyDataset.parse(Uint8List.fromList([
      ..._le(values.length, 8),
      for (final (code, value, enabled) in values) ...[
        ..._le(code, 2), 5, 0, 0, enabled ? 1 : 0,
        ..._le(0, 4), ..._le(value, 4), 0,
      ],
    ]));
Widget _host(Widget child) => MaterialApp(
  theme: buildTheme(Brightness.dark),
  home: Scaffold(body: child),
);
const _info = SonyCameraInfo(mode: 'M', aperture: '2.8', shutter: '1/250', iso: '100', exposureComp: '+0.3', batteryPercent: 75, shotsRemaining: 321);

void main() {
  test('property conversion formats known units and hides unknown enums', () {
    final info = SonyCameraInfo.fromProperties(_properties([
      (20487, 280, true), (53773, (1 << 16) | 250, true),
      (53790, 100, true), (20496, -300, true),
      (53784, 75, true), (53833, 321, true),
      (20494, 9999, true), (20485, 9999, true),
    ]));
    expect(info.aperture, '2.8');
    expect(info.shutter, '1/250');
    expect(info.iso, '100');
    expect(info.exposureComp, '-0.3');
    expect(info.batteryPercent, 75);
    expect(info.shotsRemaining, 321);
    expect(info.mode, isNull);
    expect(info.wb, isNull);
  });
  test('missing disabled sentinel and ambiguous slot values stay null', () {
    final empty = SonyCameraInfo.fromProperties(_properties([]));
    expect(empty.iso, isNull);
    expect(empty.focusState, isNull);
    final info = SonyCameraInfo.fromProperties(_properties([
      (20487, 280, false), (53790, -1, true), (53784, 255, true),
      (53833, 10, true), (53847, 20, true),
    ]));
    expect(info.aperture, isNull);
    expect(info.iso, isNull);
    expect(info.batteryPercent, isNull);
    expect(info.shotsRemaining, isNull);
  });
  testWidgets('info bar shows populated fields', (tester) async {
    await tester.pumpWidget(_host(const SonyHudInfoBar(info: _info)));
    for (final value in ['光圈 2.8', '快门 1/250', 'ISO 100', 'EV +0.3', '模式 M', '电量 75%', '剩余 321 张']) {
      expect(find.text(value), findsOneWidget);
    }
  });
  testWidgets('empty info takes no space', (tester) async {
    await tester.pumpWidget(_host(const SonyHudInfoBar(info: SonyCameraInfo())));
    expect(find.byType(Text), findsNothing);
    expect(tester.getSize(find.byType(SonyHudInfoBar)), Size.zero);
  });
  testWidgets('small screen and large text keep two rows without overflow', (tester) async {
    tester.view.physicalSize = const Size(240, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(_host(MediaQuery(
      data: const MediaQueryData(textScaler: TextScaler.linear(2)),
      child: const SonyHudInfoBar(info: _info),
    )));
    expect(tester.takeException(), isNull);
    final scroll = find.byType(SingleChildScrollView);
    expect(scroll, findsNWidgets(2));
    await tester.drag(scroll.last, const Offset(-1000, 0));
    await tester.pumpAndSettle();
    expect(find.text('剩余 321 张').hitTestable(), findsOneWidget);
  });
  const rect = SonyFrameRect(x: 500, y: 500, w: 400, h: 200, xDenominator: 1000, yDenominator: 1000);
  test('center and denominator coordinates scale into contained image', () {
    expect(mapSonyFrameRect(rect, imageSize: const Size(1000, 500), canvasSize: const Size(400, 400)), const Rect.fromLTRB(120, 180, 280, 220));
    expect(mapSonyFrameRect(rect, imageSize: const Size(1000, 500), canvasSize: const Size(200, 100)), const Rect.fromLTRB(60, 40, 140, 60));
  });
  test('rect clamps to image bounds including letterbox offset', () {
    const out = SonyFrameRect(x: 0, y: 100, w: 100, h: 100, xDenominator: 100, yDenominator: 100);
    expect(mapSonyFrameRect(out, imageSize: const Size(200, 100), canvasSize: const Size(200, 200)), const Rect.fromLTRB(0, 100, 100, 150));
    expect(mapSonyFrameRect(rect, imageSize: Size.zero, canvasSize: const Size(200, 100)), Rect.zero);
    const invalid = SonyFrameRect(x: 0, y: 0, w: 1, h: 1, xDenominator: 0, yDenominator: 1);
    expect(mapSonyFrameRect(invalid, imageSize: const Size(200, 100), canvasSize: const Size(200, 100)), Rect.zero);
  });
  test('independent denominators and entirely outside rectangles are safe', () {
    const separate = SonyFrameRect(x: 100, y: 200, w: 100, h: 200, xDenominator: 200, yDenominator: 400);
    expect(mapSonyFrameRect(separate, imageSize: const Size(100, 200), canvasSize: const Size(400, 200)), const Rect.fromLTRB(175, 50, 225, 150));
    const outside = SonyFrameRect(x: 300, y: 100, w: 10, h: 10, xDenominator: 100, yDenominator: 100);
    final mapped = mapSonyFrameRect(outside, imageSize: const Size(100, 100), canvasSize: const Size(100, 100));
    expect(mapped.isEmpty, isTrue);
    expect(mapped.right, 100);
    expect(mapSonyFrameRect(rect, imageSize: const Size(double.infinity, 100), canvasSize: const Size(100, 100)), Rect.zero);
  });
  testWidgets('controls press release cancel shutter and touch callbacks', (tester) async {
    final events = <String>[];
    await tester.pumpWidget(_host(SonyHudControls(
      onFocusDown: () => events.add('down'), onFocusUp: () => events.add('up'),
      onShutter: () => events.add('shutter'), onTouchFocus: () => events.add('touch'),
    )));
    final gesture = await tester.startGesture(tester.getCenter(find.text('半按对焦')));
    expect(events, ['down']);
    await gesture.up();
    expect(events, ['down', 'up']);
    final cancelled = await tester.startGesture(tester.getCenter(find.text('半按对焦')));
    await cancelled.cancel();
    await tester.tap(find.text('快门'));
    await tester.tap(find.text('触摸对焦'));
    expect(events, ['down', 'up', 'down', 'up', 'shutter', 'touch']);
  });
  for (final busy in [false, true]) {
    testWidgets('controls block input when ${busy ? 'busy' : 'disabled'}', (tester) async {
      var calls = 0;
      await tester.pumpWidget(_host(SonyHudControls(
        disabled: !busy, busy: busy, onFocusDown: () => calls++,
        onFocusUp: () => calls++, onShutter: () => calls++, onTouchFocus: () => calls++,
      )));
      for (final text in ['半按对焦', busy ? '处理中' : '快门', '触摸对焦']) {
        await tester.tap(find.text(text));
      }
      expect(calls, 0);
    });
  }
  testWidgets('disabling a held focus releases the original callback once', (tester) async {
    var releases = 0;
    Widget controls(bool busy) => _host(SonyHudControls(
      busy: busy, onFocusDown: () {}, onFocusUp: () => releases++, onShutter: () {},
    ));
    await tester.pumpWidget(controls(false));
    final gesture = await tester.startGesture(tester.getCenter(find.text('半按对焦')));
    await tester.pumpWidget(controls(true));
    expect(releases, 1);
    await gesture.up();
    expect(releases, 1);
  });
  testWidgets('overlay paints frames and calibrated level without exceptions', (tester) async {
    final metadata = SonyFrameMetadata(
      header: const SonyFrameHeader(coordinateType: 1, version: 1),
      afLockStatus: 0,
      afFrames: const [SonyAfFrame(type: 1, status: 2, priority: 0, rect: rect)],
      faceFrames: const [SonyFaceFrame(rect: rect, priority: 0, type: 1, status: 1, selectionStatus: 0)],
      trackingFrames: const [SonyTrackingFrame(rect: rect, type: 1, status: 1, priority: 0)],
      level: const SonyLevel(status: 2, errorInformation: 0, xAxisDegree: 0, yAxisDegree: 0, zAxisDegree: 0),
      eFramingFrames: const [],
    );
    var classifications = 0;
    var calibrations = 0;
    final painter = SonyHudOverlay(
      metadata: metadata, imageSize: const Size(1000, 500),
      isAfFocused: (frame) { classifications++; return frame.status == 2; },
      resolveLevel: (level) { calibrations++; return (pitch: 0.0, roll: 0.0); },
    );
    await tester.pumpWidget(_host(CustomPaint(size: const Size(400, 400), painter: painter)));
    expect(tester.takeException(), isNull);
    expect(classifications, greaterThan(0));
    expect(calibrations, greaterThan(0));
    expect(painter.shouldRepaint(painter), isFalse);
    expect(SonyHudOverlay(metadata: metadata, imageSize: const Size(500, 500)).shouldRepaint(painter), isTrue);
  });
  testWidgets('unmount releases held focus and optional touch entry is hidden', (tester) async {
    var releases = 0;
    await tester.pumpWidget(_host(SonyHudControls(
      onFocusDown: () {}, onFocusUp: () => releases++, onShutter: () {},
    )));
    expect(find.text('触摸对焦'), findsNothing);
    final gesture = await tester.startGesture(tester.getCenter(find.text('半按对焦')));
    await tester.pumpWidget(_host(const SizedBox()));
    expect(releases, 1);
    await gesture.up();
    expect(releases, 1);
  });
}


