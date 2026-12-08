import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'sim_state.dart';

/// Answers SSDP M-SEARCH like the camera's UPnP stack: a unicast 200 OK whose
/// LOCATION points at the description on the address the request reached.
class SimSsdpResponder {
  SimSsdpResponder(this.state, {required this.httpPort, this.port = 1900});
  final SimCameraState state;
  final int httpPort, port;
  final _sockets = <RawDatagramSocket>[];
  int answered = 0;

  /// Binds one socket per [addresses] entry (each reply then carries the
  /// address it came in on) and joins the SSDP multicast group on it.
  Future<void> start(List<InternetAddress> addresses, {bool multicast = true}) async {
    for (final address in addresses) {
      final socket = await RawDatagramSocket.bind(address, port, reuseAddress: true, reusePort: !Platform.isWindows);
      if (multicast && !address.isLoopback) {
        try {
          socket.joinMulticast(InternetAddress('239.255.255.250'), await interfaceOf(address));
        } catch (_) {
          // an interface without multicast still answers unicast searches
        }
      }
      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        Datagram? packet;
        while ((packet = socket.receive()) != null) {
          _onSearch(socket, address, packet!);
        }
      });
      _sockets.add(socket);
    }
  }

  void _onSearch(RawDatagramSocket socket, InternetAddress local, Datagram packet) {
    final text = utf8.decode(packet.data, allowMalformed: true);
    if (!text.toUpperCase().startsWith('M-SEARCH')) return;
    final st = RegExp(r'^ST:\s*(\S+)', caseSensitive: false, multiLine: true).firstMatch(text)?.group(1) ?? '';
    final ok = st == 'ssdp:all' || st == 'upnp:rootdevice' || st.startsWith('urn:schemas-sony-com') || st == state.udn;
    if (!ok) return;
    final reply = 'HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=1800\r\nEXT:\r\n'
        'LOCATION: http://${local.address}:$httpPort/dd.xml\r\n'
        'SERVER: UPnP/1.0 Dapple-Sim/1.0\r\nST: upnp:rootdevice\r\n'
        'USN: ${state.udn}::upnp:rootdevice\r\n\r\n';
    socket.send(utf8.encode(reply), packet.address, packet.port);
    answered++;
  }

  Future<void> stop() async {
    for (final s in _sockets) {
      s.close();
    }
    _sockets.clear();
  }
}

/// The interface that owns [address] (multicast joins need the interface, not the address).
Future<NetworkInterface?> interfaceOf(InternetAddress address) async {
  for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
    if (i.addresses.any((a) => a.address == address.address)) return i;
  }
  return null;
}
