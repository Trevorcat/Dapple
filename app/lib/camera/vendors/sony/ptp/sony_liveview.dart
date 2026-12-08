import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../sony_description.dart';
import 'liveview_stream.dart';
import 'ptp_session.dart';
import 'ptp_transport.dart';
import 'sony_control.dart';
import 'sony_frame_metadata.dart';
import 'sony_properties.dart';
import '../../../net/trace.dart';

export 'liveview_stream.dart';
export 'ptp_decode.dart';
export 'ptp_session.dart';
export 'ptp_transport.dart';
export '../sony_description.dart';

class SonyTransportRoute {
  SonyTransportRoute({
    required this.host,
    required this.ptpPort,
    required this.forwardedPorts,
    required this.close,
  });
  final String host;
  final int ptpPort;
  final Map<int, int> forwardedPorts;
  final Future<void> Function() close;
  Uri mapUrl(Uri cameraUrl) {
    final port = forwardedPorts[cameraUrl.port];
    final ip = InternetAddress.tryParse(host);
    if (ip == null ||
        !ip.isLoopback ||
        port == null ||
        port < 1 ||
        port > 65535) {
      throw UnsupportedError(
        'Secure route does not forward the advertised camera port',
      );
    }
    return cameraUrl.replace(host: host, port: port);
  }
}

class SonyLiveView {
  SonyLiveView({
    this.timeout = const Duration(seconds: 10),
    this.secureTransport,
    this.identityStore,
    this.onPairingRequired,
    this.requireSavedIdentity = false,
  });
  final Duration timeout;
  final Future<SonyTransportRoute> Function(String cameraHost)? secureTransport;
  final SonyPtpIdentityStore? identityStore;
  final void Function()? onPairingRequired;
  final bool requireSavedIdentity;
  SonyTransportRoute? _route;
  SonyPtpSession? _session;
  SonyFrameStream? _stream;
  StreamSubscription<void>? _sessionClosed;
  StreamSubscription<Uint8List>? _framesSub;
  StreamSubscription<SonyLiveViewFrame>? _liveFramesSub;
  SonyPropertyDataset? _properties;
  HttpClient? _discovery;
  int _generation = 0;
  final _frames = StreamController<Uint8List>.broadcast();
  final _liveFrames = StreamController<SonyLiveViewFrame>.broadcast();
  Stream<Uint8List> get frames => _frames.stream;
  Stream<SonyLiveViewFrame> get liveFrames => _liveFrames.stream;
  SonyPropertyDataset? get properties => _properties;

  Future<void> control(SonyControlCommand command) async {
    final session = _session;
    if (session == null || !session.connected) {
      throw StateError('Live view is not connected');
    }
    await session.control(command);
  }

  /// Writes one device property (SDIO_SetExtDevicePropValue).
  Future<void> writeProperty(SonyPropertyWrite write) async {
    final session = _session;
    if (session == null || !session.connected) {
      throw StateError('Live view is not connected');
    }
    await session.writeProperty(write);
  }

  /// Reads the whole property dataset again (the camera's confirmed values).
  Future<SonyPropertyDataset> refreshProperties() async {
    final session = _session;
    if (session == null || !session.connected) {
      throw StateError('Live view is not connected');
    }
    return _properties = await session.deviceProperties(force: true);
  }

