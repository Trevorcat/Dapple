import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'sony_controller.dart';
import 'sony_discovery.dart';

enum SonyRouteSource { manual, savedHost, ssdp }

class SonyCameraRoute {
  const SonyCameraRoute({
    required this.cameraHost,
    required this.localAddress,
    required this.descriptionUrl,
    required this.source,
    this.udn,
  });
  final String cameraHost, localAddress;
  final Uri descriptionUrl;
  final String? udn;
  final SonyRouteSource source;
}

class SonyNetworkFailure implements Exception {
  const SonyNetworkFailure({required this.stage, required this.reason});
  final String stage, reason;
  @override
  String toString() => 'SonyNetworkFailure(stage=$stage, reason=$reason)';
}

abstract class SonyNetworkPorts {
  Future<List<String>> wifiAddresses();
  Future<String?> savedCameraHost();
  Future<void> remember(SonyCameraRoute route);
  Future<String> httpGet(Uri url);
  void trace(String stage, [String detail]);
}

/// Persistence is supplied by the owner; the fallback remembers in this instance.
class SonyDefaultNetworkPorts implements SonyNetworkPorts {
  SonyDefaultNetworkPorts({
    this.loadSavedHost,
    this.rememberRoute,
    this.timeout = const Duration(seconds: 5),
  });
  final Future<String?> Function()? loadSavedHost;
  final Future<void> Function(SonyCameraRoute)? rememberRoute;
  final Duration timeout;
  String? _lastHost;
  @override
  Future<List<String>> wifiAddresses() => sonyWifiAddresses();
  @override
  Future<String?> savedCameraHost() async =>
      loadSavedHost == null ? _lastHost : await loadSavedHost!();
  @override
  Future<void> remember(SonyCameraRoute route) async {
    await rememberRoute?.call(route);
    _lastHost = route.cameraHost;
  }
  @override
  Future<String> httpGet(Uri url) =>
      sonyDescriptionHttpGet(url, timeout: timeout, trace: trace);
  @override
  void trace(String stage, [String detail = '']) =>
      debugPrint('SonyNetwork stage=$stage${detail.isEmpty ? '' : ' $detail'}');
}

/// Validated policy chain: manual, saved HTTP host, then per-interface SSDP.
class SonyNetworkService {
  SonyNetworkService({SonyNetworkPorts? ports, SonySsdpDiscovery? discovery})
      : ports = ports ?? SonyDefaultNetworkPorts() {
    this.discovery = discovery ?? SonySsdpDiscovery(
      httpGet: this.ports.httpGet, trace: this.ports.trace);
  }
  final SonyNetworkPorts ports;
  late final SonySsdpDiscovery discovery;

  /// Addresses this device currently holds, in preference order. Used by the
  /// setup flow before any identity-verified camera route exists.
  Future<List<String>> localAddresses() => ports.wifiAddresses();

  /// Re-select only the phone side of an already identity-verified route.
  Future<SonyCameraRoute> refreshLocalAddress(SonyCameraRoute route,
      {List<String>? localAddresses}) async {
    final local = SonyDiscovery.preferredLocalAddress(
        localAddresses ?? await ports.wifiAddresses(), route.cameraHost);
    if (local == null) {
      throw const SonyNetworkFailure(
          stage: 'local_address', reason: 'local_address_unavailable');
    }
    return SonyCameraRoute(cameraHost: route.cameraHost, localAddress: local,
        descriptionUrl: route.descriptionUrl, udn: route.udn, source: route.source);
  }

