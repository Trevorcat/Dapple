import 'dart:async';
import 'dart:io';

import 'network_platform.dart';

/// A local address of this device (Wi-Fi client, hotspot, Ethernet).
class LocalAddress {
  LocalAddress(this.iface, this.ip, {this.hotspot});
  final String iface;
  final String ip;
  final bool? hotspot;

  /// Interfaces that are the phone's own hotspot.
  bool get isHotspot =>
      hotspot ??
      (iface.startsWith('ap') ||
          iface.startsWith('swlan') ||
          iface.startsWith('softap'));

  /// A LAN interface with a routable, non-link-local IPv4 address (no cellular,
  /// VPN or loopback).
  bool get isUsable {
    if (!isHotspot &&
        !iface.startsWith('wlan') &&
        !iface.startsWith('wifi') &&
        !iface.startsWith('eth') &&
        !iface.startsWith('en') &&
        !iface.startsWith('bridge')) {
      return false;
    }
    final address = InternetAddress.tryParse(ip);
    if (address == null ||
        address.type != InternetAddressType.IPv4 ||
        address.isLoopback ||
        address.isLinkLocal) {
      return false;
    }
    return address.rawAddress.first > 0 && address.rawAddress.first < 224;
  }
}

/// Strict IPv4 host validation shared by routing, discovery and the receiver.
bool usableIpv4(String value, {bool allowLoopback = false}) {
  if (!RegExp(r'^(0|[1-9]\d{0,2})(\.(0|[1-9]\d{0,2})){3}$').hasMatch(value)) {
    return false;
  }
  final ip = InternetAddress.tryParse(value);
  return ip != null &&
      ip.type == InternetAddressType.IPv4 &&
      ip.rawAddress[0] > 0 &&
      ip.rawAddress[0] < 224 &&
      !ip.isLinkLocal &&
      (allowLoopback || !ip.isLoopback) &&
      ip.rawAddress[3] != 255;
}

/// The one local address that shares [peer]'s /24, or null when it is missing
/// or ambiguous. The peer's own address is never a local address.
String? addressOnSubnet(List<String> candidates, String peer) {
  if (!usableIpv4(peer)) return null;
  final prefix = peer.substring(0, peer.lastIndexOf('.') + 1);
  final matches = candidates
      .where((local) =>
          usableIpv4(local) && local != peer && local.startsWith(prefix))
      .toSet();
  return matches.length == 1 ? matches.single : null;
}

/// Best address to show first: a hotspot interface when the phone is the access
/// point, else Wi-Fi.
LocalAddress? preferredAddress(List<LocalAddress> l) =>
    LocalNetwork.rank(l).firstOrNull;

/// The single source of this device's local interfaces and addresses, used by
/// the photo receiver and by camera routing alike.
class LocalNetwork {
  LocalNetwork(this.platform);
  final NetworkPlatform platform;
  final _changes = StreamController<void>.broadcast();

  /// Fires when this device's addresses may have changed.
  Stream<void> get changes => _changes.stream;
  void notifyChanged() {
    if (!_changes.isClosed) _changes.add(null);
  }

  /// Usable addresses, hotspot interfaces first.
  static List<LocalAddress> rank(List<LocalAddress> all) {
    final usable = all.where((a) => a.isUsable).toList()
      ..sort((a, b) {
        final priority = (a.isHotspot ? 0 : 1).compareTo(b.isHotspot ? 0 : 1);
        if (priority != 0) return priority;
        final iface = a.iface.compareTo(b.iface);
        return iface != 0 ? iface : a.ip.compareTo(b.ip);
      });
    return usable;
  }

  Future<List<LocalAddress>> addresses() async =>
      rank(await platform.addresses());

  /// Distinct IPv4 strings of [addresses], in rank order.
  Future<List<String>> ips() async => <String>{
    for (final a in await addresses())
      if (usableIpv4(a.ip)) a.ip,
  }.toList();

  Future<void> dispose() => _changes.close();
}
