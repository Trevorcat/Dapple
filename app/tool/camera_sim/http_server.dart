import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'faults.dart';
import 'sim_frames.dart';
import 'sim_jpeg_source.dart';
import 'sim_state.dart';

/// The camera's UPnP description (`/dd.xml`), its DigitalImaging document
/// (`/did.xml`) and the live-view stream (`/liveview.jpg`).
class SimHttpServer {
  SimHttpServer(this.state, this.faults, {this.fps = 20, this.frames});
  final SimCameraState state;
  final SimFaults faults;
  final int fps;

  /// Replaces the generated pattern (replay of recorded frames).
  final SimFrameSource? frames;

  /// Fixed bodies by path (replay of recorded descriptions), rewritten for the host asked.
  Map<String, (ContentType, Uint8List Function(String host))> bodies = {};

  /// Paths that serve the live-view stream (replay uses the recorded path).
  Set<String> streamPaths = {'/liveview.jpg'};

  HttpServer? _server;
  int get port => _server!.port;
  int streamsOpened = 0, framesSent = 0;
  final _open = <HttpResponse>{};
  bool _dropRequested = false;

  Future<void> start(InternetAddress address, int port) async {
    _server = await HttpServer.bind(address, port);
    _server!.listen(_handle);
  }

  Future<void> stop() async {
    await _server?.close(force: true);
  }

  /// Closes live-view streams now (the camera stopped sending).
  void dropStreams() => _dropRequested = true;

  String liveViewUrl(String host) => 'http://$host:$port/liveview.jpg';

  Future<void> _handle(HttpRequest request) async {
    final host = request.headers.host ?? '127.0.0.1';
    final fixed = bodies[request.uri.path];
    if (fixed != null) {
      request.response.headers.contentType = fixed.$1;
      request.response.add(fixed.$2(host));
      return request.response.close();
    }
    if (streamPaths.contains(request.uri.path)) return _stream(request);
    switch (request.uri.path) {
      case '/dd.xml':
        return _xml(request, description(host));
      case '/did.xml':
        return _xml(request, did());
      case '/liveview.jpg':
        return _stream(request);
      default:
        request.response.statusCode = 404;
        await request.response.close();
    }
  }

  Future<void> _xml(HttpRequest request, String body) async {
    request.response.headers.contentType = ContentType('text', 'xml', charset: 'utf-8');
    request.response.write(body);
    await request.response.close();
  }

  String description(String host) =>
      '<?xml version="1.0"?>'
      '<root xmlns="urn:schemas-upnp-org:device-1-0"><specVersion><major>1</major><minor>0</minor></specVersion>'
      '<device><deviceType>urn:schemas-upnp-org:device:Basic:1</deviceType>'
      '<friendlyName>${state.model}</friendlyName><manufacturer>Sony Corporation</manufacturer>'
      '<modelName>${state.model}</modelName><UDN>${state.udn}</UDN>'
      '<serviceList><service>'
      '<serviceType>urn:schemas-sony-com:service:DigitalImaging:1</serviceType>'
      '<serviceId>urn:schemas-sony-com:serviceId:DigitalImaging</serviceId>'
      '<SCPDURL>/did.xml</SCPDURL><controlURL>/</controlURL><eventSubURL>/</eventSubURL>'
      '</service></serviceList></device></root>';

  String did() =>
      '<?xml version="1.0"?><SonyDigitalImaging>'
      '<X_PTP_RemoteControlSupport>Enable</X_PTP_RemoteControlSupport>'
      '<X_PTP_PairingNecessity>${faults.requirePairing ? 'Necessary' : 'Unnecessary'}</X_PTP_PairingNecessity>'
      '<X_SSH_Support>Disable</X_SSH_Support></SonyDigitalImaging>';

  Future<void> _stream(HttpRequest request) async {
    final response = request.response;
    response.bufferOutput = false;
    response.headers.contentType = ContentType('image', 'jpeg');
    _open.add(response);
    streamsOpened++;
    var n = 0;
    final period = Duration(microseconds: 1000000 ~/ fps);
    try {
      while (true) {
        if (_dropRequested) {
          _dropRequested = false;
          break;
        }
        final limit = faults.liveViewDropAfterFrames;
        if (limit != null && n >= limit) break;
        final bytes = frames?.next(n) ?? _generated(n);
        response.add(bytes);
        await response.flush();
        framesSent++;
        n++;
        // One period per frame, never a catch-up burst: a starved isolate must not be answered by
        // back-to-back frames (they starve it further) and every frame must yield to the event loop.
        await Future<void>.delayed(period);
      }
      await response.close();
    } catch (_) {
      // the client went away
    } finally {
      _open.remove(response);
    }
  }

  Uint8List _generated(int n) {
    final locked = state.afActive && state.afLocked;
    return SimFrames.frame(
      SimJpeg2.cached(n),
      afX: state.afActive ? state.afX : null,
      afY: state.afActive ? state.afY : null,
      locked: locked,
    );
  }
}
