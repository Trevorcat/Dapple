import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'cancellation.dart';
import 'local_network.dart';
import 'ssdp.dart';
import 'upnp_xml.dart';

enum RouteSource { manual, savedHost, ssdp }

/// A verified route to the camera: its address, this device's address on the
/// same sub-network, and the UPnP description that proved its identity.
class CameraRoute {
  const CameraRoute({
    required this.cameraHost,
    required this.localAddress,
    required this.descriptionUrl,
    required this.source,
    this.udn,
    this.driverId,
  });
  final String cameraHost, localAddress;
  final Uri descriptionUrl;
  final String? udn;

  /// The driver whose description check accepted this camera (null: not asked).
  final String? driverId;
  final RouteSource source;
}

/// A typed failure: where in the manual -> saved host -> SSDP chain it
/// happened and a log-safe reason.
class RouteFailure implements Exception {
  const RouteFailure({required this.stage, required this.reason});
  final String stage, reason;
  @override
  String toString() => 'RouteFailure(stage=$stage, reason=$reason)';
}

/// What the owner supplies: persistence of the camera address and tracing.
abstract class RoutePorts {
  Future<String?> savedCameraHost();
  Future<void> remember(CameraRoute route);
  void trace(String stage, [String detail]);
}

/// Persistence is supplied by the owner; the fallback remembers in this instance.
class MemoryRoutePorts implements RoutePorts {
  MemoryRoutePorts({this.loadSavedHost, this.rememberRoute});
  final Future<String?> Function()? loadSavedHost;
  final Future<void> Function(CameraRoute)? rememberRoute;
  String? _lastHost;
  @override
  Future<String?> savedCameraHost() async =>
      loadSavedHost == null ? _lastHost : await loadSavedHost!();
  @override
  Future<void> remember(CameraRoute route) async {
    await rememberRoute?.call(route);
    _lastHost = route.cameraHost;
  }

  @override
  void trace(String stage, [String detail = '']) =>
      debugPrint('CameraRoute stage=$stage${detail.isEmpty ? '' : ' $detail'}');
}

/// The one route resolution: manual host, then the saved host, then SSDP on
/// every local interface. Every route is identity-checked (description and
/// UDN) and its local address must be unique on the camera's sub-network.
class RouteResolver {
  RouteResolver({
    required this.network,
    required this.discovery,
    RoutePorts? ports,
    Future<String> Function(Uri url)? httpGet,
    DescriptionCheck? validate,
    DescriptionIdentify? identify,
  }) : identify = identify ?? discovery.identify,
       ports = ports ?? MemoryRoutePorts(),
       validate = validate ?? discovery.validate {
    this.httpGet =
        httpGet ??
        discovery.httpGet ??
        ((url) => localHttpGet(url, trace: this.ports.trace));
  }
  final LocalNetwork network;
  final SsdpDiscovery discovery;
  final RoutePorts ports;
  final DescriptionCheck validate;
  final DescriptionIdentify? identify;
  late final Future<String> Function(Uri url) httpGet;

  /// Addresses this device currently holds, in preference order. Used by the
  /// setup flow before any identity-verified camera route exists.
  Future<List<String>> localAddresses() => network.ips();

  /// Re-select only the phone side of an already identity-verified route.
  Future<CameraRoute> refreshLocalAddress(
    CameraRoute route, {
    List<String>? localAddresses,
  }) async {
    final local = addressOnSubnet(
      localAddresses ?? await network.ips(),
      route.cameraHost,
    );
    if (local == null) {
      throw const RouteFailure(
        stage: 'local_address',
        reason: 'local_address_unavailable',
      );
    }
    return CameraRoute(
      cameraHost: route.cameraHost,
      localAddress: local,
      descriptionUrl: route.descriptionUrl,
      udn: route.udn,
      driverId: route.driverId,
      source: route.source,
    );
  }

