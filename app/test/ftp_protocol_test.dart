import 'package:dapple/camera/receiver/ftp_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('FtpCommand.parse', () {
    test('verb is upper-cased, the argument keeps its case and inner spaces', () {
      final c = FtpCommand.parse('stor My Shot 01.ARW');
      expect(c.verb, 'STOR');
      expect(c.arg, 'My Shot 01.ARW');
    });
    test('no argument', () {
      final c = FtpCommand.parse('noop');
      expect((c.verb, c.arg), ('NOOP', ''));
    });
    test('trimArg drops the spaces after the verb only', () {
      expect(FtpCommand.parse('CWD   /a b', trimArg: true).arg, '/a b');
      expect(FtpCommand.parse('CWD   /a b').arg, '  /a b');
    });
  });

  group('ftpPassiveReply', () {
    test('PASV encodes address and port as bytes', () {
      expect(
        ftpPassiveReply(extended: false, address: '192.168.1.2', port: 50001),
        '227 Entering Passive Mode (192,168,1,2,195,81)',
      );
    });
    test('EPSV carries only the port', () {
      expect(ftpPassiveReply(extended: true, address: '192.168.1.2', port: 50001), '229 Entering Extended Passive Mode (|||50001|)');
    });
  });

  group('ftpPathSegments', () {
    test('relative and absolute arguments, dots and doubled slashes', () {
      expect(ftpPathSegments('/', 'DCIM/100MSDCF'), ['DCIM', '100MSDCF']);
      expect(ftpPathSegments('/DCIM', 'a//b/./c'), ['DCIM', 'a', 'b', 'c']);
      expect(ftpPathSegments('/DCIM', '/x'), ['x']);
      expect(ftpPathSegments('/', ''), isEmpty);
    });
    test('.. never leaves the root', () {
      expect(ftpPathSegments('/a/b', '../..'), isEmpty);
      expect(ftpPathSegments('/', '../../etc'), ['etc']);
    });
    test('hidden names, control characters and backslashes are refused', () {
      for (final bad in ['.hidden', 'a/.b', '/.x/y', 'a\b', 'a\u0000b', 'a\nb', '..hidden']) {
        expect(() => ftpPathSegments('/', bad), throwsFormatException, reason: bad);
      }
      expect(() => ftpPathSegments('/a/../.b', 'c'), throwsFormatException);
    });
    test('ftpVirtualPath joins back', () {
      expect(ftpVirtualPath(const []), '/');
      expect(ftpVirtualPath(const ['a', 'b']), '/a/b');
    });
  });
}
