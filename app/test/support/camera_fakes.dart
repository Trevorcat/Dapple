import 'package:dapple/camera/net/cancellation.dart';
import 'package:dapple/camera/vendors/sony/sony_description.dart';
import 'dart:async';

import 'package:dapple/camera/core/camera_registry.dart';
import 'package:dapple/camera/vendors/vendors.dart' show legacyProfiles;
import 'package:dapple/camera/vendors/sony/sony_driver.dart';
import 'package:dapple/camera/session/camera_session.dart';
import 'package:dapple/camera/net/camera_route.dart';
import 'package:dapple/camera/net/local_network.dart';
import 'package:dapple/camera/net/network_platform.dart';
import 'package:dapple/camera/net/ssdp.dart';
import 'package:dapple/camera/net/wifi_lease.dart';
import 'package:dapple/camera/receiver/ftp_backend.dart';
import 'package:dapple/camera/receiver/receiver.dart';
import 'package:dapple/camera/vendors/sony/ble/sony_ble.dart';
import 'package:dapple/camera/core/secret_store.dart';
import 'package:dapple/camera/session/paired_cameras.dart';
import 'package:dapple/services/ingest.dart';

/// A route as older tests injected it: the camera's address and ours.
class FixedRoute {
  const FixedRoute(this.cameraHost, this.sourceAddress, {this.descriptionUrl});
  final String cameraHost, sourceAddress;
  final Uri? descriptionUrl;
}

/// Resolves to whatever [route] returns, with no discovery.
class FakeResolver extends RouteResolver {
  FakeResolver(LocalNetwork network, this.route)
    : super(network: network, discovery: SsdpDiscovery());
  final Future<FixedRoute> Function() route;
  @override
  Future<CameraRoute> resolve({
    String? manualHost,
    String? expectedUdn,
    bool refresh = false,
    void Function()? checkValid,
    Cancellation? cancellation,
  }) async {
    final n = await route();
    return CameraRoute(
      cameraHost: n.cameraHost,
      localAddress: n.sourceAddress,
      descriptionUrl:
          n.descriptionUrl ?? Uri.parse('http://${n.cameraHost}:64321/dd.xml'),
      source: RouteSource.ssdp,
    );
  }
}

class _NoBackend implements FtpBackend {
  @override
  Stream<FtpEvent> get events => const Stream<FtpEvent>.empty();
  @override
  Future<List<IncomingFile>> listInbox() async => const [];
  @override
  Future<void> start({
    required int port,
    required String user,
    required String pass,
  }) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<FtpStatus> status() async => FtpStatus();
  @override
  void clearError() {}
}


/// A receiver whose start/stop/pause are test callbacks.
class FakeReceiver extends PhotoReceiver {
  FakeReceiver({
    required super.network,
    this.start,
    this.stop,
    this.pauseCallback,
  }) : super(
         backend: _NoBackend(),
         credentials: () => const ReceiverCredentials(2121, 'u', 'p'),
       );
  final Future<ReceiverInfo> Function()? start;
  final Future<void> Function()? stop, pauseCallback;
  @override
  Future<ReceiverInfo> acquire() =>
      start?.call() ?? Future.error(StateError('no receiver'));
  @override
  Future<void> setEnabled(bool on, {bool persist = true}) async {
    if (!on) await stop?.call();
  }

  @override
  Future<void> pause() => (pauseCallback ?? stop)?.call() ?? Future.value();
}

class MemorySecrets implements SecretStore {
  String? saved;
  @override
  Future<String?> readSecret(String key) async => saved;
  @override
  Future<void> writeSecret(String key, String value) async => saved = value;
  @override
  Future<void> deleteSecret(String key) async => saved = null;
}

/// Builds a session around fakes. [platform] provides addresses, hotspot and
/// camera Wi-Fi; [secrets] the profile store.
/// The collaborators of a session, for test doubles that subclass it.
class SessionParts {
  SessionParts({
    required this.registry,
    required this.leases,
    required this.resolver,
    required this.receiver,
    required this.profiles,
    this.manualHost,
    this.receiverEnabled,
    this.automaticHotspot,
  });
  final CameraRegistry registry;
  final WifiLeases leases;
  final RouteResolver resolver;
  final PhotoReceiver receiver;
  final PairedCameraStore profiles;
  final String? manualHost;
  final bool Function()? receiverEnabled;
  final bool? automaticHotspot;
}

