import 'package:dapple/services/ftp_ingest.dart';
import 'package:dapple/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
