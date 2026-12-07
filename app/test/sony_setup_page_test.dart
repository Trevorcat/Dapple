import 'dart:async';

import 'package:dapple/camera/sony/ble/sony_ble.dart';
import 'package:dapple/camera/sony/ptp/sony_protocol.dart';
import 'package:dapple/camera/camera_session.dart';
import 'package:dapple/screens/home/sony_setup_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'support/camera_fakes.dart';
import 'package:dapple/widgets/controls.dart';
import 'package:dapple/theme/tokens.dart';

class SetupPlatform extends TestPlatform {
  final source = StreamController<Map<dynamic, dynamic>>.broadcast();
  List<Map<dynamic, dynamic>> addressRows = [
    {'iface': 'wlan2', 'ip': '192.168.1.2', 'hotspot': true},
  ];
  @override
  Future<List<Map<dynamic, dynamic>>> networkAddresses() async => addressRows;
  @override
  Stream<Map<dynamic, dynamic>> get events => source.stream;
  @override
  Future<String?> readSecret(String key) async => null;
  @override
  Future<void> writeSecret(String key, String value) async {}
  @override
  Future<void> releaseHotspot() async {}
  @override
  Future<void> disconnect() async {}
}

class OccupiedCamera extends SonyBle {
  OccupiedCamera(super.platform) {
    slots = ['FTP1', 'Studio', '\u0000'];
  }
  int writes = 0;
  Object? apError;
  @override
  bool get paired => true;
  @override
  Future<void> configureAccessPoint({
    required String ssid,
    required String password,
  }) async {
    if (apError != null) throw apError!;
  }

  @override
  Future<void> configureFtp(SonyFtpSettings settings) async {
    writes++;
  }
}

class SheetConnection extends CameraSession {
  SheetConnection(TestPlatform platform)
    : this._(
        sessionParts(
          platform: platform,
          startReceiver: () async =>
              const ReceiverInfo('192.168.1.2', 2121, 'u', 'p'),
        ),
      );
  SheetConnection._(SessionParts p)
    : super(
        camera: p.camera,
        leases: p.leases,
        resolver: p.resolver,
        receiver: p.receiver,
        profiles: p.profiles,
      );
  bool enabled = false;
  int toggles = 0;
  bool fakePaired = false;
  final actions = <String>[];
  @override
  bool get paired => fakePaired;
  @override
  Future<void> connect(SonyDevice device, {bool restore = false}) async {
    actions.add('connect:$restore');
    selectedDevice = device;
    fakePaired = true;
    notifyListeners();
  }

  @override
  Future<void> connectAndReceive() async {
    actions.add('receive');
    enabled = true;
    notifyListeners();
  }

  @override
  bool get automaticReceiveEnabled => enabled;
  @override
  Future<void> setAutomaticReceive(bool value) async {
    enabled = value;
    toggles++;
    notifyListeners();
  }
}