SessionParts sessionParts({
  required Object platform,
  SonyBle? controller,
  CameraRegistry? registry,
  RouteResolver? networkService,
  Future<FixedRoute> Function()? resolveCameraNetwork,
  Future<ReceiverInfo> Function()? startReceiver,
  Future<void> Function()? stopReceiver,
  Future<void> Function()? pauseReceiver,
  bool Function()? receiverEnabled,
  Stream<FtpEvent>? receiverEvents,
  FtpStatus? initialReceiverStatus,
  bool? automaticHotspot,
  String? manualHost,
  PhotoReceiver? receiver,
}) {
  final net = platform as NetworkPlatform;
  final secrets = platform as SecretStore;
  final network = LocalNetwork(net);
  final photoReceiver =
      receiver ??
      FakeReceiver(
        network: network,
        start: startReceiver,
        stop: stopReceiver,
        pauseCallback: pauseReceiver,
      );
  if (initialReceiverStatus != null) {
    photoReceiver.patch(
      running: initialReceiverStatus.running,
      authenticated: initialReceiverStatus.authenticated,
      peers: initialReceiverStatus.peers,
    );
  }
  receiverEvents?.listen(photoReceiver.publish);
  final profiles = PairedCameraStore(secrets, legacy: legacyProfiles);
  final resolver =
      networkService ??
      (resolveCameraNetwork != null
          ? FakeResolver(network, resolveCameraNetwork)
          : RouteResolver(
              network: network,
              // No camera answers in unit tests: fail fast instead of waiting.
              discovery: SsdpDiscovery(
                timeout: const Duration(milliseconds: 50),
                retries: 0,
                validate: SonyDescription.check,
              ),
              ports: MemoryRoutePorts(loadSavedHost: profiles.savedCameraHost),
            ));
  return SessionParts(
    registry: registry ?? CameraRegistry([SonyDriver(platform as SonyGatt, ble: controller)]),
    leases: WifiLeases(net),
    resolver: resolver,
    receiver: photoReceiver,
    profiles: profiles,
    manualHost: manualHost,
    receiverEnabled: receiverEnabled,
    automaticHotspot: automaticHotspot,
  );
}

CameraSession buildSession({
  required Object platform,
  SonyBle? controller,
  CameraRegistry? registry,
  RouteResolver? networkService,
  Future<FixedRoute> Function()? resolveCameraNetwork,
  Future<ReceiverInfo> Function()? startReceiver,
  Future<void> Function()? stopReceiver,
  Future<void> Function()? pauseReceiver,
  bool Function()? receiverEnabled,
  Stream<FtpEvent>? receiverEvents,
  FtpStatus? initialReceiverStatus,
  bool? automaticHotspot,
  String? manualHost,
  PhotoReceiver? receiver,
}) {
  final p = sessionParts(
    platform: platform,
    controller: controller,
    registry: registry,
    networkService: networkService,
    resolveCameraNetwork: resolveCameraNetwork,
    startReceiver: startReceiver,
    stopReceiver: stopReceiver,
    pauseReceiver: pauseReceiver,
    receiverEnabled: receiverEnabled,
    receiverEvents: receiverEvents,
    initialReceiverStatus: initialReceiverStatus,
    automaticHotspot: automaticHotspot,
    manualHost: manualHost,
    receiver: receiver,
  );
  return CameraSession(
    registry: p.registry,
    leases: p.leases,
    resolver: p.resolver,
    receiver: p.receiver,
    profiles: p.profiles,
    manualHost: p.manualHost,
    receiverEnabled: p.receiverEnabled,
    automaticHotspot: p.automaticHotspot,
  );
}

/// Base for platform fakes: Bluetooth GATT, secrets and the network channel in
/// one object. Subclasses override only what a test exercises.
abstract class TestPlatform extends ChannelSonyGatt
    implements NetworkPlatform, SecretStore {
  TestPlatform();

  /// Raw address rows as the native channel reports them.
  Future<List<Map<dynamic, dynamic>>> networkAddresses() async => const [];

  @override
  Stream<NetworkLost> get lost => events
      .where((e) => e['type'] == 'networkLost' && e['leaseId'] is String)
      .map((e) => NetworkLost(e['leaseId'] as String, '${e['reason'] ?? ''}'));
  @override
  Future<List<LocalAddress>> addresses() async => [
    for (final a in await networkAddresses())
      LocalAddress(
        a['iface'] as String,
        a['ip'] as String,
        hotspot: a['hotspot'] as bool?,
      ),
  ];
  @override
  Future<String?> readSecret(String key) async => null;
  @override
  Future<void> writeSecret(String key, String value) async {}
  @override
  Future<void> deleteSecret(String key) async {}
  @override
  Future<HotspotInfo> createHotspot() => Future.error(UnimplementedError());
  @override
  Future<void> releaseHotspot() async {}
  @override
  Future<WifiJoin> joinCameraWifi({
    required String ssid,
    required String password,
    String? bssid,
  }) => Future.error(UnimplementedError());
  @override
  Future<void> releaseCameraWifi({String? leaseId}) async {}
}

/// An in-memory keystore keyed like the real one.
class KeyedSecrets implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> readSecret(String key) async => values[key];
  @override
  Future<void> writeSecret(String key, String value) async => values[key] = value;
  @override
  Future<void> deleteSecret(String key) async => values.remove(key);
}