  Future<CameraRoute> resolve({
    String? manualHost,
    String? expectedUdn,
    bool refresh = false,
    void Function()? checkValid,
    Cancellation? cancellation,
  }) async {
    if (manualHost != null && !usableIpv4(manualHost)) {
      ports.trace('manual', 'reason=invalid_host');
      throw const RouteFailure(stage: 'manual', reason: 'invalid_host');
    }
    List<String>? addresses;
    Future<List<String>> locals() async => addresses ??= await network.ips();

    Future<CameraRoute> remember(CameraRoute route) async {
      // The owner must still own this device/generation at the commit boundary.
      checkValid?.call();
      try {
        await ports.remember(route);
      } catch (error) {
        ports.trace('remember', 'reason=${routeReason(error)}');
        throw RouteFailure(
          stage: switch (route.source) {
            RouteSource.manual => 'manual',
            RouteSource.savedHost => 'saved_host',
            RouteSource.ssdp => 'ssdp',
          },
          reason: 'persistence_failed',
        );
      }
      return route;
    }

    Future<CameraRoute> httpRoute(String host, RouteSource source) async {
      if (!usableIpv4(host)) {
        throw const RouteFailure(stage: 'saved_host', reason: 'invalid_host');
      }
      final url = Uri(scheme: 'http', host: host, port: 64321, path: '/dd.xml');
      UpnpXml.localUrl(url, url.toString());
      final xml = await httpGet(url).timeout(const Duration(seconds: 5));
      if (utf8.encode(xml).length > 1024 * 1024) {
        throw const FormatException('Discovery description limit');
      }
      validate(url, xml);
      final driverId = identify?.call(url, xml);
      final udn = UpnpXml.tag(xml, 'UDN');
      if (expectedUdn != null &&
          udn?.toLowerCase() != expectedUdn.toLowerCase()) {
        throw const FormatException('UDN mismatch');
      }
      final local = addressOnSubnet(await locals(), host);
      if (local == null) throw const FormatException('Local address unavailable');
      return CameraRoute(
        cameraHost: host,
        localAddress: local,
        descriptionUrl: url,
        udn: udn,
        driverId: driverId,
        source: source,
      );
    }

    void failed(String stage, Object error) => ports.trace(
      stage,
      'reason=${error is RouteFailure ? error.reason : routeReason(error)}',
    );

    if (manualHost != null) {
      ports.trace('manual', 'result=trying');
      CameraRoute? route;
      try {
        route = await httpRoute(manualHost, RouteSource.manual);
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
      CameraRoute? route;
      try {
        final saved = await ports.savedCameraHost();
        if (saved != null && saved.isNotEmpty) {
          ports.trace('saved_host', 'result=trying');
          route = await httpRoute(saved, RouteSource.savedHost);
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
    CameraRoute route;
    try {
      final candidates = await locals();
      final result = await discovery.find(
        localAddresses: candidates,
        expectedUdn: expectedUdn,
        cancellation: cancellation,
      );
      final local = addressOnSubnet(candidates, result.cameraHost);
      UpnpXml.localUrl(
        Uri.parse('http://${result.cameraHost}/'),
        result.descriptionUrl.toString(),
      );
      if (local == null || local != result.localAddress) {
        throw const FormatException('Local address unavailable');
      }
      if (expectedUdn != null &&
          result.udn?.toLowerCase() != expectedUdn.toLowerCase()) {
        throw const FormatException('UDN mismatch');
      }
      route = CameraRoute(
        cameraHost: result.cameraHost,
        localAddress: local,
        descriptionUrl: result.descriptionUrl,
        udn: result.udn,
        driverId: result.driverId,
        source: RouteSource.ssdp,
      );
    } catch (error) {
      failed('ssdp', error);
      throw RouteFailure(stage: 'ssdp', reason: routeReason(error));
    }
    ports.trace('ssdp', 'result=accepted');
    return remember(route);
  }
}