void main() {
  testWidgets(
    'choosing a discovered camera pairs then enables the unified receiver workflow',
    (tester) async {
      final platform = SetupPlatform();
      final state = SheetConnection(platform)
        ..devices.add(const SonyDevice('id', 'ILCE-7RM5'));
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: SonySetupPage(connection: state),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('ILCE-7RM5'));
      await tester.pumpAndSettle();
      expect(state.actions, ['connect:false', 'receive']);
      expect(state.enabled, isTrue);
      await tester.pumpWidget(const SizedBox());
      state.dispose();
      await tester.pump();
      await platform.source.close();
    },
  );
  for (final brightness in Brightness.values) {
    testWidgets(
      'management uses shared controls and hides technical fields in $brightness',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final platform = SetupPlatform();
        final state = SheetConnection(platform);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(brightness),
            home: SonySetupPage(connection: state),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('自动收图'), findsOneWidget);
        expect(find.byType(DSwitch), findsOneWidget);
        expect(find.byType(SecondaryButton), findsOneWidget);
        expect(find.byType(FilledButton), findsNothing);
        expect(find.byType(Icon), findsNothing);
        expect(find.byKey(const ValueKey('sony-wifi-password')), findsNothing);
        expect(find.textContaining('接收地址'), findsNothing);
        expect(find.textContaining('相机直连'), findsNothing);
        await tester.tap(find.byKey(const ValueKey('sony-auto-receive')));
        await tester.pumpAndSettle();
        expect(state.enabled, isTrue);
        expect(state.toggles, 1);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        state.dispose();
        await tester.pump();
        await platform.source.close();
      },
    );
  }
  testWidgets(
    'a failed forced AP update removes the previous configuration success message',
    (tester) async {
      final platform = SetupPlatform();
      final camera = OccupiedCamera(platform)
        ..slots = ['Dapple']
        ..apError = SonyApConfigurationFailure(3, 4);
      final state =
          buildSession(
              platform: platform,
              controller: camera,
              automaticHotspot: false,
              startReceiver: () async =>
                  const ReceiverInfo('192.168.1.2', 2121, 'u', 'p'),
            )
            ..slot = 1
            ..ssid = 'wifi'
            ..configured = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(body: SonySetupPage(connection: state, isIOS: false)),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sony-details')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('sony-configure')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sony-configure')));
      await tester.pumpAndSettle();
      expect(state.configured, isFalse);
      expect(find.textContaining('连接信息已发给相机'), findsNothing);
      expect(find.textContaining('接入点已满'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      state.dispose();
      await tester.pump();
      await platform.source.close();
    },
  );
  testWidgets(
    'occupied slot requires a named confirmation and cancel preserves it',
    (tester) async {
      final platform = SetupPlatform();
      final camera = OccupiedCamera(platform);
      final state = buildSession(
        platform: platform,
        controller: camera,
        resolveCameraNetwork: () async =>
            const FixedRoute('192.168.1.5', '192.168.1.2'),
        automaticHotspot: false,
        startReceiver: () async =>
            const ReceiverInfo('192.168.1.2', 2121, 'dapple', 'password'),
      )..ssid = 'wifi';
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(body: SonySetupPage(connection: state, isIOS: false)),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sony-details')));
      await tester.pumpAndSettle();
      expect(find.textContaining('没有空闲'), findsOneWidget);
      await tester.ensureVisible(find.byType(DropdownButtonFormField<int>));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButtonFormField<int>));
      await tester.pumpAndSettle();
      expect(find.textContaining('服务器 3'), findsNothing);
      await tester.tap(find.text('服务器 2 · Studio').last);
      await tester.pumpAndSettle();
      expect(state.slot, 2);
      await tester.ensureVisible(find.byKey(const ValueKey('sony-configure')));
      await tester.tap(find.byKey(const ValueKey('sony-configure')));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.textContaining('服务器 2'), findsWidgets);
      expect(find.textContaining('Studio'), findsWidgets);
      expect(camera.writes, 0);
      await tester.tap(find.byKey(const ValueKey('sony-overwrite-cancel')));
      await tester.pumpAndSettle();
      expect(camera.writes, 0);
      await tester.tap(find.byKey(const ValueKey('sony-configure')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sony-overwrite-confirm')));
      await tester.pumpAndSettle();
      expect(camera.writes, 1);
      await tester.pumpWidget(const SizedBox());
      state.dispose();
      await tester.pump();
      await platform.source.close();
    },
  );
  testWidgets(
    'iPhone setup explains hotspot prerequisite and masks its password',
    (tester) async {
      final platform = SetupPlatform();
      final state = buildSession(
        platform: platform,
        automaticHotspot: false,
        startReceiver: () async =>
            const ReceiverInfo('192.168.1.2', 2121, 'dapple', 'password'),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: SonySetupPage(connection: state, isIOS: true),
        ),
      );
      await tester.pump();
      expect(find.text('相机'), findsOneWidget);
      expect(find.textContaining('个人热点'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('sony-details')));
      await tester.pumpAndSettle();
      expect(find.textContaining('个人热点'), findsOneWidget);
      final field = tester.widget<TextField>(
        find.byKey(const ValueKey('sony-wifi-password')),
      );
      expect(field.obscureText, isTrue);
      expect(find.byKey(const ValueKey('sony-scan')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      state.dispose();
      await tester.pump();
      await platform.source.close();
    },
  );
}
