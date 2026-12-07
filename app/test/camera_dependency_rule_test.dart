import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Enforces the camera module's dependency rule (docs/camera/architecture.md):
///  - camera/net knows nothing about Sony or the receiver;
///  - camera/sony knows nothing about Flutter widgets, AppState or screens;
///  - camera/ never imports app state or screens;
///  - screens reach the camera link only through camera_session.dart,
///    camera_state.dart and the receiver / route value types they display;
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

  test('camera/net knows nothing about Sony or the receiver', () {
    forbid(
      'camera/net',
      (i) =>
          i.startsWith('camera/sony/') ||
          i.startsWith('camera/receiver/') ||
          i.startsWith('camera/camera_'),
      'Sony, receiver or session code',
    );
    for (final f in dartFiles('lib/camera/net')) {
      expect(
        f.readAsStringSync(),
        isNot(contains('package:flutter/material.dart')),
        reason: rel(f),
      );
    }
  });

  test('camera/sony knows nothing about widgets, AppState or screens', () {
    forbid(
      'camera/sony',
      (i) =>
          i.startsWith('screens/') ||
          i.startsWith('state/') ||
          i.startsWith('widgets/') ||
          i == 'package:flutter/material.dart' ||
          i == 'package:flutter/widgets.dart' ||
          i.startsWith('camera/camera_') ||
          i.startsWith('camera/receiver/'),
      'screens, state, widgets or the session',
    );
  });

  test('camera/receiver depends only on net and shared ingest types', () {
    forbid(
      'camera/receiver',
      (i) =>
          i.startsWith('screens/') ||
          i.startsWith('state/') ||
          i.startsWith('camera/sony/') ||
          i.startsWith('camera/camera_'),
      'screens, state, Sony or the session',
    );
  });

  test('camera/ never imports app state or screens', () {
    forbid(
      'camera',
      (i) => i.startsWith('screens/') || i.startsWith('state/'),
      'screens or state',
    );
  });

  test('screens and state use the camera link through the session only', () {
    const allowed = {
      'camera/camera_session.dart',
      'camera/camera_state.dart',
      'camera/net/local_network.dart', // address value type shown in settings
      'camera/net/network_platform.dart', // production wiring in AppState
      'camera/net/cancellation.dart', // cancel token handed to the session
      'camera/net/ssdp.dart', // the live view's description lookup
      'camera/sony/ble/sony_ble.dart', // SonyDevice / SonyPhase shown in setup
      'camera/sony/ble/sony_ble_types.dart',
      'camera/sony/ble/sony_gatt.dart',
      'camera/sony/ptp/sony_liveview.dart', // the live view itself
      'camera/sony/ptp/sony_control.dart',
      'camera/sony/ptp/sony_frame_metadata.dart',
      'camera/sony/ptp/sony_properties.dart',
      'camera/sony/ptp/sony_ssh.dart',
      'camera/sony/sony_description.dart',
      'camera/receiver/ftp_backend.dart', // FtpEvent / FtpStatus
      'camera/receiver/receiver.dart',
      'camera/receiver/local_ftp_backend.dart',
      'camera/receiver/camera_ftp_server.dart',
      'camera/receiver/ftp_issue.dart',
    };
    for (final dir in ['lib/screens', 'lib/state', 'lib/widgets']) {
      for (final f in dartFiles(dir)) {
        final offenders = importsOf(f)
            .where((i) => i.startsWith('camera/') && !allowed.contains(i))
            .toList();
        expect(offenders, isEmpty, reason: '${rel(f)} reaches camera internals');
      }
    }
  });

  test('no camera file outgrows its budget', () {
    for (final f in dartFiles('lib/camera')) {
      final lines = f.readAsLinesSync().length;
      expect(lines, lessThanOrEqualTo(412), reason: '${rel(f)} has $lines lines');
    }
  });
}
