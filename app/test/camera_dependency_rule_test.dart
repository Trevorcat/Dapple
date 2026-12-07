import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Enforces the camera module's dependency rule (docs/camera/architecture.md):
///  - camera/net knows nothing about Sony or the receiver;
///  - camera/sony knows nothing about Flutter widgets, AppState or screens;
///  - camera/ never imports app state or screens;
///  - screens reach the camera link only through the session, its state and
///    the viewfinder controller (no protocol, transport or discovery imports);
///  - no other part of the app imports camera internals (net/sony/receiver).
void main() {
  List<File> dartFiles(String dir) => Directory(dir).existsSync()
      ? Directory(dir)
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart'))
            .toList()
      : const [];

  /// import/export/part targets of [file], resolved to lib-relative paths.
  Set<String> importsOf(File file) {
    final out = <String>{};
    final dir = file.parent.path.replaceAll('\\', '/');
    for (final m in RegExp(
      r'''^\s*(?:import|export)\s+['"]([^'"]+)['"]''',
      multiLine: true,
    ).allMatches(file.readAsStringSync())) {
      var target = m.group(1)!;
      if (target.startsWith('dart:')) continue;
      if (target.startsWith('package:dapple/')) {
        out.add(target.replaceFirst('package:dapple/', ''));
      } else if (target.startsWith('package:')) {
        out.add(target);
      } else {
        out.add(
          Uri.parse('$dir/').resolve(target).path
              .replaceFirst(RegExp(r'^/?.*?lib/'), ''),
        );
      }
    }
    return out;
  }

  String rel(File f) => f.path.replaceAll('\\', '/').replaceFirst('lib/', '');

  void forbid(String dir, bool Function(String import) bad, String why) {
    for (final f in dartFiles('lib/$dir')) {
      final offenders = importsOf(f).where(bad).toList();
      expect(offenders, isEmpty, reason: '${rel(f)} must not import $why');
    }
  }

  const upper = ['camera/link/', 'camera/viewfinder/', 'camera/camera_'];
  bool isUpper(String i) => upper.any(i.startsWith);

  test('camera/net knows nothing about Sony, the receiver or the session', () {
    forbid(
      'camera/net',
      (i) =>
          i.startsWith('camera/sony/') ||
          i.startsWith('camera/receiver/') ||
          isUpper(i),
      'Sony, receiver, link, viewfinder or session code',
    );
    for (final f in dartFiles('lib/camera/net')) {
      expect(
        f.readAsStringSync(),
        isNot(contains('package:flutter/material.dart')),
        reason: rel(f),
      );
    }
  });

  test('camera/sony knows nothing about widgets, AppState, screens or the session', () {
    forbid(
      'camera/sony',
      (i) =>
          i.startsWith('screens/') ||
          i.startsWith('state/') ||
          i.startsWith('widgets/') ||
          i == 'package:flutter/material.dart' ||
          i == 'package:flutter/widgets.dart' ||
          i.startsWith('camera/receiver/') ||
          isUpper(i),
      'screens, state, widgets, the receiver, link, viewfinder or the session',
    );
  });

  test('camera/receiver depends only on net and shared ingest types', () {
    forbid(
      'camera/receiver',
      (i) =>
          i.startsWith('screens/') ||
          i.startsWith('state/') ||
          i.startsWith('camera/sony/') ||
          isUpper(i),
      'screens, state, Sony, link, viewfinder or the session',
    );
  });

  test('camera/link and camera/viewfinder never draw or reach app state', () {
    for (final dir in ['camera/link', 'camera/viewfinder']) {
      forbid(
        dir,
        (i) =>
            i.startsWith('screens/') ||
            i.startsWith('state/') ||
            i.startsWith('widgets/') ||
            i == 'package:flutter/material.dart' ||
            i == 'package:flutter/widgets.dart' ||
            i == 'package:flutter/cupertino.dart',
        'screens, state or widget libraries',
      );
    }
    forbid(
      'camera/link',
      (i) =>
          i.startsWith('camera/viewfinder/') || i == 'camera/camera_session.dart',
      'the viewfinder or the session (they depend on link, not the reverse)',
    );
  });

  test('camera/ never imports app state or screens', () {
    forbid(
      'camera',
      (i) => i.startsWith('screens/') || i.startsWith('state/'),
      'screens or state',
    );
  });

  // Screens, widgets and state reach the camera through the session, its
  // state value types and the viewfinder controller. What is closed to them is
  // listed here, not what is open: no protocol, transport or discovery code.
  const closed = [
    'camera/sony/',
    'camera/link/',
    'camera/net/ssdp.dart',
    'camera/net/cancellation.dart',
    'camera/net/camera_route.dart',
    'camera/viewfinder/viewfinder_attempt.dart',
    'camera/viewfinder/shutter_sequence.dart',
    'camera/camera_failure.dart',
    'camera/ftp_provisioning.dart',
  ];

  test('screens and widgets never import protocol, transport or discovery code', () {
    for (final dir in ['lib/screens', 'lib/widgets']) {
      for (final f in dartFiles(dir)) {
        final offenders = importsOf(f)
            .where(
              (i) =>
                  closed.any(i.startsWith) ||
                  i == 'camera/net/network_platform.dart',
            )
            .toList();
        expect(offenders, isEmpty, reason: '${rel(f)} reaches camera internals');
      }
    }
  });

  test('state wires the session but never reaches into Sony or link code', () {
    for (final f in dartFiles('lib/state')) {
      final offenders = importsOf(f)
          .where((i) => closed.any(i.startsWith))
          .toList();
      expect(offenders, isEmpty, reason: '${rel(f)} reaches camera internals');
    }
  });

  test('no camera file outgrows its budget', () {
    for (final f in dartFiles('lib/camera')) {
      final lines = f.readAsLinesSync().length;
      expect(lines, lessThanOrEqualTo(412), reason: '${rel(f)} has $lines lines');
    }
  });
}
