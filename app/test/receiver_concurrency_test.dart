import 'dart:async';

import 'package:dapple/camera/net/local_network.dart';
import 'package:dapple/camera/net/network_platform.dart';
import 'package:dapple/camera/receiver/ftp_backend.dart';
import 'package:dapple/camera/receiver/receiver.dart';
import 'package:dapple/services/ingest.dart';
import 'package:flutter_test/flutter_test.dart';

class _Backend implements FtpBackend {
  final log = <String>[];
  bool running = false, failStatus = false;
  int cleared = 0;
  Completer<void>? startGate, stopGate;
  final events$ = StreamController<FtpEvent>.broadcast();
  @override
  Future<void> start({required int port, required String user, required String pass}) async {
    log.add('start');
    await startGate?.future;
    running = true;
  }

  @override
  Future<void> stop() async {
    log.add('stop');
    await stopGate?.future;
    running = false;
  }

  @override
  Future<FtpStatus> status() async {
    if (failStatus) throw StateError('status gone');
    return FtpStatus(running: running);
  }

  @override
  Future<List<IncomingFile>> listInbox() async => const [];
  @override
  Stream<FtpEvent> get events => events$.stream;
  @override
  void clearError() => cleared++;
}

PhotoReceiver _receiver(_Backend b, {List<bool>? persisted}) => PhotoReceiver(
  backend: b,
  network: LocalNetwork(const DartNetworkPlatform()),
  credentials: () => const ReceiverCredentials(2121, 'u', 'p'),
  persistEnabled: (on) async => persisted?.add(on),
);

void main() {
  test('stop during start is not dropped: both complete, the camera ends stopped', () async {
    final b = _Backend()..startGate = Completer<void>();
    final r = _receiver(b);
    final started = r.setEnabled(true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final stopped = r.setEnabled(false);
    b.startGate!.complete();
    await Future.wait([started, stopped]);
    expect(b.log, ['start', 'stop']);
    expect(r.running, isFalse);
    expect(r.state.busy, isFalse);
  });

  test('requests coalesce to the latest intent', () async {
    final b = _Backend()..startGate = Completer<void>();
    final r = _receiver(b);
    final first = r.setEnabled(true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final all = [r.setEnabled(false), r.setEnabled(true), r.setEnabled(false)];
    b.startGate!.complete();
    await Future.wait([first, ...all]);
    expect(b.log, ['start', 'stop'], reason: 'on, then only the final off');
  });

  test('the remembered choice is not lost when intents coalesce', () async {
    final b = _Backend()..startGate = Completer<void>();
    final saved = <bool>[];
    final r = _receiver(b, persisted: saved);
    final first = r.setEnabled(true, persist: false);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final second = r.setEnabled(true); // the user turned it on
    final third = r.pause(); // then a transient pause
    b.startGate!.complete();
    await Future.wait([first, second, third]);
    expect(saved, [true]);
    expect(r.running, isFalse);
  });

  test('acquire waits for an in-flight stop and then starts', () async {
    final b = _Backend()
      ..running = true
      ..stopGate = Completer<void>();
    final r = _receiver(b);
    await r.refresh();
    expect(r.running, isTrue);
    final stopping = r.pause();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final info = r.acquire();
    b.stopGate!.complete();
    await stopping;
    final got = await info;
    expect(b.log, ['stop', 'start']);
    expect(got.newlyStarted, isTrue);
    expect(r.running, isTrue);
  });

  test('restart interleaved with acquire: one running receiver, nobody dropped', () async {
    final b = _Backend()..running = true;
    final r = _receiver(b);
    await r.refresh();
    final restarted = r.restart();
    final acquired = r.acquire();
    await Future.wait([restarted, acquired]);
    expect(b.log.where((e) => e == 'start').length, 1);
    expect((await acquired).newlyStarted, isFalse);
    expect(r.running, isTrue);
  });

  test('restart does not resurrect a receiver that is being turned off', () async {
    final b = _Backend()
      ..running = true
      ..stopGate = Completer<void>();
    final r = _receiver(b);
    await r.refresh();
    final off = r.setEnabled(false);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final restart = r.restart();
    b.stopGate!.complete();
    await Future.wait([off, restart]);
    expect(b.log, ['stop']);
    expect(r.running, isFalse);
  });

  test('refresh failure sets the error', () async {
    final b = _Backend()..failStatus = true;
    final r = _receiver(b);
    await r.refresh();
    expect(r.state.error, contains('status gone'));
  });

  test('clearError goes through the backend interface; events have one path', () async {
    final b = _Backend();
    final r = _receiver(b)..attach();
    final seen = <String>[];
    r.events.listen((e) => seen.add(e.type));
    b.events$.add(FtpEvent('state', running: true, error: 'x'));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(seen, ['state']);
    expect(r.events, isNotNull);
    r.clearError();
    expect(b.cleared, 1);
    expect(r.state.error, isNull);
  });
}
