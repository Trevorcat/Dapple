import 'package:dapple/screens/home/import_flow.dart';
import 'package:dapple/screens/home/conn_card.dart';import 'package:dapple/camera/receiver/ftp_backend.dart';
import 'package:dapple/camera/session/camera_session.dart';
import 'package:dapple/state/app_state.dart';
import 'package:dapple/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/camera/net/local_network.dart';

import 'support/camera_fakes.dart';
import 'support/harness.dart';

/// A demo app whose camera session (default Sony driver) provides the guide.
class _App extends AppState {
  _App(this.session) : super.demo();
  final CameraSession session;
  @override
  CameraSession? get cameraOrNull => session;
}

class _Platform extends TestPlatform {}

void main() {
  testWidgets(
    'enabled connection card opens credentials, copies exact address and updates received count',
    (t) async {
      useWindow(t, const Size(360, 780));
      final app = AppState.demo();
      app.settings.ftpEnabled = true;
      app.ftpRunning = true;
      app.ftpReceived = 7;
      app.ftpAddresses = [LocalAddress('ap0', '192.168.43.1', hotspot: true)];
      String? copied;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await t.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(body: ConnCard(app: app)),
        ),
      );
      await t.tap(find.byKey(const ValueKey('conn-card-tap')));
      await t.pumpAndSettle();
      expect(find.text('本次已接收 0 张'), findsOneWidget);
      final copyAddress = find.text('复制地址');
      await t.ensureVisible(copyAddress);
      await t.tap(copyAddress);
      await t.pump();
      expect(copied, '192.168.43.1');
      app.ftpReceived = 10;
      app.ftpClients = 1;
      app.changed();
      await t.pump();
      expect(find.text('本次已接收 3 张'), findsOneWidget);
      expect(find.text('相机已连接，等待发送'), findsNothing);
      app.simulateFtpEventForTest(FtpEvent('authenticated', peer: '192.168.43.2'));
      await t.pump();
      expect(find.text('相机已连接，等待发送'), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      app.dispose();
    },
  );
  for (final variant in [
    (const Size(320, 740), 1.0),
    (const Size(320, 740), 2.0),
    (const Size(805, 351), 1.5),
  ]) {
    testWidgets('wireless import is reachable and scrolls at $variant', (
      t,
    ) async {
      useWindow(t, variant.$1);
      final app = _App(buildSession(platform: _Platform()));
      await t.pumpWidget(
        MaterialApp(
          theme: buildTheme(Brightness.light),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(variant.$2)),
            child: child!,
          ),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => importMenu(context, app),
                child: const Text('导入'),
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('导入'));
      await t.pumpAndSettle();
      final wireless = find.byKey(const ValueKey('import-wireless'));
      expect(wireless, findsOneWidget);
      await t.tap(wireless);
      await t.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('wireless-import-sheet')),
        findsOneWidget,
      );
      final start = find.byKey(const ValueKey('wireless-start'));
      await t.ensureVisible(start);
      await t.tap(start);
      await t.pumpAndSettle();
      expect(app.ftpRunning, isTrue);
      expect(app.settings.ftpEnabled, isTrue);
      final guide = find.byKey(const ValueKey('wireless-camera-steps'));
      await t.ensureVisible(guide);
      expect(find.textContaining('仅未传输'), findsWidgets);
      expect(find.textContaining('不支持远程浏览'), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      app.dispose();
    });
  }
}