  Future<SonyCameraRoute> resolve({String? manualHost, String? expectedUdn,
      bool refresh = false, void Function()? checkValid,
      SonyDiscoveryCancellation? cancellation}) async {
    if (manualHost != null && !sonyUsableIpv4(manualHost)) {
      ports.trace('manual', 'reason=invalid_host');
      throw const SonyNetworkFailure(stage: 'manual', reason: 'invalid_host');
    }
    List<String>? addresses;
    Future<List<String>> locals() async => addresses ??= await ports.wifiAddresses();

    Future<SonyCameraRoute> remember(SonyCameraRoute route) async {
      // The owner must still own this device/generation at the commit boundary.
      checkValid?.call();
      try {
        await ports.remember(route);
      } catch (error) {
        ports.trace('remember', 'reason=${sonyNetworkReason(error)}');
        throw SonyNetworkFailure(
          stage: switch (route.source) {
            SonyRouteSource.manual => 'manual',
            SonyRouteSource.savedHost => 'saved_host',
            SonyRouteSource.ssdp => 'ssdp',
          },
          reason: 'persistence_failed',
        );
      }
      return route;
    }

    Future<SonyCameraRoute> httpRoute(String host, SonyRouteSource source) async {
      if (!sonyUsableIpv4(host)) {
        throw const SonyNetworkFailure(stage: 'saved_host', reason: 'invalid_host');
      }
      final url = Uri(scheme: 'http', host: host, port: 64321, path: '/dd.xml');
      SonyDescription.localUrl(url, url.toString());
      final xml = await ports.httpGet(url).timeout(const Duration(seconds: 5));
      if (utf8.encode(xml).length > 1024 * 1024) {
        throw const FormatException('Discovery description limit');
      }
      SonyDescription.parse(url, xml);
      final udn = SonyDescription.tag(xml, 'UDN');
      if (expectedUdn != null && udn?.toLowerCase() != expectedUdn.toLowerCase()) {
        throw const FormatException('UDN mismatch');
      }
      final local = SonyDiscovery.preferredLocalAddress(await locals(), host);
      if (local == null) throw const FormatException('Local address unavailable');
      return SonyCameraRoute(cameraHost: host, localAddress: local,
          descriptionUrl: url, udn: udn, source: source);
    }

    void failed(String stage, Object error) => ports.trace(stage,
        'reason=${error is SonyNetworkFailure ? error.reason : sonyNetworkReason(error)}');

    if (manualHost != null) {
      ports.trace('manual', 'result=trying');
      SonyCameraRoute? route;
      try {
        route = await httpRoute(manualHost, SonyRouteSource.manual);
      } catch (error) {
        failed('manual', error);
      }
      if (route != null) {
        ports.trace('manual', 'result=accepted');
        return remember(route);
      }
    }
    // Refresh discards the saved-host fast path; an explicit manual host wins.
    if (!refresh) {
      SonyCameraRoute? route;
      try {
        final saved = await ports.savedCameraHost();
        if (saved != null && saved.isNotEmpty) {
          ports.trace('saved_host', 'result=trying');
          route = await httpRoute(saved, SonyRouteSource.savedHost);
        } else {
          ports.trace('saved_host', 'result=absent');
        }
      } catch (error) {
        failed('saved_host', error);
      }
      if (route != null) {
        ports.trace('saved_host', 'result=accepted');
        return remember(route);
      }
    } else {
      ports.trace('saved_host', 'result=refresh_skipped');
    }
    ports.trace('ssdp', 'result=trying');
    SonyCameraRoute route;
    try {
      final candidates = await locals();
      final result = await discovery.find(localAddresses: candidates,
          expectedUdn: expectedUdn, cancellation: cancellation);
      final local = SonyDiscovery.preferredLocalAddress(candidates, result.cameraHost);
      SonyDescription.localUrl(Uri.parse('http://${result.cameraHost}/'),
          result.descriptionUrl.toString());
      if (local == null || local != result.localAddress) {
        throw const FormatException('Local address unavailable');
      }
      if (expectedUdn != null && result.udn?.toLowerCase() != expectedUdn.toLowerCase()) {
        throw const FormatException('UDN mismatch');
      }
      route = SonyCameraRoute(cameraHost: result.cameraHost,
          localAddress: local, descriptionUrl: result.descriptionUrl,
          udn: result.udn, source: SonyRouteSource.ssdp);
    } catch (error) {
      failed('ssdp', error);
      throw SonyNetworkFailure(stage: 'ssdp', reason: sonyNetworkReason(error));
    }
    ports.trace('ssdp', 'result=accepted');
    return remember(route);
  }
}

/// Legacy route shape consumed by connection and FTP workflows.
class SonyCameraNetwork {
  const SonyCameraNetwork(this.cameraHost, this.sourceAddress, {this.descriptionUrl});
  final String cameraHost, sourceAddress;
  final Uri? descriptionUrl;
}

/// BLE preparation and the public API remain compatible with existing callers.
class SonyNetworkResolver {
  SonyNetworkResolver(this.camera, {SonyDiscovery? discovery})
      : discovery = discovery ?? SonyDiscovery();
  final SonyController camera;
  final SonyDiscovery discovery;
  late final SonyNetworkService _service = SonyNetworkService(
      discovery: _LegacySsdpDiscovery(discovery));

  Future<SonyCameraNetwork> resolve() async {
    final uuid = await camera.readCameraUuid();
    await camera.prepareRemoteControl();
    final route = await _service.resolve(expectedUdn: uuid);
    return SonyCameraNetwork(route.cameraHost, route.localAddress,
        descriptionUrl: route.descriptionUrl);
  }
}

class _LegacySsdpDiscovery extends SonySsdpDiscovery {
  _LegacySsdpDiscovery(this.legacy);
  final SonyDiscovery legacy;
  @override
  Future<SonySsdpResult> find({required List<String> localAddresses,
      String? unicastHost, String? expectedUdn,
      SonyDiscoveryCancellation? cancellation}) async {
    String? peer, local;
    final url = await legacy.find(cameraHost: unicastHost, expectedUuid: expectedUdn,
      cancellation: cancellation,
      onReachable: (host, source) { peer = host; local = source; });
    if (peer == null || local == null) {
      throw const FormatException('Local address unavailable');
    }
    return SonySsdpResult(cameraHost: peer!, localAddress: local!,
        descriptionUrl: url, udn: expectedUdn);
  }
}
