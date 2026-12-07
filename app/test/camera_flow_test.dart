import 'dart:async';
import 'dart:convert';

import 'package:dapple/screens/home/conn_card.dart';
import 'package:dapple/screens/home/home_page.dart';
import 'package:dapple/screens/home/sony_setup_page.dart';
import 'package:dapple/screens/home/sony_viewfinder_page.dart';
import 'package:dapple/models.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/camera/camera_session.dart';
import 'package:dapple/camera/sony/ble/sony_ble.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:dapple/widgets/icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'support/camera_fakes.dart';

import 'support/fake_usb.dart';
import 'support/harness.dart';

class CameraPlatform extends TestPlatform {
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

class CameraConnection extends CameraSession {
  CameraConnection(CameraPlatform platform)
    : this._(
        sessionParts(
          platform: platform,
          startReceiver: () async =>
              const ReceiverInfo('192.168.1.2', 2121, 'dapple', 'secret'),
        ),
      );
  CameraConnection._(SessionParts p)
    : super(
        camera: p.camera,
        leases: p.leases,
        resolver: p.resolver,
        receiver: p.receiver,
        profiles: p.profiles,
      );
  int preparations = 0;
  int connections = 0;
  bool network = false;
  SonyViewfinderPhase sharedPhase = SonyViewfinderPhase.idle;
  @override
  SonyViewfinderPhase get viewfinderPhase => sharedPhase;
  @override
  bool get networkConnected => network;
  @override
  Future<void> connectAndReceive() async {
    connections++;
  }

  bool reportPaired = false;
  @override
  bool get paired => reportPaired || super.paired;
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
  CameraSession? get cameraOrNull => created ? connection : null;
  @override
  CameraSession get camera {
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
    'remembered Sony viewfinder receives shared ownership instead of copied network state',
    (tester) async {
      useWindow(tester, phoneSize);
      final (app, connection) = await create(tester, remembered: true);
      await pump(tester, app);
      connection.network = true;
      connection.notifyListeners();
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('camera-liveview')));
      await tester.pumpAndSettle();
      final page = tester.widget<SonyViewfinderPage>(
        find.byType(SonyViewfinderPage),
      );
      expect(page.platform, same(connection.camera.platform));
      expect(page.connection, same(connection));
      expect(page.app, same(app));
      expect(page.openNetwork, isNotNull);
      expect(page.sourceAddressProvider, isNull);
      expect(page.cameraHostProvider, isNull);
      expect(page.prepareRemote, isNull);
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
        expect(find.byKey(const ValueKey('camera-liveview')), findsNothing);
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
      await tester.tap(find.byKey(const ValueKey('sony-details')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('手动 FTP 接收设置'));
      expect(find.text('手动 FTP 接收设置'), findsOneWidget);
      await tester.tap(find.text('手动 FTP 接收设置'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('wireless-import-sheet')),
        findsOneWidget,
      );
      expect(find.byType(SonySetupPage), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  testWidgets(
    'pairing and photo reception status never claim a running viewfinder',
    (tester) async {
      final (app, connection) = await create(tester, remembered: true);
      connection.reportPaired = true;
      app.ftpAuthenticated = 1;
      app.settings.ftpEnabled = true;
      await pump(tester, app);
      expect(find.textContaining('相机待连接'), findsOneWidget);
      expect(find.textContaining('照片接收已连接'), findsOneWidget);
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
      (connection.camera.platform as CameraPlatform).storedProfile = stored.future;
      await pump(tester, app);
      await tester.tap(find.byKey(const ValueKey('camera-more')));
      await tester.pump();
      expect(find.byType(SonySetupPage), findsOneWidget);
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
      expect(find.byType(SonySetupPage), findsOneWidget);
      expect(connection.selectedDevice!.id, 'remembered');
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
      await tester.tap(find.byKey(const ValueKey('camera-connect')));
      expect(connection.connections, 0);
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
      expect(find.text('实时画面'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  testWidgets(
    'remembered card connects directly and stays one compact action row',
    (tester) async {
      useWindow(tester, phoneSize);
      final (app, connection) = await create(tester, remembered: true);
      await pump(tester, app);
      expect(
        tester.getSize(find.byKey(const ValueKey('conn-card'))).height,
        lessThanOrEqualTo(100),
      );
      expect(find.byType(FilledButton), findsNothing);
      await tester.tap(find.byKey(const ValueKey('camera-connect')));
      await tester.pump();
      expect(connection.connections, 1);
      expect(find.byType(SonySetupPage), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  testWidgets(
    'shared viewfinder phase is independent of an owned network lease',
    (tester) async {
      final (app, connection) = await create(tester, remembered: true);
      connection.network = true;
      connection.sharedPhase = SonyViewfinderPhase.waitingForFrame;
      await pump(tester, app);
      expect(find.textContaining('等待画面'), findsOneWidget);
      expect(find.textContaining('取景中'), findsNothing);
      connection.sharedPhase = SonyViewfinderPhase.streaming;
      connection.notifyListeners();
      await tester.pump();
      expect(find.textContaining('取景中'), findsOneWidget);
      connection.sharedPhase = SonyViewfinderPhase.idle;
      connection.notifyListeners();
      await tester.pump();
      expect(find.textContaining('取景中'), findsNothing);
      expect(find.byKey(const ValueKey('camera-liveview')), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  testWidgets('viewfinder glyph uses the existing painted icon surface', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(home: Center(child: DIcon(DI.viewfinder))),
    );
    expect(find.byType(CustomPaint), findsWidgets);
    expect(find.byType(Icon), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
