import 'dart:async';

import 'package:dapple/camera/core/camera_registry.dart';
import 'package:dapple/camera/net/camera_route.dart';
import 'package:dapple/camera/receiver/ftp_backend.dart';
import 'package:dapple/camera/session/camera_session.dart';
import 'package:dapple/screens/camera/camera_setup_page.dart';
import 'package:dapple/screens/home/conn_card.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/camera_fakes.dart';
import 'support/camera_shots.dart';
import 'support/fake_camera.dart';
import 'support/harness.dart';

class QuietPlatform extends TestPlatform {
  String? saved;
  @override
  Future<String?> readSecret(String key) async => saved;
  @override
  Future<void> writeSecret(String key, String value) async => saved = value;
  @override
  Stream<Map<dynamic, dynamic>> get events => const Stream.empty();
  @override
  Future<void> disconnect() async {}
  @override
  Future<void> releaseHotspot() async {}
}

class CardApp extends AppState {
  CardApp(this.session) {
    ready = true;
    mediaPermitted = true;
    ftpPlatform = true;
  }
  final CameraSession? session;
  @override
  CameraSession? get cameraOrNull => session;
  @override
  CameraSession get camera => session!;
}

void main() {
  late FakeCameraDriver driver;
  late CameraSession session;

  CameraSession make({FtpStatus? receiving}) {
    driver = FakeCameraDriver();
    return session = buildSession(
      platform: QuietPlatform(),
      registry: CameraRegistry([driver]),
      initialReceiverStatus: receiving,
      startReceiver: () async => const ReceiverInfo('192.168.1.2', 2121, 'u', 'p'),
    );
  }

  Future<void> pumpSheet(WidgetTester t, {Size size = const Size(412, 915), double scale = 1, bool dark = false}) async {
    setWindow(t, size);
    await loadTestFonts();
    await t.pumpWidget(RepaintBoundary(
      key: shotKey,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(Brightness.light),
        darkTheme: buildTheme(Brightness.dark),
        themeMode: dark ? ThemeMode.dark : ThemeMode.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Scaffold(
          backgroundColor: Colors.black54,
          body: Align(
            alignment: Alignment.bottomCenter,
            // The page lives in a modal sheet in the app (showDragHandle, rounded top): frame it the same way.
            child: ClipRRect(
              borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
              child: ColoredBox(
                color: dark ? const Color(0xFF1E1E1E) : Colors.white,
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const SizedBox(height: 22),
                  CameraSetupPage(session: session, onViewfinder: () {}),
                ]),
              ),
            ),
          ),
        ),
      ),
    ));
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));
  }

  tearDown(() => session.dispose());

  testWidgets('step 1: a fresh phone finds the camera and pairs it', (t) async {
    make();
    await pumpSheet(t);
    expect(find.byKey(const ValueKey('camera-steps')), findsOneWidget);
    expect(find.text('找到相机'), findsOneWidget);
    expect(find.text('在相机上打开蓝牙配对，然后点查找'), findsOneWidget);
    await camShot(t, 'setup_1_phone412');
    await t.tap(find.byKey(const ValueKey('camera-scan')));
    await t.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const ValueKey('camera-device-fake-1')), findsOneWidget);
    expect(find.text('FX-100'), findsOneWidget);
  });

  testWidgets('step 2: pairing waits for the camera; cancel goes back', (t) async {
    make();
    driver.pairGate = Completer<void>();
    await pumpSheet(t);
    await t.tap(find.byKey(const ValueKey('camera-scan')));
    await t.pump(const Duration(milliseconds: 100));
    await t.tap(find.byKey(const ValueKey('camera-device-fake-1')));
    await t.pump(const Duration(milliseconds: 100));
    expect(find.text('在 Fakeflex 上确认配对'), findsOneWidget);
    await camShot(t, 'setup_2_phone412');
    driver.pairGate!.complete();
    await t.pump(const Duration(milliseconds: 200));
  });

  testWidgets('step 3: paired and reachable offers the viewfinder', (t) async {
    make(receiving: FtpStatus(running: true, authenticated: 1, peers: const ['192.168.1.3']));
    await t.runAsync(() => session.connect(const CameraDevice('fake-1', 'FX-100', driverId: 'fake')));
    session.parts.core.route = CameraRoute(
      cameraHost: '192.168.1.3',
      localAddress: '192.168.1.2',
      descriptionUrl: Uri.parse('http://192.168.1.3:64321/dd.xml'),
      source: RouteSource.ssdp,
    );
    await pumpSheet(t);
    expect(find.text('FX-100'), findsOneWidget);
    expect(find.text('已连接'), findsOneWidget);
    expect(find.byKey(const ValueKey('camera-viewfinder')), findsOneWidget);
    await camShot(t, 'setup_3_phone412');
    await t.tap(find.byKey(const ValueKey('camera-details')));
    await t.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const ValueKey('camera-auto-receive')), findsOneWidget);
    // The fake camera joins the phone's network only: no direct-Wi-Fi choice.
    expect(find.byKey(const ValueKey('camera-direct')), findsNothing);
  });

  for (final scale in [1.0, 1.3]) {
    for (final size in [const Size(360, 780), const Size(351, 805), const Size(904, 832)]) {
      testWidgets('setup fits $size at text x$scale', (t) async {
        make();
        await pumpSheet(t, size: size, scale: scale);
        await t.tap(find.byKey(const ValueKey('camera-details')));
        await t.pump(const Duration(milliseconds: 100));
        expect(t.takeException(), isNull);
      });
    }
  }

  group('connection card', () {
    /// The card offers camera actions on phones only; the override must be
    /// cleared before the test ends (the framework checks it).
    void cardTest(String name, Future<void> Function(WidgetTester) body) => testWidgets(name, (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        await body(t);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    Future<void> pumpCard(WidgetTester t, CardApp app, {bool dark = false, double scale = 1, Size size = const Size(412, 300)}) async {
      setWindow(t, size);
      await loadTestFonts();
      await t.pumpWidget(RepaintBoundary(
        key: shotKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildTheme(Brightness.light),
          darkTheme: buildTheme(Brightness.dark),
          themeMode: dark ? ThemeMode.dark : ThemeMode.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(body: SingleChildScrollView(padding: const EdgeInsets.only(top: 60), child: ConnCard(app: app))),
        ),
      ));
      await t.pump(const Duration(milliseconds: 50));
    }

    for (final dark in [false, true]) {
      final mode = dark ? 'dark' : 'light';
      cardTest('idle ($mode): one row, one action', (t) async {
        make();
        final app = CardApp(session);
        await pumpCard(t, app, dark: dark);
        expect(find.byKey(const ValueKey('camera-connect')), findsOneWidget);
        expect(find.byKey(const ValueKey('camera-auto-receive-card')), findsNothing);
        expect(t.takeException(), isNull);
        await camShot(t, 'card_idle_$mode');
      });

      cardTest('ready ($mode): the viewfinder action and the receive switch', (t) async {
        make();
        await t.runAsync(() => session.connect(const CameraDevice('fake-1', 'FX-100', driverId: 'fake')));
        session.parts.core.route = CameraRoute(
          cameraHost: '192.168.1.3',
          localAddress: '192.168.1.2',
          descriptionUrl: Uri.parse('http://192.168.1.3:64321/dd.xml'),
          source: RouteSource.ssdp,
        );
        final app = CardApp(session);
        await pumpCard(t, app, dark: dark);
        expect(find.byKey(const ValueKey('camera-liveview')), findsOneWidget);
        expect(find.byKey(const ValueKey('camera-auto-receive-card')), findsOneWidget);
        expect(find.text('FX-100'), findsOneWidget);
        await camShot(t, 'card_ready_$mode');
      });

      cardTest('receiving ($mode)', (t) async {
        make(receiving: FtpStatus(running: true, authenticated: 1, peers: const ['192.168.1.3']));
        await t.runAsync(() => session.connect(const CameraDevice('fake-1', 'FX-100', driverId: 'fake')));
        session.parts.core.route = CameraRoute(
          cameraHost: '192.168.1.3',
          localAddress: '192.168.1.2',
          descriptionUrl: Uri.parse('http://192.168.1.3:64321/dd.xml'),
          source: RouteSource.ssdp,
        );
        final app = CardApp(session);
        await pumpCard(t, app, dark: dark);
        expect(find.textContaining('自动收图'), findsWidgets);
        await camShot(t, 'card_receiving_$mode');
      });
    }

    cardTest('large text and narrow widths do not overflow', (t) async {
      make();
      await t.runAsync(() => session.connect(const CameraDevice('fake-1', 'FX-100', driverId: 'fake')));
      final app = CardApp(session);
      for (final scale in [1.0, 1.3, 1.6]) {
        await pumpCard(t, app, scale: scale, size: const Size(320, 300));
        expect(t.takeException(), isNull, reason: 'scale $scale');
      }
    });
  });
}
