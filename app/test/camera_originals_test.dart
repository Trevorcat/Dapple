import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dapple/camera/receiver/foreground_ftp.dart';
import 'package:dapple/services/ftp_ingest.dart';
import 'package:dapple/services/originals_layout.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('dapple-originals-');
  });
  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  test('camera PASV uploads publish complete bytes, preserve collisions and scan beyond 100 files', () async {
    final ftp = ForegroundFtp(() async => tmp);
    await ftp.start(port: 0, user: 'camera', pass: 'test');
    addTearDown(ftp.stop);
    final port = (await ftp.status()).port;
    final client = await Socket.connect(InternetAddress.loopbackIPv4, port);
    addTearDown(client.destroy);
    final replies = StreamIterator(
      client
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter()),
    );
    Future<String> reply(int expected) async {
      expect(
        await replies.moveNext().timeout(const Duration(seconds: 4)),
        isTrue,
      );
      expect(replies.current, startsWith(expected.toString()));
      return replies.current;
    }

    Future<String> command(String line, int expected) async {
      client.write('$line\r\n');
      return reply(expected);
    }

    await reply(220);
    await command('STOR camera.ARW', 530);
    await command('USER camera', 331);
    await command('PASS test', 230);
    var completed = 0;
    for (final bytes in [
      [0, 1, 2, 255],
      [4, 5, 6],
      <int>[],
    ]) {
      late final int dataPort;
      if (completed == 0) {
        final endpoint = await command('PASV', 227);
        final parts = RegExp(r'\(([^)]+)\)')
            .firstMatch(endpoint)![1]!
            .split(',');
        dataPort = int.parse(parts[4]) * 256 + int.parse(parts[5]);
      } else {
        final endpoint = await command('EPSV', 229);
        dataPort = int.parse(
          RegExp(r'\|\|\|(\d+)\|').firstMatch(endpoint)![1]!,
        );
      }
      final data = await Socket.connect(InternetAddress.loopbackIPv4, dataPort);
      await command('STOR camera.ARW', 150);
      expect(await ftp.listInbox(), hasLength(completed));
      data.add(bytes);
      await data.flush();
      await data.close();
      await reply(bytes.isEmpty ? 550 : 226);
      if (bytes.isNotEmpty) completed++;
      data.destroy();
    }
    expect(File(p.join(tmp.path, 'camera.ARW')).readAsBytesSync(), [
      0,
      1,
      2,
      255,
    ]);
    expect(File(p.join(tmp.path, 'camera_1.ARW')).readAsBytesSync(), [4, 5, 6]);
    for (var i = 0; i < 101; i++) {
      File(p.join(tmp.path, 'shot_$i.JPG')).writeAsBytesSync([i]);
    }
    expect(await FtpIngestSource(ftp).scan(), hasLength(103));
    expect(await FtpIngestSource(ftp).scan(limit: 8), hasLength(8));
    await command('QUIT', 221);
    await replies.cancel();
  });

  test('iOS upgrade relocates private state, original paths and preview references on repeated launches', () async {
    final docs = Directory(p.join(tmp.path, 'Documents'))..createSync();
    final support = Directory(p.join(tmp.path, 'support'));
    final cache = Directory(p.join(tmp.path, 'cache'))..createSync();
    final raw = File(p.join(docs.path, 'inbox', 'a.ARW'))
      ..createSync(recursive: true)
      ..writeAsBytesSync([1, 2, 3]);
    final preview = File(p.join(docs.path, 'previews', 'a.jpg'))
      ..createSync(recursive: true)
      ..writeAsBytesSync([4]);
    // iOS persists POSIX paths even if this portable regression runs on Windows.
    final metadata = File(p.join(docs.path, 'library2.json'));
    metadata.writeAsStringSync(
      jsonEncode([
        {
          'id': 'usb:1',
          'path': '/old/uuid/Documents/inbox/a.ARW',
          'previewPath': '/old/uuid/Documents/previews/a.jpg',
        },
      ]),
    );
    for (var i = 0; i < 2; i++) {
      await prepareIosOriginals(docs, support, cache);
    }
    final row = (jsonDecode(
      File(p.join(support.path, 'library2.json')).readAsStringSync(),
    ) as List).single;
    expect(File(row['path'] as String).readAsBytesSync(), [1, 2, 3]);
    expect(File(row['previewPath'] as String).readAsBytesSync(), [4]);
    expect([raw, preview, metadata].any((f) => f.existsSync()), isFalse);
  });

  test('Android persists old edits and both public URIs before retiring private files', () async {
    final legacy = Directory(p.join(tmp.path, 'ftp_inbox'))..createSync();
    final public = Directory(p.join(tmp.path, 'Originals'))..createSync();
    final lib = File(p.join(tmp.path, 'library.json'));
    final migrated = [
      for (final ext in ['ARW', 'JPG'])
        {
          'old': (File(
            p.join(legacy.path, 'a.$ext'),
          )..writeAsBytesSync([1, 2, 3])).path,
          'path': (File(
            p.join(public.path, 'a.$ext'),
          )..writeAsBytesSync([1, 2, 3])).path,
          'name': 'a.$ext',
          'uri': 'content://media/$ext',
          'size': 3,
        },
    ];
    lib.writeAsStringSync('invalid');
    await expectLater(
      relinkAndroidOriginals(lib, migrated, legacy),
      throwsFormatException,
    );
    expect(legacy.listSync(), hasLength(2));
    lib.writeAsStringSync(
      jsonEncode([
        {
          'id': 'ftp:a.ARW',
          'path': migrated[0]['old'],
          'previewPath': migrated[1]['old'],
          'pairedJpeg': migrated[1]['old'],
          'edit': {'ev': 1},
        },
      ]),
    );
    await relinkAndroidOriginals(lib, migrated, legacy);
    await relinkAndroidOriginals(lib, migrated, legacy);
    final row = (jsonDecode(lib.readAsStringSync()) as List).single;
    expect(row['id'], 'ftp:a.ARW');
    expect(row['edit'], {'ev': 1});
    expect(row['uri'], migrated[0]['uri']);
    expect(row['pairedJpegUri'], migrated[1]['uri']);
    expect(row['pairedJpeg'], migrated[1]['path']);
    expect(row['previewPath'], migrated[1]['path']);
    expect(legacy.listSync(), isEmpty);
  });
}
