import 'sony_controller.dart';
import 'sony_liveview.dart';

/// A route proven by a response from the BLE-paired camera. Never inferred from
/// interface names, subnet guesses or a previously saved FTP server address.
class SonyCameraNetwork {
  const SonyCameraNetwork(
    this.cameraHost,
    this.sourceAddress, {
    this.descriptionUrl,
  });
  final String cameraHost, sourceAddress;
  final Uri? descriptionUrl;
}

/// Shared-network discovery policy belongs here, rather than to either photo
/// reception or the viewfinder UI. The native adapters still own Wi-Fi leases.
class SonyNetworkResolver {
  SonyNetworkResolver(this.camera, {SonyDiscovery? discovery})
    : discovery = discovery ?? SonyDiscovery();
  final SonyController camera;
  final SonyDiscovery discovery;

  Future<SonyCameraNetwork> resolve() async {
    final uuid = await camera.readCameraUuid();
    await camera.prepareRemoteControl();
    SonyCameraNetwork? route;
    final description = await discovery.find(
      expectedUuid: uuid,
      onReachable: (peer, source) => route = SonyCameraNetwork(peer, source),
    );
    if (route == null) throw StateError('Camera route unavailable');
    return SonyCameraNetwork(
      route!.cameraHost,
      route!.sourceAddress,
      descriptionUrl: description,
    );
  }
}
