import 'package:dapple/camera/receiver/ftp_backend.dart';
import 'package:dapple/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    for (final channel in [
      'dapple/sony',
      'dapple/net',
      'dapple/net_events',
      'dapple/sony_events',
      'dapple/ftp_events',
    ]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannel(channel), (_) async => null);
    }
  });
  test(
    'temporary viewfinder pause preserves automatic receive preference',
    () async {
      final app = AppState.demo();
      addTearDown(app.dispose);
      app.settings.ftpEnabled = true;
      app.ftpRunning = true;
      await app.receiver.pause();
      expect(app.ftpRunning, isFalse);
      expect(app.settings.ftpEnabled, isTrue);
      await app.receiver.setEnabled(false);
      expect(app.settings.ftpEnabled, isFalse);
    },
  );
  test('authentication is independent of TCP connection count', () {
    final app = AppState.demo();
    addTearDown(app.dispose);
    app.simulateFtpEventForTest(FtpEvent('clients', count: 1));
    expect(app.ftpAuthenticated, 0);
    app.simulateFtpEventForTest(FtpEvent('authenticated', peer: '192.168.1.5'));
    expect(app.ftpAuthenticated, 1);
    expect(app.ftpPeers, contains('192.168.1.5'));
    app.simulateFtpEventForTest(
      FtpEvent('clientDisconnected', peer: '192.168.1.5'),
    );
    expect(app.ftpAuthenticated, 0);
  });
}
