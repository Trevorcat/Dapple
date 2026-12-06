import 'dart:async';
import 'dart:convert';

import 'package:dapple/screens/home/conn_card.dart';
import 'package:dapple/screens/home/home_page.dart';
import 'package:dapple/screens/home/sony_setup_page.dart';
import 'package:dapple/screens/home/sony_viewfinder_page.dart';
import 'package:dapple/models.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/state/sony_connection.dart';
import 'package:dapple/services/sony/sony_controller.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_usb.dart';
import 'support/harness.dart';

class CameraPlatform extends ChannelSonyCameraPlatform {
  Future<String?>? storedProfile;
  final source = StreamController<Map<dynamic, dynamic>>.broadcast();
  @override
  Stream<Map<dynamic, dynamic>> get events => source.stream;
  @override
  Future<String?> readSecret(String key) async => storedProfile;
  @override
  Future<void> disconnect() async {}
  @override
  Future<void> releaseHotspot() async {}
}

class CameraConnection extends SonyConnection {
  CameraConnection(CameraPlatform platform)
    : super(
        platform: platform,
        startReceiver: () async =>
            const SonyReceiverInfo('192.168.1.2', 2121, 'dapple', 'secret'),
      );
  int preparations = 0;
  bool reportPaired = false;
  @override
  bool get paired => reportPaired || super.paired;
  @override
  Future<void> prepareViewfinder() async {
    preparations++;
  }

  @override
  Future<SonyViewfinderNetworkSession> openViewfinderNetwork({
    required bool direct,
    required Future<void> cancelled,
  }) async {
    preparations++;
    return SonyViewfinderNetworkSession(
      sourceAddress: '192.168.1.2',
      cameraHost: '192.168.1.5',
      release: () async {},
    );
  }
}

class CameraApp extends AppState {
  CameraApp(this.connection) {
    ready = true;
    mediaPermitted = true;
    ftpPlatform = true;
  }
  final CameraConnection connection;
  int creations = 0;
  bool created = false;
  bool reportConnected = false;
  @override
  ConnState get connState =>
      reportConnected ? ConnState.connected : super.connState;
  @override
  SonyConnection? get sonyOrNull => created ? connection : null;
  @override
  SonyConnection get sony {
    created = true;
    creations++;
    return connection;
  }
}

