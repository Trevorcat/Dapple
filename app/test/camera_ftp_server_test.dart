import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dapple/camera/receiver/camera_ftp_server.dart';
import 'package:flutter_test/flutter_test.dart';

class _Client {
  _Client(this.socket) : lines = StreamIterator(socket.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()));
  final Socket socket;
  final StreamIterator<String> lines;
  Future<String> response(int code) async {
    expect(await lines.moveNext().timeout(const Duration(seconds: 5)), isTrue);
    expect(lines.current, startsWith('$code '));
    return lines.current;
  }

  Future<String> send(String command, int code) {
    socket.write('$command\r\n');
    return response(code);
  }

  Future<Socket> data({bool extended = false}) async {
    final text = await send(extended ? 'EPSV' : 'PASV', extended ? 229 : 227);
    final nums = RegExp(r'\d+').allMatches(text.split('(').last).map((m) => int.parse(m.group(0)!)).toList();
    return Socket.connect(InternetAddress.loopbackIPv4, extended ? nums.single : nums[4] * 256 + nums[5]);
  }

  Future<void> login() async {
    await send('USER camera', 331);
    await send('PASS pass', 230);
  }

  Future<void> upload(String name, List<int> bytes, {bool append = false}) async {
    final s = await data();
    await send('${append ? "APPE" : "STOR"} $name', 150);
    s.add(bytes);
    await s.close();
    await s.drain<void>();
    await response(226);
  }
}

void main() {
  late Directory temp, root;
  late CameraFtpServer server;
  late int port;
  late List<_Client> clients;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('dapple-camera-');
    root = Directory('${temp.path}/inbox');
    server = CameraFtpServer(() async => root, receipts: File('${temp.path}/receipts'), bindAddress: InternetAddress.loopbackIPv4);
    await server.start(port: 0, user: 'camera', pass: 'pass');
    port = (await server.status()).port;
    clients = [];
  });
  tearDown(() async {
    for (final c in clients) {
      c.socket.destroy();
    }
    await server.stop();
    await temp.delete(recursive: true);
  });
  Future<_Client> connect() async {
    final c = _Client(await Socket.connect(InternetAddress.loopbackIPv4, port));
    clients.add(c);
    await c.response(220);
    return c;
  }

  test('authenticates, creates camera folders and lists two clients’ complete originals', () async {
    final a = await connect(), b = await connect();
    await a.send('USER camera', 331);
    await a.send('PASS wrong', 530);
    expect((await server.status()).error, '相机登录失败：用户名或密码不对');
    server.clearError();
    expect((await server.status()).error, isNull);
    await a.send('MKD bad', 530);
    await Future.wait([a.login(), b.login()]);
    expect((await server.status()).clients, 2);
    await a.send('MKD DCIM', 257);
    await Future.wait([a.send('CWD DCIM', 250), b.send('CWD DCIM', 250)]);
    await Future.wait([
      a.upload('a.ARW', [1, 2, 3]),
      b.upload('b.jpg', [4, 5]),
    ]);
    expect((await server.listInbox()).map((f) => f.name), unorderedEquals(['a.ARW', 'b.jpg']));
    final data = await a.data(extended: true);
    await a.send('NLST', 150);
    final names = await data.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).toList();
    data.destroy();
    expect(names, unorderedEquals(['a.ARW', 'b.jpg']));
    await a.response(226);
    await a.send('DELE a.ARW', 550);
    await a.send('STOR a.ARW', 553);
    await a.send('RNFR a.ARW', 550);
    await a.send('CDUP', 250);
    await a.send('CWD ../..', 250);
    expect(await a.send('PWD', 257), contains('"/"'));
    await a.send('QUIT', 221);
  });
  test('abandoned data stays private and resumes using SIZE, REST and APPE', () async {
    final a = await connect();
    await a.login();
    final s = await a.data();
    final progress = server.events.firstWhere((e) => e.type == 'progress');
    final failed = server.events.firstWhere((e) => e.type == 'failed');
    await a.send('STOR pair.CR3', 150);
    s.add([1, 2, 3]);
    await s.flush();
    await progress;
    expect(await server.listInbox(), isEmpty);
    expect(await File('${root.path}/pair.CR3').exists(), isFalse);
    a.socket.destroy();
    await failed.timeout(const Duration(seconds: 5));
    s.destroy();
    final b = await connect();
    await b.login();
    await b.send('MKD other', 257);
    await b.upload('other/pair.CR3', [9]);
    expect((await server.status()).error, '传输中断，等相机续传');
    expect(await b.send('SIZE pair.CR3', 213), endsWith(' 3'));
    await b.send('REST 3', 350);
    await b.upload('pair.CR3', [4, 5, 6], append: true);
    expect(await File('${root.path}/pair.CR3').readAsBytes(), [1, 2, 3, 4, 5, 6]);
    final published = await File('${root.path}/pair.CR3').resolveSymbolicLinks();
    expect((await server.listInbox()).singleWhere((f) => f.path == published).size, 6);
    expect((await server.status()).error, isNull);
  });
  test('reports an occupied port in Chinese', () async {
    final other = CameraFtpServer(() async => root, receipts: File('${temp.path}/other-receipts'), bindAddress: InternetAddress.loopbackIPv4);
    await expectLater(other.start(port: port, user: 'camera', pass: 'pass'), throwsA(isA<SocketException>()));
    expect((await other.status()).error, '端口被占用，换一个端口');
  });
  test('handles a declared short upload and publishes a client-owned temporary name', () async {
    final c = await connect();
    await c.login();
    await c.send('ALLO 9', 200);
    final s = await c.data();
    await c.send('STOR short.jpg', 150);
    s.add([1]);
    await s.close();
    await s.drain<void>();
    await c.response(426);
    expect(await server.listInbox(), isEmpty);
    await c.send('DELE short.jpg', 250);
    await c.upload('shot.tmp', [7, 8]);
    await c.send('RNFR shot.tmp', 350);
    await c.send('RNTO shot.NEF', 250);
    expect((await server.listInbox()).single.name, 'shot.NEF');
  });
}
