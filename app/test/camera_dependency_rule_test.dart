import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Enforces the camera module's dependency rule (docs/camera/architecture.md,
/// docs/camera/adding-a-vendor.md):
///  - everything brand specific lives in camera/vendors/BRAND/; nothing
///    outside that folder imports it except camera/vendors/vendors.dart (the
///    registry list) and camera/core/camera_registry.dart's callers via it;
///  - core, session, viewfinder, net, ptpip, receiver and the screens contain
///    no brand names;
///  - layers only depend downwards: net, ptpip, receiver < core < session,
///    viewfinder < screens.
void main() {
  List<File> dartFiles(String dir) => Directory(dir).existsSync()
      ? Directory(dir)
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart'))
            .toList()
      : const [];

  Set<String> importsOf(File file) {
    final out = <String>{};
    final dir = file.parent.path.replaceAll('\\', '/');
    for (final m in RegExp(
      r'''^\s*(?:import|export)\s+['"]([^'"]+)['"]''',
      multiLine: true,
    ).allMatches(file.readAsStringSync())) {
      final target = m.group(1)!;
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

  final vendors = [
    for (final e in Directory('lib/camera/vendors').listSync())
      if (e is Directory) e.path.replaceAll('\\', '/').split('/').last,
  ];
  // Brands that will have a folder: a name here is banned from neutral code
  // even before its driver exists.
  final brandNames = {...vendors, 'fuji', 'fujifilm', 'canon', 'nikon'};

  bool widgetLib(String i) =>
      i == 'package:flutter/material.dart' ||
      i == 'package:flutter/widgets.dart' ||
      i == 'package:flutter/cupertino.dart';
  bool upperThan(String i, List<String> layers) =>
      layers.any((l) => i.startsWith('camera/$l/'));

  test('the vendors folder holds the drivers; one is registered per folder', () {
    expect(vendors, isNotEmpty);
    final registry = File('lib/camera/vendors/vendors.dart').readAsStringSync();
    for (final v in vendors) {
      expect(registry, contains('vendors/$v/'.replaceFirst('vendors/', '')), reason: v);
    }
  });

  test('nothing outside a vendor folder imports it, except the registry list', () {
    for (final f in [...dartFiles('lib'), ...dartFiles('test')]) {
      final path = rel(f);
      final isTest = f.path.replaceAll('\\', '/').startsWith('test/');
      if (isTest || path == 'camera/vendors/vendors.dart') continue;
      for (final v in vendors) {
        if (path.startsWith('camera/vendors/$v/')) continue;
        final offenders = importsOf(f)
            .where((i) => i.startsWith('camera/vendors/$v/'))
            .toList();
        expect(offenders, isEmpty, reason: '$path reaches into vendors/$v');
      }
    }
  });

  test('a vendor folder never imports another vendor, screens or app state', () {
    for (final v in vendors) {
      forbid(
        'camera/vendors/$v',
        (i) =>
            vendors.any((o) => o != v && i.startsWith('camera/vendors/$o/')) ||
            i.startsWith('screens/') ||
            i.startsWith('state/') ||
            i.startsWith('widgets/') ||
            widgetLib(i) ||
            upperThan(i, ['session', 'viewfinder']),
        'another vendor, screens, state, widgets, the session or the viewfinder',
      );
    }
  });

  test('neutral camera code contains no brand names', () {
    final dirs = [
      'lib/camera/core', 'lib/camera/session', 'lib/camera/viewfinder',
      'lib/camera/net', 'lib/camera/ptpip', 'lib/camera/receiver',
    ];
    final word = RegExp('(${brandNames.join('|')})', caseSensitive: false);
    for (final d in dirs) {
      for (final f in dartFiles(d)) {
        final hit = word.firstMatch(f.readAsStringSync());
        expect(hit, isNull, reason: '${rel(f)} names a brand: ${hit?.group(0)}');
      }
    }
    // The camera screens, the home card, the wireless import sheet and the FTP settings page.
    for (final f in [
      ...dartFiles('lib/screens/camera'),
      File('lib/screens/home/conn_card.dart'),
      File('lib/screens/home/camera_flow.dart'),
      File('lib/screens/home/wireless_import_sheet.dart'),
      File('lib/screens/library/settings_page.dart'),
    ]) {
      final text = f.readAsStringSync();
      final hit = word.firstMatch(text);
      expect(hit, isNull, reason: '${rel(f)} names a brand: ${hit?.group(0)}');
    }
  });

  test('layers depend downwards only', () {
    forbid(
      'camera/net',
      (i) =>
          i.startsWith('camera/receiver/') ||
          upperThan(i, ['core', 'ptpip', 'session', 'viewfinder', 'vendors']) ||
          widgetLib(i),
      'receiver, core, ptpip, session, viewfinder, vendors or widgets',
    );
    forbid(
      'camera/ptpip',
      (i) =>
          upperThan(i, ['core', 'session', 'viewfinder', 'vendors', 'receiver']) ||
          widgetLib(i),
      'core, session, viewfinder, vendors, receiver or widgets',
    );
    forbid(
      'camera/receiver',
      (i) =>
          i.startsWith('screens/') ||
          i.startsWith('state/') ||
          upperThan(i, ['core', 'session', 'viewfinder', 'vendors']),
      'screens, state, core, session, viewfinder or vendors',
    );
    forbid(
      'camera/core',
      (i) =>
          upperThan(i, ['session', 'viewfinder', 'vendors', 'receiver']) ||
          i.startsWith('screens/') ||
          i.startsWith('state/') ||
          i.startsWith('widgets/') ||
          widgetLib(i),
      'session, viewfinder, vendors, receiver, screens, state or widgets',
    );
    for (final d in ['camera/session', 'camera/viewfinder']) {
      forbid(
        d,
        (i) =>
            i.startsWith('screens/') ||
            i.startsWith('state/') ||
            i.startsWith('widgets/') ||
            widgetLib(i) ||
            (i.startsWith('camera/vendors/') && i != 'camera/vendors/vendors.dart'),
        'screens, state, widgets or a vendor folder',
      );
    }
    forbid(
      'camera/viewfinder',
      (i) => upperThan(i, ['session']) && !i.endsWith('viewfinder_link.dart') && !i.endsWith('camera_failure.dart'),
      'session code beyond the link lease and failure types',
    );
    forbid(
      'camera',
      (i) => i.startsWith('screens/') || i.startsWith('state/'),
      'screens or state',
    );
  });

  // Screens, widgets and state reach the camera through the session, its
  // state value types and the viewfinder controller, plus the core value types.
  const closed = [
    'camera/vendors/',
    'camera/ptpip/',
    'camera/net/ssdp.dart',
    'camera/net/cancellation.dart',
    'camera/net/local_network.dart',
    'camera/net/network_platform.dart',
    'camera/receiver/',
    'camera/net/camera_route.dart',
    'camera/viewfinder/viewfinder_attempt.dart',
    'camera/session/camera_failure.dart',
    'camera/session/ftp_provisioning.dart',
    'camera/session/link_core.dart',
  ];

  // AppState owns the receiver and the one network platform: it may import these
  // values; the platform backends themselves are chosen in platform/.
  const stateWiring = {
    'camera/receiver/receiver.dart',
    'camera/receiver/ftp_backend.dart',
    'camera/receiver/ftp_issue.dart',
    'camera/net/local_network.dart',
    'camera/net/network_platform.dart',
  };

  // Files still importing a closed layer directly. widgets/ belongs to the UI
  // renovation: its one FtpEvent import moves to camera_state.dart with it.
  const screenExempt = {'widgets/desktop_photos.dart'};

  test('screens and widgets never import protocol, transport or discovery code', () {
    for (final dir in ['lib/screens', 'lib/widgets']) {
      for (final f in dartFiles(dir)) {
        final offenders = importsOf(f)
            .where(
              (i) =>
                  closed.any(i.startsWith) && !screenExempt.contains(rel(f)),
            )
            .toList();
        expect(offenders, isEmpty, reason: '${rel(f)} reaches camera internals');
      }
    }
  });

  test('state wires the session but never reaches into a vendor or link code', () {
    for (final f in dartFiles('lib/state')) {
      final offenders = importsOf(f)
          .where((i) => closed.any(i.startsWith) && i != 'camera/vendors/vendors.dart' && !stateWiring.contains(i))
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
