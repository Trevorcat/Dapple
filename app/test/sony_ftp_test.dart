import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:dapple/camera/receiver/local_ftp_backend.dart';

void main() {
  test(
    'FTP authenticates literally and publishes only completed passive uploads',
    () async {
      final root = await Directory.systemTemp.createTemp('sony-ftp');
      final ftp = LocalFtpBackend(root: root, maxUploadBytes: 3);
      final events = [];
      final sub = ftp.events.listen(events.add);
      await ftp.start(port: 0, user: 'dapple', pass: ' secret ');
      final socket = await Socket.connect(
        '127.0.0.1',
        (await ftp.status()).port,
      );
      final lines = StreamIterator(
        socket
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter()),
      );
      Future<String> reply() async {
        expect(await lines.moveNext(), true);
        return lines.current;
      }

      Future<String> command(String c) async {
        socket.write('$c\r\n');
        return reply();
      }

      expect(await reply(), startsWith('220'));
      expect(await command('USER dapple'), startsWith('331'));
      expect(await command('PASS secret'), startsWith('530'));
      expect(await command('PASS  secret '), startsWith('230'));
      expect((await ftp.status()).authenticated, 1);
      final epsv = await command('EPSV');
      final port = int.parse(
        RegExp(r'\|\|\|(\d+)\|').firstMatch(epsv)!.group(1)!,
      );
      final data = await Socket.connect('127.0.0.1', port);
      expect(await command('STOR ../bad.jpg'), startsWith('550'));
      expect(await command('STOR DSC001.JPG'), startsWith('150'));
      expect(await ftp.listInbox(), isEmpty);
      data.add([1, 2, 3]);
      await data.flush();
      await data.close();
      expect(await reply(), startsWith('226'));
      expect((await ftp.listInbox()).single.size, 3);
      expect(
        events.any((e) => e.type == 'authenticated' && e.peer == '127.0.0.1'),
        true,
      );
      final second = await command('EPSV');
      final secondPort = int.parse(
        RegExp(r'\|\|\|(\d+)\|').firstMatch(second)!.group(1)!,
      );
      final oversized = await Socket.connect('127.0.0.1', secondPort);
      expect(await command('STOR too-large.JPG'), startsWith('150'));
      oversized.add([1, 2, 3, 4]);
      await oversized.flush();
      await oversized.close();
      expect(await reply(), startsWith('426'));
      expect((await ftp.listInbox()).length, 1);
      expect(
        (await root.list().toList()).where((e) => e.path.endsWith('.part')),
        isEmpty,
      );
      socket.destroy();
      await lines.cancel();
      await ftp.stop();
      await sub.cancel();
      await root.delete(recursive: true);
    },
  );
}
