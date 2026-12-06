import 'dart:async';

import 'package:dapple/services/sony/sony_controller.dart';
import 'package:dapple/services/sony/sony_protocol.dart';
import 'package:dapple/state/sony_connection.dart';
import 'package:dapple/screens/home/sony_setup_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class SetupPlatform extends ChannelSonyCameraPlatform {
  final source = StreamController<Map<dynamic, dynamic>>.broadcast();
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

class OccupiedCamera extends SonyController {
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

void main() {
  testWidgets(
    'a failed forced AP update removes the previous configuration success message',
    (tester) async {
      final platform = SetupPlatform();
      final camera = OccupiedCamera(platform)
        ..slots = ['Dapple']
        ..apError = SonyApConfigurationFailure(3, 4);
      final state =
          SonyConnection(
              platform: platform,
              controller: camera,
              automaticHotspot: false,
              startReceiver: () async =>
                  const SonyReceiverInfo('192.168.1.2', 2121, 'u', 'p'),
            )
            ..slot = 1
            ..ssid = 'wifi'
            ..configured = true;
      await tester.pumpWidget(
        MaterialApp(home: SonySetupPage(connection: state, isIOS: false)),
      );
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
      final state = SonyConnection(
        platform: platform,
        controller: camera,
        automaticHotspot: false,
        startReceiver: () async =>
            const SonyReceiverInfo('192.168.1.2', 2121, 'dapple', 'password'),
      )..ssid = 'wifi';
      await tester.pumpWidget(
        MaterialApp(home: SonySetupPage(connection: state, isIOS: false)),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('没有空闲'), findsOneWidget);
      await tester.ensureVisible(find.byType(DropdownButtonFormField<int>));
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
      final state = SonyConnection(
        platform: platform,
        automaticHotspot: false,
        startReceiver: () async =>
            const SonyReceiverInfo('192.168.1.2', 2121, 'dapple', 'password'),
      );
      await tester.pumpWidget(
        MaterialApp(home: SonySetupPage(connection: state, isIOS: true)),
      );
      await tester.pump();
      expect(find.text('Sony α7R V'), findsOneWidget);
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
