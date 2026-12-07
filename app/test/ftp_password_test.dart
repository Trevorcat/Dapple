import 'package:dapple/camera/receiver/ftp_backend.dart';
import 'package:dapple/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('chosen FTP passwords preserve spaces, Unicode, short and empty values', () async {
    final app = AppState.demo();
    addTearDown(app.dispose);
    for (final value in ['1', ' a b ', '密码 123', '']) {
      await app.setFtpPassword(value);
      expect(app.settings.ftpPass, value);
    }
  });
  test('only characters that cannot be represented on the FTP command line are rejected', () {
    for (final value in ['123', '任意密码', r' !@#$ ', '']) {
      expect(ftpPasswordError(value), isNull);
    }
    for (final value in ['a\nb', 'a\rb', 'a\x00b']) {
      expect(ftpPasswordError(value), isNotNull);
    }
  });
}
