import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:xml/xml.dart';

/// Strict, bounded parsing of UPnP device descriptions served by a camera on
/// the local network. Knows nothing about any camera vendor.
class UpnpXml {
  const UpnpXml._();

  /// [value] resolved against [base]; both must be the same private IPv4 device.
  static Uri localUrl(Uri base, String value) {
    final u = base.resolve(value.trim()),
        ip = InternetAddress.tryParse(base.host);
    if (ip == null ||
        ip.type != InternetAddressType.IPv4 ||
        !(ip.isLoopback ||
            ip.rawAddress[0] == 10 ||
            (ip.rawAddress[0] == 192 && ip.rawAddress[1] == 168) ||
            (ip.rawAddress[0] == 172 &&
                ip.rawAddress[1] >= 16 &&
                ip.rawAddress[1] <= 31)) ||
        u.host != base.host ||
        u.scheme != 'http' ||
        u.userInfo.isNotEmpty ||
        u.hasFragment) {
      throw const FormatException(
        'Camera URL must target the same local IPv4 device',
      );
    }
    return u;
  }

  static String? tag(String xml, String name) => tagIn(document(xml), name);

  static String descriptionTags(String xml) => document(xml).descendants
      .whereType<XmlElement>()
      .take(64)
      .map(
        (element) =>
            element.name.local.substring(0, min(64, element.name.local.length)),
      )
      .join(',');

  static String? tagIn(XmlNode node, String name) {
    final matches = node.descendants
        .whereType<XmlElement>()
        .where((e) => e.name.local == name)
        .toList();
    if (matches.length > 1) {
      throw FormatException('Duplicate camera XML field $name');
    }
    if (matches.isEmpty) return null;
    if (matches.single.childElements.isNotEmpty) {
      throw const FormatException('Invalid nested camera XML field');
    }
    return matches.single.innerText.trim();
  }

  static XmlDocument document(String xml) {
    cleanXml(xml);
    if (xml.length > 1024 * 1024) {
      throw const FormatException('Camera XML limit');
    }
    try {
      return XmlDocument.parse(xml);
    } on XmlParserException {
      throw const FormatException('Malformed camera XML');
    }
  }

  static String cleanXml(String xml) {
    if (RegExp(r'<!\s*(DOCTYPE|ENTITY)', caseSensitive: false).hasMatch(xml)) {
      throw const FormatException('XML declarations are unsupported');
    }
    return xml.replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');
  }
}

/// Checks a fetched description before a route is accepted; throws on reject.
typedef DescriptionCheck = void Function(Uri base, String xml);

/// Names the driver that recognises a description (its id); throws when none does.
typedef DescriptionIdentify = String? Function(Uri base, String xml);

void acceptAnyDescription(Uri base, String xml) {
  UpnpXml.document(xml);
}

/// Local-only HTTP with one total deadline, no redirects and a 1 MiB limit.
Future<String> localHttpGet(
  Uri url, {
  Duration timeout = const Duration(seconds: 5),
  void Function(String stage, [String detail])? trace,
}) async {
  UpnpXml.localUrl(url, url.toString());
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    return await (() async {
      final request = await client.getUrl(url);
      request.followRedirects = false;
      final response = await request.close();
      trace?.call('description_http', 'status=${response.statusCode}');
      if (response.statusCode != 200) {
        throw const FormatException('Description HTTP status');
      }
      trace?.call('description_body', 'result=reading');
      final bytes = BytesBuilder();
      await for (final chunk in response) {
        if (bytes.length + chunk.length > 1024 * 1024) {
          throw const FormatException('Discovery description limit');
        }
        bytes.add(chunk);
      }
      trace?.call('description_body', 'bytes=${bytes.length}');
      return utf8.decode(bytes.takeBytes());
    })().timeout(timeout);
  } finally {
    client.close(force: true);
  }
}

/// Stable, log-safe reason code for a discovery or route failure.
String routeReason(Object error) {
  if (error is TimeoutException) return 'timeout';
  if (error is FormatException) {
    return switch (error.message) {
      'Camera does not advertise a DigitalImaging description' =>
        'missing_digital_imaging',
      'Malformed camera XML' => 'malformed_xml',
      'Discovery description limit' || 'Camera XML limit' => 'description_limit',
      'Description HTTP status' => 'http_status',
      'UDN mismatch' => 'udn_mismatch',
      'Local address unavailable' => 'local_address_unavailable',
      _ => 'invalid_description',
    };
  }
  if (error is SocketException) return 'socket_error';
  return 'unavailable';
}
