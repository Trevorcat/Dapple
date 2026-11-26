import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'mac_capture.dart';
import '../model/params.dart';
import '../models.dart';
import '../screens/editor/editor_page.dart';
import '../state/app_state.dart';

/// Runs the desktop acceptance script only on a launch explicitly configured for it.
Future<void> runMacAutomation(AppState app) async {
  if (!macAutomationEnabled) return;
  const native = macAutomationChannel;
  try {
    final root = await native.invokeMethod<String>('directory');
    final script = jsonDecode(await File('$root/automation.json').readAsString()) as List;
    Photo? photo;
    for (final step in script.cast<Map>()) {
      final action = step.keys.single as String;
      final value = step[action];
      switch (action) {
        case 'openFolder':
          await native.invokeMethod<void>('openFolder', value);
          await app.importFromPicker(source: 'folder');
          if (app.desktopSelection.isEmpty) throw StateError('Folder contained no supported photos');
          final deadline = DateTime.now().add(const Duration(minutes: 2));
          while (app.processingCount > 0 && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 150));
          }
          if (app.processingCount > 0) throw StateError('Import timed out');
        case 'select':
          photo = app.editable.firstWhere((p) => p.name == value && app.desktopSelection.contains(p.id));
          final nav = app.navigatorKey.currentState!;
          nav.popUntil((r) => r.isFirst);
          final context = nav.overlay!.context;
          if (!context.mounted) throw StateError('Editor is unavailable');
          openEditor(context, app, photo.id, initialGroup: EGroup.style);
          await WidgetsBinding.instance.endOfFrame;
          await Future<void>.delayed(const Duration(seconds: 3));
        case 'film':
          app.applyEdit(photo!.id, (e) => e.copyWith(film: value as String));
        case 'resize':
          await native.invokeMethod<void>('resize', value);
        case 'capture':
          await WidgetsBinding.instance.endOfFrame;
          // Allow the independent Metal render loop and the window server to publish the settled image.
          await Future<void>.delayed(const Duration(seconds: 2));
          await captureMacWindow(value as String);
        case 'export':
          await native.invokeMethod<void>('exportFolder', value);
          final start = Stopwatch()..start();
          if (!await app.saveOneToAlbum(photo!)) throw StateError('Export failed');
          stderr.writeln('dapple automation: saved JPEG in ${start.elapsedMilliseconds} ms');
        case 'quit':
          await native.invokeMethod<void>('quit');
        default:
          throw FormatException('Unknown desktop automation step $action');
      }
    }
  } catch (error, stack) {
    stderr.writeln('dapple automation failed: $error\n$stack');
  }
}
