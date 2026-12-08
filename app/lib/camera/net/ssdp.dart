import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'cancellation.dart';
import 'local_network.dart';
import 'upnp_xml.dart';

/// Minimal UDP boundary so discovery tests never open real sockets.
abstract class SsdpSocket {
  Stream<Datagram> get datagrams;
  int send(List<int> bytes, InternetAddress host, int port);
  void close();
}

typedef SsdpSocketFactory = Future<SsdpSocket> Function(String address);
typedef NetworkTrace = void Function(String stage, [String detail]);

class _NativeSsdpSocket implements SsdpSocket {
  _NativeSsdpSocket(this.socket);
  final RawDatagramSocket socket;
  static Future<SsdpSocket> bind(String address) async =>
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

class SsdpResult {
  const SsdpResult({required this.cameraHost, required this.localAddress,
    required this.descriptionUrl, this.udn, this.driverId});
  final String cameraHost, localAddress;
  final Uri descriptionUrl;
  final String? udn;

  /// The driver that recognised the description (null when none was asked).
  final String? driverId;
}

/// Each socket proves its own source address; no wildcard bind or interface swap.
class SsdpDiscovery {
  SsdpDiscovery({
    this.timeout = const Duration(seconds: 5),
    this.port = 1900,
    this.retries = 2,
    SsdpSocketFactory? socketFactory,
    this.httpGet,
    this.allowLoopback = false,
    this.network,
    DescriptionCheck? validate,
    this.identify,
    NetworkTrace? trace,
    Future<void> Function(Duration)? delay,
  }) : socketFactory = socketFactory ?? _NativeSsdpSocket.bind,
       validate = validate ?? acceptAnyDescription,
       trace = trace ?? _debugTrace,
       delay = delay ?? Future<void>.delayed {
    if (retries < 0 || timeout <= Duration.zero) {
      throw ArgumentError('Invalid discovery timing');
    }
  }
  final Duration timeout;
  final int port, retries;
  final bool allowLoopback;
  final SsdpSocketFactory socketFactory;
  final Future<String> Function(Uri)? httpGet;
  final DescriptionCheck validate;

  /// Which driver recognises a description; its id travels with the result.
  final DescriptionIdentify? identify;
  final LocalNetwork? network;
  final NetworkTrace trace;
  final Future<void> Function(Duration) delay;

  static void _debugTrace(String stage, [String detail = '']) =>
      debugPrint('CameraDiscovery stage=$stage${detail.isEmpty ? '' : ' $detail'}');

  Future<SsdpResult> find({required List<String> localAddresses,
    String? unicastHost, String? expectedUdn,
    Cancellation? cancellation}) => _find(
      localAddresses: localAddresses, unicastHost: unicastHost,
      expectedUdn: expectedUdn, cancellation: cancellation);

