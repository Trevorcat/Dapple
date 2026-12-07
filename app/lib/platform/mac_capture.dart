import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

final macAutomationEnabled = Platform.isMacOS && (Platform.environment['DAPPLE_AUTOMATION_DIR'] ?? '').isNotEmpty;
const macAutomationChannel = MethodChannel('dapple/mac-automation');
final _boundary = GlobalKey();
final _frame = ValueNotifier<({int id, ui.Image image})?>(null);

Widget macCaptureWindow(Widget child) => macAutomationEnabled ? RepaintBoundary(key: _boundary, child: child) : child;

Widget macCaptureTexture(Texture texture) {
  if (!macAutomationEnabled) return texture;
  return ValueListenableBuilder(
    valueListenable: _frame,
    builder: (_, frame, _) => frame?.id == texture.textureId
        ? RawImage(image: frame!.image, fit: BoxFit.fill, filterQuality: texture.filterQuality)
        : texture,
  );
}

/// The window server can deny even an own-window screenshot on an SSH launch.
/// In that case the Flutter layer tree is snapped with its external texture
/// temporarily backed by the same completed BGRA IOSurface. Overlays stay in order.
Future<void> captureMacWindow(String name) async {
  if (await macAutomationChannel.invokeMethod<bool>('capture', name) == true) {
    stderr.writeln('dapple capture: $name from WindowServer');
    return;
  }
  final pixels = await macAutomationChannel.invokeMapMethod<String, dynamic>('lastFrame');
  ui.Image? frame;
  try {
    if (pixels != null) {
      final buffer = await ui.ImmutableBuffer.fromUint8List(pixels['bgra'] as Uint8List);
      final desc = ui.ImageDescriptor.raw(buffer, width: pixels['w'], height: pixels['h'], rowBytes: pixels['stride'], pixelFormat: ui.PixelFormat.bgra8888);
      final codec = await desc.instantiateCodec();
      frame = (await codec.getNextFrame()).image;
      codec.dispose();
      desc.dispose();
      buffer.dispose();
      _frame.value = (id: pixels['id'] as int, image: frame);
    }
    await WidgetsBinding.instance.endOfFrame;
    final context = _boundary.currentContext;
    if (context == null || !context.mounted) throw StateError('Window is unavailable');
    final layer = context.findRenderObject()! as RenderRepaintBoundary;
    final shot = await layer.toImage(pixelRatio: View.of(context).devicePixelRatio);
    final png = await shot.toByteData(format: ui.ImageByteFormat.png);
    shot.dispose();
    if (png == null) throw StateError('Window image could not be encoded');
    await macAutomationChannel.invokeMethod<void>('writeCapture', {'name': name, 'png': png.buffer.asUint8List()});
    stderr.writeln('dapple capture: $name from Flutter, Metal texture ${pixels?['id']}');
  } finally {
    _frame.value = null;
    await WidgetsBinding.instance.endOfFrame;
    frame?.dispose();
  }
}
