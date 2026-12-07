import 'dart:convert';
import 'dart:io';

import 'camera_failure.dart';
import '../net/camera_route.dart';
import '../net/local_network.dart';
import '../receiver/receiver.dart';
import '../core/camera_driver.dart';

/// The FTP profile written into the camera: slot, our address and login.
class FtpProvision {
  const FtpProvision(this.host, this.profile);
  final String host, profile;
}

/// Writes the photo receiver's address into the camera's FTP slot over BLE.
/// The address written is always one this device really holds on the camera's
/// own sub-network; otherwise nothing is written.
class FtpProvisioner {
  const FtpProvisioner({required this.driver, required this.resolver});
  final CameraDriver driver;
  final RouteResolver resolver;

  /// [route] is the identity-verified camera route, or null when setup runs
  /// before one can be proven (then [hostHint] must be a local address).
  Future<FtpProvision> write({
    required ReceiverInfo receiver,
    required CameraRoute? route,
    required String hostHint,
    required String knownCameraHost,
    required int slot,
    required String? previousProfile,
    required void Function() check,
    bool force = false,
  }) async {
    String? verified;
    if (route != null) {
      // Identity-verified route: re-select the unique address on the camera's
      // sub-network right at the write boundary.
      final current = await resolver.refreshLocalAddress(route);
      check();
      verified = localServerAddress(
        current.localAddress,
        receiver,
        route.cameraHost.isNotEmpty ? route.cameraHost : knownCameraHost,
      );
    } else {
      // Setup can run before a camera route exists. Then the only safe claim
      // is "this address belongs to this device"; the camera-subnet uniqueness
      // check is repeated on the first verified connection.
      final locals = await resolver.localAddresses();
      check();
      final candidate = hostHint.isNotEmpty ? hostHint : receiver.host;
      final address = InternetAddress.tryParse(candidate);
      final allowed =
          address != null &&
          address.type == InternetAddressType.IPv4 &&
          !address.isLoopback &&
          !address.isLinkLocal &&
          !address.isMulticast &&
          address.address != '0.0.0.0' &&
          locals.contains(address.address) &&
          (receiver.localAddresses.isEmpty ||
              receiver.localAddresses.contains(address.address));
      verified = allowed ? address.address : null;
    }
    if (verified == null) {
      throw CameraPreparationFailure('没有找到手机在相机网络中的地址，请重新连接相机。');
    }
    final profile = jsonEncode([
      slot,
      verified,
      receiver.port,
      receiver.user,
      receiver.password,
    ]);
    if (force || profile != previousProfile) {
      await driver.writeReceiver(
        ReceiverTarget(
          slot: slot,
          host: verified,
          port: receiver.port,
          user: receiver.user,
          password: receiver.password,
        ),
      );
      check();
    }
    return FtpProvision(verified, profile);
  }

  /// Only an address that belongs to this device may be written into the camera
  /// as its FTP server. A discovered peer can never be that address, so an
  /// unusable [candidate] falls back to nothing instead of configuring the
  /// camera to point at itself.
  static String? localServerAddress(
    String candidate,
    ReceiverInfo receiver,
    String cameraHost,
  ) {
    final remote = InternetAddress.tryParse(cameraHost);
    bool usable(String? ip) {
      if (ip == null || ip.isEmpty) return false;
      final address = InternetAddress.tryParse(ip);
      if (address == null ||
          address.type != InternetAddressType.IPv4 ||
          address.isLoopback ||
          address.isLinkLocal ||
          address.isMulticast ||
          address.address == '0.0.0.0') {
        return false;
      }
      return remote == null || address.address != remote.address;
    }

    final receiverAddress = addressOnSubnet(receiver.localAddresses, cameraHost);
    // The route already proved the candidate is this device's unique address on
    // the camera sub-network. Some platforms do not report the receiver's own
    // address list, so only cross-check when it is present.
    if (receiver.localAddresses.isEmpty) {
      return usable(candidate) ? candidate : null;
    }
    if (usable(candidate) && receiverAddress == candidate) return candidate;
    return null;
  }
}