  Future<void> start(Uri descriptionUrl) async {
    await stop();
    final generation = _generation;
    void checkCancelled() {
      if (generation != _generation) {
        throw StateError('Live view cancelled');
      }
    }

    SonyDescription.localUrl(descriptionUrl, descriptionUrl.toString());
    HttpClient? discovery;
    try {
      discovery = HttpClient()..connectionTimeout = timeout;
      _discovery = discovery;
      Future<String> fetch(Uri url) async {
        final r = await discovery!.getUrl(url).timeout(timeout);
        r.followRedirects = false;
        final response = await r.close().timeout(timeout);
        if (response.statusCode != 200) {
          throw HttpException('Camera description unavailable');
        }
        final bytes = BytesBuilder();
        await for (final b in response.timeout(timeout)) {
          if (bytes.length + b.length > 1024 * 1024) {
            throw const FormatException('Description too large');
          }
          bytes.add(b);
        }
        return utf8.decode(bytes.takeBytes());
      }

      final description = SonyDescription.parse(
        descriptionUrl,
        await fetch(descriptionUrl).timeout(timeout),
      );
      checkCancelled();
      Uint8List? initiatorGuid;
      if (requireSavedIdentity) {
        initiatorGuid = await (identityStore ?? SonyPtpIdentityStore.shared)
            .loadExisting()
            .timeout(timeout);
        checkCancelled();
      }
      if (description.did != null) {
        final did = await fetch(description.did!).timeout(timeout);
        checkCancelled();
        if (SonyDescription.tag(did, 'X_PTP_PairingNecessity') == 'Necessary') {
          debugPrint('SonyLiveView stage=wifi_pairing result=required');
          onPairingRequired?.call();
          initiatorGuid ??= await (identityStore ?? SonyPtpIdentityStore.shared)
              .load()
              .timeout(timeout);
          checkCancelled();
        }
        if (SonyDescription.tag(did, 'X_SSH_Support') == 'Enable' &&
            secureTransport != null) {
          final route = await secureTransport!(descriptionUrl.host)
              .then((route) async {
                if (generation != _generation) {
                  await route.close();
                  throw StateError('Live view cancelled');
                }
                return route;
              })
              .timeout(timeout);
          if (generation != _generation) {
            await route.close();
            checkCancelled();
          }
          _route = route;
        }
        SonyDescription.validateDid(
          did,
          secure: _route != null,
          wifiPairing: initiatorGuid != null,
        );
      }
      checkCancelled();
      _session = SonyPtpSession(timeout: timeout, initiatorGuid: initiatorGuid);
      debugPrint('SonyLiveView stage=ptp_handshake result=started');
      await _session!.connect(
        _route?.host ?? descriptionUrl.host,
        port: _route?.ptpPort ?? 15740,
      );
      checkCancelled();
      debugPrint('SonyLiveView stage=ptp_handshake result=accepted');
      if (!_session!.connected) {
        throw StateError('Camera control session closed during initialization');
      }
      _sessionClosed = _session!.disconnected.listen((_) {
        if (generation != _generation) return;
        _frames.addError(StateError('Camera control session closed'));
        _liveFrames.addError(StateError('Camera control session closed'));
        unawaited(stop());
      });
      final properties = await _session!.deviceProperties();
      checkCancelled();
      _properties = properties;
      _stream = SonyFrameStream(timeout: timeout);
      final liveView =
          description.liveView ??
          SonyDescription.localUrl(
            descriptionUrl,
            await _session!.liveViewUrl(),
          );
      checkCancelled();
      _liveFramesSub = _stream!.liveFrames.listen(
        (frame) {
          if (generation == _generation) _liveFrames.add(frame);
        },
        onError: (Object error, StackTrace stack) {
          if (generation == _generation) _liveFrames.addError(error, stack);
        },
      );
      _framesSub = _stream!
          .read(_route?.mapUrl(liveView) ?? liveView)
          .listen(
            (frame) {
              if (generation == _generation) _frames.add(frame);
            },
            onError: (Object e) {
              if (generation != _generation) return;
              _frames.addError(e);
              unawaited(stop());
            },
            onDone: () {
              if (generation != _generation) return;
              _frames.addError(StateError('Camera live-view stream ended'));
              _liveFrames.addError(StateError('Camera live-view stream ended'));
              unawaited(stop());
            },
          );
    } catch (e, st) {
      traceSwallowed('sony_liveview#1', e, st);
      if (generation == _generation) await stop();
      rethrow;
    } finally {
      discovery?.close(force: true);
      if (identical(_discovery, discovery)) _discovery = null;
    }
  }

  Future<void> stop() async {
    _generation++;
    final sessionClosed = _sessionClosed,
        stream = _stream,
        framesSub = _framesSub,
        liveFramesSub = _liveFramesSub,
        session = _session,
        route = _route,
        discovery = _discovery;
    _sessionClosed = null;
    _stream = null;
    _framesSub = null;
    _liveFramesSub = null;
    _properties = null;
    _session = null;
    _route = null;
    _discovery = null;
    discovery?.close(force: true);
    await sessionClosed?.cancel();
    await liveFramesSub?.cancel();
    await stream?.close();
    // The HTTP transport is already closed. An async generator can still be
    // waiting for its pending request future; do not hold Stop behind that.
    final cancelled = framesSub?.cancel();
    if (cancelled != null) unawaited(cancelled.catchError((Object e, StackTrace st) => traceSwallowed('sony_liveview#2', e, st)));
    await session?.close();
    await route?.close();
  }

  Future<void> dispose() async {
    await stop();
    await _frames.close();
    await _liveFrames.close();
  }
}
