import 'dart:async';

import 'package:dapple/camera/net/channel_call.dart';
import 'package:dapple/camera/net/local_network.dart';
import 'package:dapple/camera/net/network_platform.dart';
import 'package:dapple/camera/net/trace.dart';
import 'package:dapple/camera/net/wifi_lease.dart';
import 'package:flutter_test/flutter_test.dart';

class _Platform implements NetworkPlatform {
  final lostController = StreamController<NetworkLost>.broadcast();
  Completer<WifiJoin>? joinGate;
  Completer<void>? releaseGate;
  Object? releaseError;
  final releases = <String?>[];
  @override
  Stream<NetworkLost> get lost => lostController.stream;
  @override
  Future<List<LocalAddress>> addresses() async => const [];
  @override
  Future<HotspotInfo> createHotspot() => Future.error(UnimplementedError());
  @override
  Future<void> releaseHotspot() async {}
  @override
  Future<WifiJoin> joinCameraWifi({required String ssid, required String password, String? bssid}) =>
      joinGate?.future ??
      Future.value(const WifiJoin(leaseId: 'L1', ip: '192.168.122.2', iface: 'wlan0', cameraHost: '192.168.122.1'));
  @override
  Future<void> releaseCameraWifi({String? leaseId}) async {
    releases.add(leaseId);
    if (releaseError != null) throw releaseError!;
    await releaseGate?.future;
  }
}

void main() {
  final swallowed = <String>[];
  setUp(() {
    swallowed.clear();
    swallowedErrorHook = (where, e, st) => swallowed.add('$where: ${e.runtimeType}');
  });
  tearDown(() => swallowedErrorHook = null);

  test('a lease lost before it is adopted is refused', () async {
    final p = _Platform();
    final leases = WifiLeases(p);
    final owner = Object();
    leases.reserve(owner);
    final joined = await leases.join(ssid: 'a', password: 'b');
    p.lostController.add(NetworkLost('L1', 'gone'));
    await Future<void>.delayed(Duration.zero);
    expect(() => leases.adopt(owner, joined), throwsA(isA<LeaseFailure>()));
    await leases.release(owner);
    await leases.dispose();
  });

  test('a stuck native release times out, is logged, and the chain continues', () async {
    final p = _Platform()..releaseGate = Completer<void>();
    final leases = WifiLeases(p, releaseTimeout: const Duration(milliseconds: 50));
    final first = Object(), second = Object();
    leases.reserve(first);
    leases.adopt(first, await leases.join(ssid: 'a', password: 'b'));
    await leases.release(first); // returns after the timeout, does not hang
    expect(leases.inUse, isFalse);
    expect(swallowed.single, startsWith('WifiLeases.release'));
    expect(swallowed.single, contains('TimeoutException'));
    // The next owner is not blocked behind the stuck release.
    p.releaseGate = null;
    leases.reserve(second);
    await leases.settled;
    leases.adopt(second, await leases.join(ssid: 'a', password: 'b'));
    await leases.release(second);
    expect(p.releases, ['L1', 'L1']);
    await leases.dispose();
  });

  test('a failing release is logged and does not throw', () async {
    final p = _Platform()..releaseError = StateError('radio busy');
    final leases = WifiLeases(p);
    final owner = Object();
    leases.reserve(owner);
    await leases.release(owner);
    expect(swallowed.single, contains('StateError'));
    expect(leases.inUse, isFalse);
    await leases.dispose();
  });

  test('a join that never answers times out', () async {
    final p = _Platform()..joinGate = Completer<WifiJoin>();
    final leases = WifiLeases(p, joinTimeout: const Duration(milliseconds: 50));
    await expectLater(leases.join(ssid: 'a', password: 'b'), throwsA(isA<TimeoutException>()));
    await leases.dispose();
  });

  test('channelCall turns a missing reply into a TimeoutException naming the call', () async {
    await expectLater(
      channelCall<void>('net.probe', const Duration(milliseconds: 20), () => Completer<void>().future),
      throwsA(isA<TimeoutException>().having((e) => e.message, 'message', contains('net.probe'))),
    );
    expect(await channelCall('quick', const Duration(seconds: 1), () async => 7), 7);
  });
}
