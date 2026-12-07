
import 'package:xml/xml.dart';

import '../../net/upnp_xml.dart';

/// Sony's UPnP device description: validates that the device offers the
/// DigitalImaging service and that its camera URLs stay on the same device.
class SonyDescription {
  SonyDescription({required this.liveView, required this.did});
  final Uri? liveView;
  final Uri? did;

  static void validateDid(
    String xml, {
    bool secure = false,
    bool wifiPairing = false,
  }) {
    if (!secure && tag(xml, 'X_SSH_Support') == 'Enable') {
      throw UnsupportedError(
        'Camera advertises Sony SSH transport. Secure Wi-Fi session authentication is not implemented for this firmware.',
      );
    }
    if (!secure &&
        !wifiPairing &&
        tag(xml, 'X_PTP_PairingNecessity') == 'Necessary') {
      throw UnsupportedError(
        'Camera requires Wi-Fi PTP pairing. This authentication protocol is not implemented for this firmware.',
      );
    }
    if (tag(xml, 'X_PTP_RemoteControlSupport') == 'Disable') {
      throw UnsupportedError('Camera reports wireless remote control disabled');
    }
  }

  static Uri localUrl(Uri base, String value) => UpnpXml.localUrl(base, value);
  static String? tag(String xml, String name) => UpnpXml.tag(xml, name);
  static String descriptionTags(String xml) => UpnpXml.descriptionTags(xml);
  static String cleanXml(String xml) => UpnpXml.cleanXml(xml);

  /// The [DescriptionCheck] handed to discovery and route resolution.
  static void check(Uri base, String xml) => parse(base, xml);

  static SonyDescription parse(Uri base, String xml) {
    final document = UpnpXml.document(xml);
    final live = UpnpXml.tagIn(document, 'X_ScalarWebAPI_LiveView_URL');
    String? did;
    for (final service in document.descendants.whereType<XmlElement>().where(
      (e) => e.name.local == 'service',
    )) {
      if (UpnpXml.tagIn(service, 'serviceType') ==
          'urn:schemas-sony-com:service:DigitalImaging:1') {
        if (did != null) {
          throw const FormatException('Duplicate DigitalImaging service');
        }
        did = UpnpXml.tagIn(service, 'SCPDURL');
      }
    }
    if (did == null) {
      throw const FormatException(
        'Camera does not advertise a DigitalImaging description',
      );
    }
    return SonyDescription(
      liveView: live == null ? null : localUrl(base, live),
      did: localUrl(base, did),
    );
  }
}
