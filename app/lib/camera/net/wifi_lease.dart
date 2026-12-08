import 'dart:async';
import 'dart:io';

import 'channel_call.dart';
import 'network_platform.dart';
import 'trace.dart';

class LeaseFailure implements Exception {
  const LeaseFailure(this.message);
  final String message;
  @override
  String toString() => 'LeaseFailure($message)';
}

/// A joined camera access point held for one owner.
class Lease {
  Lease({
    required this.id,
    required this.iface,
    required this.ip,
    required this.cameraHost,
    required Future<void> lost,
  }) : lost = lost.asStream();
  final String? id, iface, cameraHost;
  final String ip;

  /// Emits once if the platform drops the network under the lease.
  final Stream<void> lost;
}

/// Joining the camera's access point and the phone's own hotspot as leases.
/// At most one camera-network lease has an owner; releases are serialized so a
/// new join never races the previous release.
class WifiLeases {
  WifiLeases(
    this.platform, {
    this.joinTimeout = const Duration(seconds: 50),
    this.releaseTimeout = ChannelDeadlines.quick,
  }) {
    _sub = platform.lost.listen(_onLost);
  }
  final NetworkPlatform platform;

  /// How long a join may take / how long a release may block the next join.
  final Duration joinTimeout, releaseTimeout;
  late final StreamSubscription<NetworkLost> _sub;
  final _changes = StreamController<void>.broadcast();
  final _activeLost = StreamController<void>.broadcast();
  final Set<String> _lostIds = {};
  Object? _owner;
  String? _leaseId;
  Completer<void>? _lost;
  Future<void> _release = Future<void>.value();
  int _pending = 0;

  /// A camera-network owner exists or a release is still in flight.
  bool get inUse => _owner != null || _pending > 0;
  bool isOwner(Object owner) => identical(_owner, owner);
  Future<void> get settled => _release;
  Stream<void> get changes => _changes.stream;

  /// The active lease was lost while its owner still held it.
  Stream<void> get activeLost => _activeLost.stream;

  void _onLost(NetworkLost event) {
    if (_lostIds.length >= 16) _lostIds.remove(_lostIds.first);
    _lostIds.add(event.leaseId);
    if (event.leaseId == _leaseId && _lost?.isCompleted == false) {
      _lost!.complete();
      _activeLost.add(null);
    }
  }

  /// Marks [owner] before any platform work so [inUse] is true while the
  /// access point is still being prepared.
  void reserve(Object owner) => _owner = owner;

  Future<WifiJoin> join({
    required String ssid,
    required String password,
    String? bssid,
  }) => platform
      .joinCameraWifi(ssid: ssid, password: password, bssid: bssid)
      .timeout(joinTimeout);

  /// Validates a platform join and makes it the owner's active lease.
  Lease adopt(Object owner, WifiJoin joined) {
    final source = joined.ip;
    final ip = source == null ? null : InternetAddress.tryParse(source);
    if (ip == null ||
        ip.type != InternetAddressType.IPv4 ||
        ip.isLoopback ||
        ip.isLinkLocal ||
        ip.rawAddress[0] == 0 ||
        ip.rawAddress[0] >= 224) {
      throw const LeaseFailure('相机 Wi-Fi 尚未取得可用地址，请重新连接。');
    }
    _leaseId = joined.leaseId;
    if (_leaseId != null && _lostIds.contains(_leaseId)) {
      throw const LeaseFailure('相机 Wi-Fi 已断开，请重新连接。');
    }
    final lost = Completer<void>();
    _lost = lost;
    return Lease(
      id: _leaseId,
      iface: joined.iface,
      ip: source!,
      cameraHost: joined.cameraHost,
      lost: lost.future,
    );
  }

  Future<void> release(Object owner) async {
    if (!identical(_owner, owner)) return;
    final leaseId = _leaseId;
    _pending++;
    _owner = null;
    _leaseId = null;
    _lost = null;
    // A release that fails or hangs is logged and the chain goes on: the
    // next join must never wait for ever behind a stuck native release, and a
    // failing release must not hide the failure of whatever led to it.
    final releasing = _release
        .then((_) => platform.releaseCameraWifi(leaseId: leaseId).timeout(releaseTimeout))
        .catchError((Object e, StackTrace st) {
          traceSwallowed('WifiLeases.release', e, st);
        })
        .whenComplete(() {
          _pending--;
          if (!_changes.isClosed) _changes.add(null);
        });
    _release = releasing;
    await releasing;
  }

  Future<HotspotInfo> startHotspot() => platform.createHotspot();
  Future<void> releaseHotspot() => platform.releaseHotspot();

  Future<void> dispose() async {
    _owner = null;
    await _sub.cancel();
    await _changes.close();
    await _activeLost.close();
  }
}