void main() {
  Future<(CameraApp, CameraConnection)> create(
    WidgetTester tester, {
    bool remembered = false,
  }) async {
    final platform = CameraPlatform();
    final connection = CameraConnection(platform);
    if (remembered) {
      connection.selectedDevice = const SonyDevice('camera', 'ILCE-7RM5');
      connection.cameraHost = '192.168.1.3';
      connection.serverHost = '192.168.1.2';
    }
    final app = CameraApp(connection)..created = remembered;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      app.dispose();
      connection.dispose();
      await tester.pump();
      await platform.source.close();
    });
    return (app, connection);
  }

  Future<void> pump(
    WidgetTester tester,
    CameraApp app, {
    bool wide = false,
    double scale = 1,
    bool compact = false,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(Brightness.light),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Scaffold(
          body: compact
              ? ConnCard(app: app, compact: true)
              : HomePage(app: app, wide: wide),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets(
    'home connects directly to Sony setup without constructing native state during build',
    (tester) async {
      useWindow(tester, phoneSize);
      final (app, connection) = await create(tester);
      await pump(tester, app);
      expect(app.creations, 0);
      await tester.tap(find.byKey(const ValueKey('camera-connect')));
      await tester.pumpAndSettle();
      expect(find.byType(SonySetupPage), findsOneWidget);
      expect(
        tester.widget<SonySetupPage>(find.byType(SonySetupPage)).connection,
        same(connection),
      );
      expect(find.byKey(const ValueKey('wireless-import-sheet')), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  testWidgets(
    'remembered Sony opens the viewfinder directly with the same BLE and preparation hook',
    (tester) async {
      useWindow(tester, phoneSize);
      final (app, connection) = await create(tester, remembered: true);
      await pump(tester, app);
      expect(find.textContaining('取景未运行'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('camera-liveview')));
      await tester.pumpAndSettle();
      final page = tester.widget<SonyViewfinderPage>(
        find.byType(SonyViewfinderPage),
      );
      expect(page.platform, same(connection.platform));
      expect(page.initialHost, '192.168.1.3');
      expect(page.sourceAddress, '192.168.1.2');
      expect(page.prepareRemote, isNotNull);
      await page.prepareRemote!();
      expect(connection.preparations, 1);
      expect(find.byType(SonySetupPage), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  testWidgets(
    'USB keeps the ready-card import action ahead of wireless navigation',
    (tester) async {
      useWindow(tester, phoneSize);
      final (app, _) = await create(tester, remembered: true);
      final usb = FakeUsbBackend();
      app.usbBackend = usb;
      await app.initUsb(inboxPath: '/inbox');
      usb.ready();
      await pump(tester, app);
      await tester.tap(find.byKey(const ValueKey('conn-card-tap')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('usb-picker')), findsOneWidget);
      expect(find.byType(SonySetupPage), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  testWidgets(
    'selection mode remains a quiet status line without camera buttons',
    (tester) async {
      final (app, _) = await create(tester, remembered: true);
      await pump(tester, app, compact: true);
      expect(find.byKey(const ValueKey('conn-card-compact')), findsOneWidget);
      expect(find.byKey(const ValueKey('camera-connect')), findsNothing);
      expect(find.byKey(const ValueKey('camera-liveview')), findsNothing);
      expect(app.creations, 0);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  for (final wide in [false, true]) {
    testWidgets(
      'camera actions remain available at ${wide ? 'wide' : '320px large text'} layout',
      (tester) async {
        useWindow(tester, wide ? const Size(960, 780) : const Size(320, 780));
        final (app, _) = await create(tester, remembered: true);
        app.reportConnected = wide;
        await pump(tester, app, wide: wide, scale: wide ? 1 : 2);
        expect(find.byKey(const ValueKey('camera-connect')), findsOneWidget);
        expect(find.byKey(const ValueKey('camera-liveview')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }
  testWidgets(
    'manual FTP settings remain available from camera connection options',
    (tester) async {
      useWindow(tester, phoneSize);
      final (app, _) = await create(tester);
      await pump(tester, app);
      await tester.tap(find.byKey(const ValueKey('camera-more')));
      await tester.pumpAndSettle();
      expect(find.text('手动 FTP 接收设置'), findsOneWidget);
      await tester.tap(find.text('手动 FTP 接收设置'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('wireless-import-sheet')),
        findsOneWidget,
      );
      expect(find.byType(SonySetupPage), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  testWidgets(
    'pairing and photo reception status never claim a running viewfinder',
    (tester) async {
      final (app, connection) = await create(tester, remembered: true);
      connection.reportPaired = true;
      app.ftpAuthenticated = 1;
      await pump(tester, app);
      expect(find.textContaining('已配对'), findsOneWidget);
      expect(find.textContaining('照片接收已连接'), findsOneWidget);
      expect(find.textContaining('取景未运行'), findsOneWidget);
      expect(find.textContaining('FTP'), findsNothing);
      expect(find.text('实时画面'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  testWidgets(
    'a cold profile load finishes before choosing the remembered camera route',
    (tester) async {
      useWindow(tester, phoneSize);
      final (app, connection) = await create(tester);
      final stored = Completer<String?>();
      (connection.platform as CameraPlatform).storedProfile = stored.future;
      await pump(tester, app);
      await tester.tap(find.byKey(const ValueKey('camera-liveview')));
      await tester.pump();
      expect(find.byType(SonySetupPage), findsNothing);
      expect(find.byType(SonyViewfinderPage), findsNothing);
      stored.complete(
        jsonEncode({
          'deviceId': 'remembered',
          'deviceName': 'ILCE-7RM5',
          'cameraHost': '192.168.1.3',
          'serverHost': '192.168.1.2',
        }),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SonySetupPage), findsNothing);
      final page = tester.widget<SonyViewfinderPage>(
        find.byType(SonyViewfinderPage),
      );
      expect(page.platform, same(connection.platform));
      expect(page.sourceAddress, '192.168.1.2');
      expect(page.prepareRemote, isNotNull);
      expect(connection.preparations, 0);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  testWidgets(
    'busy camera card shows the real recovery phase and blocks a second viewfinder attempt',
    (tester) async {
      final (app, connection) = await create(tester, remembered: true);
      connection.reportPaired = true;
      connection.busy = true;
      connection.camera.phase = SonyPhase.configuringAccessPoint;
      await pump(tester, app);
      expect(find.textContaining(connection.status), findsOneWidget);
      expect(find.textContaining('已配对'), findsNothing);
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const ValueKey('camera-liveview')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('camera-connect')))
            .onPressed,
        isNotNull,
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  testWidgets(
    'failed recovery with a paired camera and no owned hotspot says connection is incomplete',
    (tester) async {
      final (app, connection) = await create(tester, remembered: true);
      connection.reportPaired = true;
      connection.usePhoneHotspot = true;
      connection.hotspotOwned = false;
      connection.configured = true;
      connection.error = '恢复连接超时';
      await pump(tester, app);
      expect(find.textContaining('连接未完成'), findsOneWidget);
      expect(find.textContaining('已配对'), findsNothing);
      expect(find.textContaining('取景未运行'), findsOneWidget);
      expect(find.text('实时画面'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
