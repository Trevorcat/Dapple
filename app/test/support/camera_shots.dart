import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'harness.dart';

/// Pins the window to [size] logical pixels (dpr 2) with [top]/[bottom] insets.
void setWindow(WidgetTester t, Size size, {double top = 28, double bottom = 20}) {
  t.view.devicePixelRatio = 2;
  t.view.physicalSize = size * 2;
  t.view.padding = FakeViewPadding(top: top * 2, bottom: bottom * 2);
  t.view.viewPadding = FakeViewPadding(top: top * 2, bottom: bottom * 2);
  addTearDown(t.view.reset);
}

/// Writes test/goldens/camera/[name].png of the [shotKey] boundary.
Future<void> camShot(WidgetTester t, String name) async {
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
  await t.runAsync(() async {
    final b = shotKey.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final img = await b.toImage(pixelRatio: 1.5);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    final f = File('test/goldens/camera/$name.png');
    f.parent.createSync(recursive: true);
    f.writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}