  Future<SsdpResult> _find({required List<String> localAddresses,
    String? unicastHost, String? expectedUdn,
    Cancellation? cancellation}) async {
    cancellation?.check();
    final legacyLoopback = allowLoopback;
    if (unicastHost != null &&
        !usableIpv4(unicastHost, allowLoopback: legacyLoopback)) {
      throw const FormatException('Invalid unicast host');
    }
    final addresses = localAddresses.where((a) =>
      usableIpv4(a, allowLoopback: legacyLoopback)).toSet().toList();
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
          final unlisten = cancellation.listen(cancelWait);
          try { await wait.future; } finally {
            timer.cancel();
            unlisten();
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

  Future<SsdpResult?> _attempt(List<String> addresses, String? unicastHost,
      String? expectedUdn, int attempt, bool legacyLoopback,
      {String? expectedPeer, Cancellation? cancellation}) async {
    cancellation?.check();
    final sockets = <SsdpSocket>[];
    final subscriptions = <StreamSubscription<Datagram>>[];
    final candidates = <String>{};
    final found = Completer<SsdpResult>();
    var active = true;
    var lastStage = 'udp_response';
    void log(String stage, [String detail = '']) {
      if (active) trace(stage, detail);
    }

    Future<void> probe(Uri uri, String local) async {
      var stage = 'description_http';
      try {
        final xml = await (httpGet?.call(uri) ??
            localHttpGet(uri, timeout: timeout, trace: (httpStage, [detail = '']) {
              stage = httpStage;
              log(httpStage, detail);
            })).timeout(timeout);
        if (!active) return;
        if (utf8.encode(xml).length > 1024 * 1024) {
          throw const FormatException('Discovery description limit');
        }
        stage = 'description_parse';
        validate(uri, xml);
        final driverId = identify?.call(uri, xml);
        final udn = UpnpXml.tag(xml, 'UDN');
        if (expectedUdn != null && udn?.toLowerCase() != expectedUdn.toLowerCase()) {
          throw const FormatException('UDN mismatch');
        }
        final selected = addressOnSubnet(addresses, uri.host);
        // The legacy adapter preserves explicit loopback fixtures only.
        final loopbackFixture = legacyLoopback &&
            InternetAddress(local).isLoopback && InternetAddress(uri.host).isLoopback;
        if (!loopbackFixture && selected != local) {
          throw const FormatException('Local address unavailable');
        }
        log('local_address', 'source=$local');
        log(stage, 'result=accepted');
        if (active && !found.isCompleted) {
          found.complete(SsdpResult(cameraHost: uri.host, localAddress: local,
              descriptionUrl: uri, udn: udn, driverId: driverId));
        }
      } catch (error) {
        lastStage = stage;
        log(stage, 'error=${error.runtimeType} reason=${routeReason(error)}');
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
        UpnpXml.localUrl(Uri.parse('http://${packet.address.address}/'), uri.toString());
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
      if (!found.isCompleted) found.completeError(StateError('Discovery cancelled'));
    }
    final unlisten = cancellation?.listen(cancelAttempt);
    if (cancellation?.isCancelled ?? false) cancelAttempt();
    // Attach the error handler before binding or sending can consume the deadline.
    final outcome = found.future.then<SsdpResult?>((value) => value,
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
      unlisten?.call();
      deadline.cancel();
      for (final sub in subscriptions) {
        await sub.cancel();
      }
      for (final socket in sockets) {
        socket.close();
      }
    }
  }

  /// Finds the description URL of the camera at [cameraHost] (or any camera
  /// when null) from this device's own addresses, optionally pinned to
  /// [sourceAddress]. Used after joining the camera's own access point.
  Future<Uri> locate({
    String? cameraHost,
    String? sourceAddress,
    String? expectedUdn,
    void Function(String peer, String source)? onReachable,
    Cancellation? cancellation,
  }) async {
    if (cameraHost != null) UpnpXml.localUrl(Uri.parse('http://$cameraHost/'), '');
    if (sourceAddress != null && sourceAddress.isNotEmpty) {
      UpnpXml.localUrl(Uri.parse('http://$sourceAddress/'), '');
    }
    final sources = allowLoopback &&
            sourceAddress != null &&
            InternetAddress(sourceAddress).isLoopback
        ? [sourceAddress]
        : await (network?.ips() ?? Future.value(const <String>[]));
    if (sourceAddress != null &&
        sourceAddress.isNotEmpty &&
        !sources.contains(sourceAddress)) {
      throw const FormatException('Local address unavailable');
    }
    if (cameraHost != null &&
        !allowLoopback &&
        sourceAddress != null &&
        addressOnSubnet(sources, cameraHost) != sourceAddress) {
      throw const FormatException('Local address unavailable');
    }
    cancellation?.check();
    final result = await _find(
      localAddresses: sources,
      unicastHost: cameraHost,
      expectedUdn: expectedUdn,
      cancellation: cancellation,
    );
    onReachable?.call(result.cameraHost, result.localAddress);
    return result.descriptionUrl;
  }
}
