import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:xml/xml.dart';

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

  static String? tag(String xml, String name) {
    return _tag(_document(xml), name);
  }

  static String descriptionTags(String xml) => _document(xml).descendants
      .whereType<XmlElement>()
      .take(64)
      .map(
        (element) =>
            element.name.local.substring(0, min(64, element.name.local.length)),
      )
      .join(',');

  static String? _tag(XmlNode node, String name) {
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

  static XmlDocument _document(String xml) {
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

  static SonyDescription parse(Uri base, String xml) {
    final document = _document(xml);
    final live = _tag(document, 'X_ScalarWebAPI_LiveView_URL');
    String? did;
    for (final service in document.descendants.whereType<XmlElement>().where(
      (e) => e.name.local == 'service',
    )) {
      if (_tag(service, 'serviceType') ==
          'urn:schemas-sony-com:service:DigitalImaging:1') {
        if (did != null) {
          throw const FormatException('Duplicate DigitalImaging service');
        }
        did = _tag(service, 'SCPDURL');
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


/// Strict host validation shared by the service and SSDP candidate selection.
bool sonyUsableIpv4(String value, {bool allowLoopback = false}) {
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

/// OS addresses are ordered with hotspot interfaces before Wi-Fi/Ethernet.
Future<List<String>> sonyWifiAddresses({
  Future<List<NetworkInterface>> Function()? interfaces,
}) async {
  final all = await (interfaces?.call() ??
      NetworkInterface.list(type: InternetAddressType.IPv4));
  int priority(NetworkInterface iface) {
    final name = iface.name.toLowerCase();
    if (['ap', 'swlan', 'softap', 'bridge'].any(name.startsWith)) return 0;
    if (['wlan', 'wifi', 'eth', 'en'].any(name.startsWith)) return 1;
    return 2;
  }

  final ordered = all.toList()..sort((a, b) => priority(a).compareTo(priority(b)));
  return <String>{
    for (final iface in ordered)
      for (final address in iface.addresses)
        if (sonyUsableIpv4(address.address)) address.address,
  }.toList();
}

/// Local-only HTTP with one total deadline, no redirects and a 1 MiB limit.
Future<String> sonyDescriptionHttpGet(
  Uri url, {
  Duration timeout = const Duration(seconds: 5),
  void Function(String stage, [String detail])? trace,
}) async {
  SonyDescription.localUrl(url, url.toString());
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

String sonyNetworkReason(Object error) {
  if (error is TimeoutException) return 'timeout';
  if (error is FormatException) {
    return switch (error.message) {
      'Camera does not advertise a DigitalImaging description' => 'missing_digital_imaging',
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

/// Minimal UDP boundary so discovery tests never open real sockets.
abstract class SonySsdpSocket {
  Stream<Datagram> get datagrams;
  int send(List<int> bytes, InternetAddress host, int port);
  void close();
}

typedef SonySsdpSocketFactory = Future<SonySsdpSocket> Function(String address);
typedef SonyNetworkTrace = void Function(String stage, [String detail]);

class _NativeSsdpSocket implements SonySsdpSocket {
  _NativeSsdpSocket(this.socket);
  final RawDatagramSocket socket;
  static Future<SonySsdpSocket> bind(String address) async =>
      _NativeSsdpSocket(await RawDatagramSocket.bind(InternetAddress(address), 0));
  @override
  Stream<Datagram> get datagrams => socket.expand<Datagram>((event) sync* {
    if (event != RawSocketEvent.read) return;
    Datagram? packet;
    while ((packet = socket.receive()) != null) {
      yield packet!;
    }
  });
  @override
  int send(List<int> bytes, InternetAddress host, int port) =>
      socket.send(bytes, host, port);
  @override
  void close() => socket.close();
}

class SonySsdpResult {
  const SonySsdpResult({required this.cameraHost, required this.localAddress,
    required this.descriptionUrl, this.udn});
  final String cameraHost, localAddress;
  final Uri descriptionUrl;
  final String? udn;
}

/// Each socket proves its own source address; no wildcard bind or interface swap.
class SonySsdpDiscovery {
  SonySsdpDiscovery({
    this.timeout = const Duration(seconds: 5),
    this.port = 1900,
    this.retries = 2,
    SonySsdpSocketFactory? socketFactory,
    this.httpGet,
    this.allowLoopback = false,
    SonyNetworkTrace? trace,
    Future<void> Function(Duration)? delay,
  }) : socketFactory = socketFactory ?? _NativeSsdpSocket.bind,
       trace = trace ?? _debugTrace,
       delay = delay ?? Future<void>.delayed {
    if (retries < 0 || timeout <= Duration.zero) {
      throw ArgumentError('Invalid discovery timing');
    }
  }
  final Duration timeout;
  final int port, retries;
  final bool allowLoopback;
  final SonySsdpSocketFactory socketFactory;
  final Future<String> Function(Uri)? httpGet;
  final SonyNetworkTrace trace;
  final Future<void> Function(Duration) delay;

  static void _debugTrace(String stage, [String detail = '']) =>
      debugPrint('SonyDiscovery stage=$stage${detail.isEmpty ? '' : ' $detail'}');

  Future<SonySsdpResult> find({required List<String> localAddresses,
    String? unicastHost, String? expectedUdn,
    SonyDiscoveryCancellation? cancellation}) => _find(
      localAddresses: localAddresses, unicastHost: unicastHost,
      expectedUdn: expectedUdn, cancellation: cancellation);

  Future<SonySsdpResult> _find({required List<String> localAddresses,
    String? unicastHost, String? expectedUdn,
    SonyDiscoveryCancellation? cancellation}) async {
    cancellation?.check();
    final legacyLoopback = allowLoopback;
    if (unicastHost != null &&
        !sonyUsableIpv4(unicastHost, allowLoopback: legacyLoopback)) {
      throw const FormatException('Invalid unicast host');
    }
    final addresses = localAddresses.where((a) =>
      sonyUsableIpv4(a, allowLoopback: legacyLoopback)).toSet().toList();
    if (addresses.isEmpty) {
      trace('local_address', 'reason=local_address_unavailable');
      throw TimeoutException('Camera discovery has no local addresses');
    }
    for (var attempt = 0; attempt <= retries; attempt++) {
      cancellation?.check();
      if (attempt > 0) {
        final backoff = Duration(milliseconds: 150 * (1 << (attempt - 1)));
        trace('retry', 'attempt=${attempt + 1} delay_ms=${backoff.inMilliseconds}');
        cancellation?.check();
        if (cancellation == null) {
          await delay(backoff);
        } else {
          final wait = Completer<void>();
          final timer = Timer(backoff, () { if (!wait.isCompleted) wait.complete(); });
          void cancelWait() {
            timer.cancel();
            if (!wait.isCompleted) wait.complete();
          }
          cancellation._listeners.add(cancelWait);
          try { await wait.future; } finally {
            timer.cancel();
            cancellation._listeners.remove(cancelWait);
          }
          cancellation.check();
        }
      }
      final result = await _attempt(addresses, unicastHost, expectedUdn,
          attempt + 1, legacyLoopback, cancellation: cancellation);
      if (result != null) return result;
      if (unicastHost != null) {
        final multicast = await _attempt(addresses, null, expectedUdn,
            attempt + 1, legacyLoopback, expectedPeer: unicastHost, cancellation: cancellation);
        if (multicast != null) return multicast;
      }
    }
    throw TimeoutException('Camera discovery timed out');
  }

  Future<SonySsdpResult?> _attempt(List<String> addresses, String? unicastHost,
      String? expectedUdn, int attempt, bool legacyLoopback,
      {String? expectedPeer, SonyDiscoveryCancellation? cancellation}) async {
    cancellation?.check();
    final sockets = <SonySsdpSocket>[];
    final subscriptions = <StreamSubscription<Datagram>>[];
    final candidates = <String>{};
    final found = Completer<SonySsdpResult>();
    var active = true;
    var lastStage = 'udp_response';
    void log(String stage, [String detail = '']) {
      if (active) trace(stage, detail);
    }

    Future<void> probe(Uri uri, String local) async {
      var stage = 'description_http';
      try {
        final xml = await (httpGet?.call(uri) ??
            sonyDescriptionHttpGet(uri, timeout: timeout, trace: (httpStage, [detail = '']) {
              stage = httpStage;
              log(httpStage, detail);
            })).timeout(timeout);
        if (!active) return;
        if (utf8.encode(xml).length > 1024 * 1024) {
          throw const FormatException('Discovery description limit');
        }
        stage = 'description_parse';
        SonyDescription.parse(uri, xml);
        final udn = SonyDescription.tag(xml, 'UDN');
        if (expectedUdn != null && udn?.toLowerCase() != expectedUdn.toLowerCase()) {
          throw const FormatException('UDN mismatch');
        }
        final selected = SonyDiscovery.preferredLocalAddress(addresses, uri.host);
        // The legacy adapter preserves explicit loopback fixtures only.
        final loopbackFixture = legacyLoopback &&
            InternetAddress(local).isLoopback && InternetAddress(uri.host).isLoopback;
        if (!loopbackFixture && selected != local) {
          throw const FormatException('Local address unavailable');
        }
        log('local_address', 'source=$local');
        log(stage, 'result=accepted');
        if (active && !found.isCompleted) {
          found.complete(SonySsdpResult(cameraHost: uri.host, localAddress: local,
              descriptionUrl: uri, udn: udn));
        }
      } catch (error) {
        lastStage = stage;
        log(stage, 'error=${error.runtimeType} reason=${sonyNetworkReason(error)}');
      }
    }

    void accept(Datagram packet, String local) {
      if (!active || found.isCompleted) return;
      final peer = expectedPeer ?? unicastHost;
      if (peer != null && packet.address.address != peer) {
        log('udp_response', 'result=other_peer');
        return;
      }
      log('udp_response', 'bytes=${packet.data.length}');
      lastStage = 'location';
      try {
        if (packet.data.length > 64 * 1024) return;
        final text = utf8.decode(packet.data);
        final match = RegExp(r'^location:\s*(\S+)\s*$',
            caseSensitive: false, multiLine: true).firstMatch(text);
        if (match == null) {
          log('location', 'result=absent');
          return;
        }
        final uri = Uri.parse(match.group(1)!);
        SonyDescription.localUrl(Uri.parse('http://${packet.address.address}/'), uri.toString());
        log('location', 'result=accepted');
        lastStage = 'description_http';
        if (candidates.length < 16 && candidates.add('$local/$uri')) {
          unawaited(probe(uri, local));
        }
      } catch (error) {
        log('location', 'result=rejected error=${error.runtimeType}');
      }
    }

    final destination = InternetAddress(unicastHost ?? '239.255.255.250');
    final bytes = utf8.encode('M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\n'
        'MAN: "ssdp:discover"\r\nMX: 2\r\nST: ssdp:all\r\n\r\n');
    final deadline = Timer(timeout, () {
      log('timeout', 'attempt=$attempt last=$lastStage');
      if (!found.isCompleted) found.completeError(TimeoutException('SSDP attempt timed out'));
    });
    void cancelAttempt() {
      active = false;
      deadline.cancel();
      for (final socket in sockets) { socket.close(); }
      if (!found.isCompleted) found.completeError(StateError('Sony discovery cancelled'));
    }
    cancellation?._listeners.add(cancelAttempt);
    if (cancellation?.isCancelled ?? false) cancelAttempt();
    // Attach the error handler before binding or sending can consume the deadline.
    final outcome = found.future.then<SonySsdpResult?>((value) => value,
        onError: (Object error) => null);
    try {
      for (final address in addresses) {
        if (found.isCompleted) break;
        try {
          final socket = await socketFactory(address).then((socket) {
            if (!active || found.isCompleted) {
              socket.close();
              throw TimeoutException('SSDP bind completed after deadline');
            }
            return socket;
          }).timeout(timeout);
          sockets.add(socket);
          if (found.isCompleted) break;
          log('bind', 'source=$address attempt=$attempt');
          subscriptions.add(socket.datagrams.listen((packet) => accept(packet, address),
            onError: (Object error) => log('udp_response', 'error=${error.runtimeType}'),
            onDone: () => log('udp_closed', 'source=$address')));
          final sent = socket.send(bytes, destination, port);
          log(unicastHost == null ? 'multicast_send' : 'unicast_send',
              'source=$address bytes=$sent');
        } catch (error) {
          log('bind_send', 'source=$address error=${error.runtimeType}');
        }
      }
      return await outcome;
    } finally {
      active = false;
      cancellation?._listeners.remove(cancelAttempt);
      deadline.cancel();
      for (final sub in subscriptions) {
        await sub.cancel();
      }
      for (final socket in sockets) {
        socket.close();
      }
    }
  }
}

/// Cancellation shared by a discovery operation and its owner.
class SonyDiscoveryCancellation {
  final Set<void Function()> _listeners = {};
  bool get isCancelled => _cancelled;
  bool _cancelled = false;
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in _listeners.toList()) { listener(); }
    _listeners.clear();
  }
  void check() {
    if (_cancelled) throw StateError('Sony discovery cancelled');
  }
}

/// Compatibility facade for existing viewfinder and connection callers.
class SonyDiscovery {
  SonyDiscovery({this.timeout = const Duration(seconds: 5), this.port = 1900,
    this.onDiagnostic, this.interfaces, this.allowLoopback = false,
    this.retries = 2});
  final Duration timeout;
  final int port;
  final int retries;
  final bool allowLoopback;
  final void Function(String message)? onDiagnostic;
  final Future<List<NetworkInterface>> Function()? interfaces;

  static String? preferredLocalAddress(List<String> candidates, String peer) {
    if (!sonyUsableIpv4(peer)) return null;
    final prefix = peer.substring(0, peer.lastIndexOf('.') + 1);
    final matches = candidates.where((local) => sonyUsableIpv4(local) &&
        local != peer && local.startsWith(prefix)).toSet();
    return matches.length == 1 ? matches.single : null;
  }

  Future<Uri> find({String? cameraHost, String? sourceAddress, String? expectedUuid,
    void Function(String peer, String source)? onReachable,
    SonyDiscoveryCancellation? cancellation}) async {
    if (cameraHost != null) SonyDescription.localUrl(Uri.parse('http://$cameraHost/'), '');
    if (sourceAddress != null && sourceAddress.isNotEmpty) {
      SonyDescription.localUrl(Uri.parse('http://$sourceAddress/'), '');
    }
    final sources = allowLoopback && sourceAddress != null &&
            InternetAddress(sourceAddress).isLoopback
        ? [sourceAddress]
        : await sonyWifiAddresses(interfaces: interfaces);
    if (sourceAddress != null && sourceAddress.isNotEmpty &&
        !sources.contains(sourceAddress)) {
      throw const FormatException('Local address unavailable');
    }
    if (cameraHost != null && !allowLoopback && sourceAddress != null &&
        preferredLocalAddress(sources, cameraHost) != sourceAddress) {
      throw const FormatException('Local address unavailable');
    }
    cancellation?.check();
    final result = await SonySsdpDiscovery(timeout: timeout, port: port, retries: retries,
      allowLoopback: allowLoopback,
      trace: (stage, [detail = '']) {
        final message = 'SonyDiscovery stage=$stage${detail.isEmpty ? '' : ' $detail'}';
        if (onDiagnostic != null) { onDiagnostic!(message); } else { debugPrint(message); }
      },
    )._find(localAddresses: sources, unicastHost: cameraHost,
        expectedUdn: expectedUuid, cancellation: cancellation);
    onReachable?.call(result.cameraHost, result.localAddress);
    return result.descriptionUrl;
  }
}
