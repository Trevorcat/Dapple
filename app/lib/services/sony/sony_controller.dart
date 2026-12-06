import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;

import '../../platform/sony_camera.dart';
import 'sony_protocol.dart';
export '../../platform/sony_camera.dart';

enum SonyPhase {
  disconnected,
  connecting,
  pairing,
  paired,
  configuringAccessPoint,
  accessPointApplied,
  configuringFtp,
  configured,
  failed,
}

class SonyCameraAccessPoint {
  const SonyCameraAccessPoint({
    required this.ssid,
    required this.password,
    this.bssid,
  });
  final String ssid, password;
  final String? bssid;
  @override
  String toString() => 'SonyCameraAccessPoint(credentials redacted)';
}

class SonyFtpSettings {
  const SonyFtpSettings({
    required this.slot,
    required this.host,
    required this.port,
    required this.user,
    required this.password,
    this.name = 'Dapple',
    this.autoTransfer = true,
  });
  final int slot, port;
  final String host, user, password, name;
  final bool autoTransfer;
}

class SonyController {
  SonyController(this.platform, {this.timeout = const Duration(seconds: 30)}) {
    _subscription = platform.events.listen(
      _event,
      onError: (Object e) {
        _cancel('Bluetooth event error');
      },
    );
  }
  final SonyGatt platform;
  final Duration timeout;
  final _changes = StreamController<SonyPhase>.broadcast();
  late final StreamSubscription<Map<dynamic, dynamic>> _subscription;
  final Map<String, Completer<Uint8List>> _pending = {};
  Stream<SonyPhase> get changes => _changes.stream;
  SonyPhase phase = SonyPhase.disconnected;
  String? error, peerDeviceModel;
  bool get paired => _paired;
  bool get supportsAutoTransfer => _chars.contains(SonyProtocol.uuid('cc2d'));
  bool _paired = false, _busy = false;
  bool _remoteControlPrepared = false;
  Future<void>? _remotePreparing;
  Future<SonyCameraAccessPoint>? _cameraApPreparing;
  void Function(Uint8List)? _cameraWifiListener;
  void Function()? _cameraApAbort;
  bool _cleaningFailedConnect = false;
  Future<void>? _disconnecting;
  Future<void> _disconnectNative() {
    if (_disconnecting != null) return _disconnecting!;
    late final Future<void> task;
    task = platform.disconnect().timeout(timeout).whenComplete(() {
      if (identical(_disconnecting, task)) _disconnecting = null;
    });
    _disconnecting = task;
    return task;
  }

  int _generation = 0, _maxWrite = 20;
  Set<String> _chars = {};
  List<String> slots = [];
  void _phase(SonyPhase p) {
    phase = p;
    _changes.add(p);
  }

  void _cancel(String reason) {
    _generation++;
    _paired = false;
    _remoteControlPrepared = false;
    _cameraApAbort?.call();
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(StateError(reason));
    }
    _pending.clear();
    error = reason;
    _phase(SonyPhase.disconnected);
  }

  void _event(Map<dynamic, dynamic> e) {
    if (e['type'] == 'disconnected') {
      if (_cleaningFailedConnect) return;
      _cancel('Camera disconnected');
      return;
    }
    if (e['type'] == 'notification') {
      final c = _pending[(e['uuid'] as String).toLowerCase()];
      final b = Uint8List.fromList((e['value'] as List).cast<int>());
      if ((e['uuid'] as String).toLowerCase() == SonyProtocol.uuid('cc09')) {
        _cameraWifiListener?.call(b);
      }
      if (c != null && !c.isCompleted) {
        if ((e['uuid'] as String).toLowerCase() == SonyProtocol.uuid('cc0e') &&
            b.length >= 3 &&
            ByteData.sublistView(b).getUint16(1) != 11) {
          return; // Other initial-setting transactions share CC0E.
        }
        // Pairing state updates precede the terminal result.
        if ((e['uuid'] as String).toLowerCase() == SonyProtocol.uuid('ee03') &&
            b.length >= 4 &&
            b[3] != 2) {
          return;
        }
        c.complete(b);
      }
    }
  }

  Future<List<SonyDevice>> scan() => platform.scan().timeout(timeout);

  /// Starts the camera's own AP using CC08, independently of FTP provisioning
  /// and CCA3 remote-control permission. Completed credentials are never cached.
  /// Cancellation leaves BLE connected and never sends a Wi-Fi OFF command.
  Future<SonyCameraAccessPoint> prepareCameraAccessPoint({
    Future<void>? cancelled,
  }) {
    if (_cameraApPreparing != null) {
      if (cancelled != null) {
        final abort = _cameraApAbort;
        unawaited(cancelled.then((_) => abort?.call()));
      }
      return _cameraApPreparing!;
    }
    late final Future<SonyCameraAccessPoint> preparing;
    preparing =
        _run((g) async {
          if (!_paired) throw StateError('Connect and pair the camera first');
          _require(['cc06', 'cc07', 'cc08', 'cc09']);
          final uuid = SonyProtocol.uuid('cc09');
          SonyCameraWifiStatus? status;
          Object? failure;
          var finished = false,
              revision = 0,
              started = false,
              readingCredentials = false;
          var changed = Completer<void>();
          void wake() {
            if (!changed.isCompleted) changed.complete();
          }

          void abort() {
            if (finished) return;
            failure ??= StateError('Camera AP preparation cancelled');
            wake();
          }

          void check() {
            if (g != _generation) {
              throw StateError('Camera operation cancelled');
            }
            if (failure != null) throw failure!;
          }

          void observe(Uint8List bytes) {
            if (finished) return;
            try {
              final next = SonyProtocol.cameraWifiStatus(bytes);
              if (next == null) return;
              if (status?.state != next.state || status?.error != next.error) {
                debugPrint(
                  'SonyCameraAP stage=wifi_status state=${next.state} reason=${next.error}',
                );
              }
              status = next;
              revision++;
              if (next.state == 3 ||
                  (started &&
                      next.state == 0 &&
                      (next.error != 0 || readingCredentials))) {
                failure ??= StateError(
                  'Camera Wi-Fi unavailable (reason ${next.error})',
                );
              }
            } catch (e) {
              failure ??= e;
            }
            wake();
          }

          // A single operation deadline bounds repeated nonterminal notifications.
          final timer = Timer(timeout, () {
            failure ??= TimeoutException('Camera Wi-Fi launch timed out');
            wake();
          });
          _cameraWifiListener = observe;
          _cameraApAbort = abort;
          if (cancelled != null) unawaited(cancelled.then((_) => abort()));
          Future<T> step<T>(Future<T> Function() action) async {
            check();
            // Do not abandon an in-flight native operation on caller cancellation:
            // its ACK must finish before another serialized GATT operation starts.
            final value = await _step(action(), g);
            check();
            return value;
          }

          Future<void> waitStatus(bool Function() ready) async {
            while (true) {
              check();
              if (ready()) return;
              final wait = changed.future;
              await wait;
              changed = Completer<void>();
            }
          }

          try {
            await step(() => platform.notify(uuid, true));
            final beforeRead = revision;
            final initial = await step(() => platform.read(uuid));
            // A notification received during the read is newer than its snapshot.
            if (revision == beforeRead) observe(initial);
            await waitStatus(() => status != null);
            check();
            if (status!.state == 3) {
              throw StateError('Camera Wi-Fi is terminating');
            }
            started = true;
            if (status!.state != 1) {
              // Original TurningWifiOnState also writes ON for an already launched
              // AP, then reuses that state after the successful write callback.
              await step(() => _write('cc08', Uint8List.fromList([1]), g));
            }
            await waitStatus(() => status?.state == 2);
            readingCredentials = true;
            final ssid = SonyProtocol.cameraWifiCredential(
              await step(() => platform.read(SonyProtocol.uuid('cc06'))),
            );
            final password = SonyProtocol.cameraWifiCredential(
              await step(() => platform.read(SonyProtocol.uuid('cc07'))),
            );
            final bssid = _chars.contains(SonyProtocol.uuid('cc0c'))
                ? SonyProtocol.cameraWifiBssid(
                    await step(() => platform.read(SonyProtocol.uuid('cc0c'))),
                  )
                : null;
            check();
            if (status?.state != 2) throw StateError('Camera Wi-Fi stopped');
            debugPrint('SonyCameraAP stage=credentials result=ready');
            return SonyCameraAccessPoint(
              ssid: ssid,
              password: password,
              bssid: bssid,
            );
          } finally {
            finished = true;
            timer.cancel();
            _cameraWifiListener = null;
            _cameraApAbort = null;
            try {
              await platform.notify(uuid, false).timeout(timeout);
            } catch (_) {}
          }
        }).whenComplete(() {
          if (identical(_cameraApPreparing, preparing)) {
            _cameraApPreparing = null;
          }
        });
    _cameraApPreparing = preparing;
    return preparing;
  }

  /// Temporary smartphone-control permission is owned by the BLE connection.
  /// Viewfinder cancellation never sends OFF, so an old view cannot disable a
  /// later attempt sharing this same connection.
  Future<void> prepareRemoteControl() {
    if (_paired && _remoteControlPrepared) return Future<void>.value();
    if (_remotePreparing != null) return _remotePreparing!;
    late final Future<void> preparing;
    preparing =
        _run((generation) async {
          if (!_paired) throw StateError('Connect and pair the camera first');
          _require(['cc0e', 'cca3']);
          debugPrint('SonyRemoteControl stage=temporary_enable result=started');
          await _result(
            'cc0e',
            generation,
            () => _write('cca3', Uint8List.fromList([3, 0, 0, 1]), generation),
            (bytes) {
              if (bytes.length != 8 ||
                  bytes[0] != 7 ||
                  ByteData.sublistView(bytes).getUint16(1) != 11) {
                throw const FormatException(
                  'Invalid smartphone-control result',
                );
              }
              if (bytes[3] != 1) {
                final reason = ByteData.sublistView(bytes).getUint32(4);
                debugPrint(
                  'SonyRemoteControl stage=temporary_enable result=rejected reason=$reason',
                );
                throw StateError(
                  'Camera refused smartphone control (reason $reason)',
                );
              }
            },
          );
          if (generation != _generation) {
            throw StateError('Remote preparation cancelled');
          }
          _remoteControlPrepared = true;
          debugPrint(
            'SonyRemoteControl stage=temporary_enable result=confirmed',
          );
        }).whenComplete(() {
          if (identical(_remotePreparing, preparing)) _remotePreparing = null;
        });
    _remotePreparing = preparing;
    return preparing;
  }

  void _require(Iterable<String> ids) {
    for (final id in ids) {
      if (!_chars.contains(SonyProtocol.uuid(id))) {
        throw UnsupportedError(
          'Camera lacks $id; this firmware/provisioning protocol is unsupported',
        );
      }
    }
  }

  Future<T> _run<T>(
    Future<T> Function(int generation) body, {
    bool closeOnFailure = false,
  }) async {
    if (_busy) throw StateError('A camera operation is already running');
    _busy = true;
    final g = _generation;
    error = null;
    try {
      return await body(g);
    } catch (e) {
      if (g == _generation) {
        if (closeOnFailure) {
          _paired = false;
          _chars.clear();
          slots = [];
          _cleaningFailedConnect = true;
          try {
            await _disconnectNative();
          } catch (_) {
            /* Preserve the original pairing error. */
          } finally {
            _cleaningFailedConnect = false;
          }
        }
        if (g != _generation) rethrow;
        error = e is TimeoutException
            ? 'Camera operation timed out'
            : e.toString();
        _phase(SonyPhase.failed);
      }
      rethrow;
    } finally {
      _busy = false;
    }
  }

  Future<T> _step<T>(Future<T> action, int g) async {
    if (g != _generation) throw StateError('Camera operation cancelled');
    final r = await action.timeout(timeout);
    if (g != _generation) throw StateError('Camera operation cancelled');
    return r;
  }

  Future<void> _write(String id, Uint8List b, int g) async {
    if (g != _generation) {
      throw StateError('Camera operation cancelled');
    }
    if (b.length > _maxWrite) {
      throw StateError(
        'Camera BLE write limit $_maxWrite bytes; value requires ${b.length}. Reconnect with a larger MTU.',
      );
    }
    await _step(platform.write(SonyProtocol.uuid(id), b), g);
  }

  Future<void> _result(
    String id,
    int g,
    Future<void> Function() send,
    void Function(Uint8List) check,
  ) async {
    final uuid = SonyProtocol.uuid(id), c = Completer<Uint8List>();
    _pending[uuid] = c;
    // Attach the error handler before native calls can disconnect.
    final response = c.future.timeout(timeout);
    unawaited(response.then<void>((_) {}, onError: (Object _) {}));
    try {
      await _step(platform.notify(uuid, true), g);
      await send();
      check(await _step(response, g));
    } finally {
      _pending.remove(uuid);
      try {
        await platform.notify(uuid, false).timeout(timeout);
      } catch (_) {}
    }
  }

  Future<void> connect(
    SonyDevice device, {
    bool previouslyPaired = false,
  }) => _run((g) async {
    _paired = false;
    _remoteControlPrepared = false;
    slots = [];
    peerDeviceModel = null;
    _phase(SonyPhase.connecting);
    _maxWrite = await _step(platform.connect(device.id), g);
    _chars = (await _step(
      platform.characteristics(),
      g,
    )).map((e) => e.toLowerCase()).toSet();
    _require(
      previouslyPaired ? ['cc0b', 'cc40'] : ['ee01', 'ee03', 'ee04', 'cc40'],
    );
    if (!previouslyPaired) _phase(SonyPhase.pairing);
    final info = await _step(
      platform.read(SonyProtocol.uuid(previouslyPaired ? 'cc0b' : 'ee04')),
      g,
    );
    peerDeviceModel = previouslyPaired
        ? ascii.decode(info)
        : SonyProtocol.cameraModel(info);
    if (peerDeviceModel != 'ILCE-7RM5') {
      throw UnsupportedError(
        'This setup supports ILCE-7RM5; camera reported $peerDeviceModel',
      );
    }
    if (!previouslyPaired) {
      await _result(
        'ee03',
        g,
        () async {
          final handled = await _step(platform.beginPairing(), g);
          if (!handled) {
            await _write('ee01', Uint8List.fromList([6, 8, 1, 0, 0, 0, 0]), g);
          }
        },
        (b) {
          if (b.length < 8 ||
              b[0] != 7 ||
              b[1] != 0 ||
              b[2] != 0 ||
              b[3] != 2) {
            throw const FormatException('Invalid pairing result');
          }
          if (ByteData.sublistView(b).getUint32(4) != 1) {
            throw StateError('Camera pairing was rejected');
          }
        },
      );
    }
    final list = await _step(platform.read(SonyProtocol.uuid('cc40')), g);
    slots = SonyProtocol.ftpSlots(list);
    if (kDebugMode) debugPrint(SonyProtocol.ftpSlotStructure(list));
    _paired = true;
    _phase(SonyPhase.paired);
  }, closeOnFailure: true);
  Future<String> readCameraUuid() => _run((g) async {
    if (!_paired) throw StateError('Pair the camera first');
    final bytes = await _step(platform.read(SonyProtocol.uuid('cca2')), g);
    if (bytes.length != 16) throw const FormatException('Invalid camera UUID length');
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return 'uuid:${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  });

  Future<void> configureAccessPoint({
    required String ssid,
    required String password,
  }) => _run((g) async {
    if (!_paired) throw StateError('Pair the camera first');
    if (utf8.encode(ssid).isEmpty ||
        utf8.encode(ssid).length > 32 ||
        utf8.encode(password).length > 128) {
      throw ArgumentError('Wi-Fi credentials exceed camera limits');
    }
    if ([
      SonyProtocol.text(ssid),
      SonyProtocol.text(password),
    ].any((b) => b.length > _maxWrite)) {
      throw StateError('Wi-Fi field exceeds negotiated BLE write limit');
    }
    _require(['cc71', 'cc72', 'cc73', 'cc74', 'cc75', 'cc76', 'cc77']);
    _phase(SonyPhase.configuringAccessPoint);
    await _result('cc71', g, () async {
      await _write('cc72', Uint8List.fromList([3, 0, 0, 0]), g);
      for (final e in {
        'cc73': SonyProtocol.text(ssid),
        'cc74': SonyProtocol.text(password),
        'cc75': SonyProtocol.number(0),
        'cc76': SonyProtocol.number(0),
        'cc77': SonyProtocol.number(1),
      }.entries) {
        await _write(e.key, e.value, g);
      }
      await _write('cc72', Uint8List.fromList([3, 0, 0, 1]), g);
    }, SonyProtocol.apResult);
    _phase(SonyPhase.accessPointApplied);
  });
  Future<void> configureFtp(SonyFtpSettings s) => _run((g) async {
    if (!_paired) throw StateError('Pair the camera first');
    if (s.slot < 1 || s.slot > slots.length || s.slot > 255) {
      throw ArgumentError('Select an existing FTP slot');
    }
    if (slots[s.slot - 1].contains('\u0000')) {
      throw ArgumentError('Selected FTP slot is an unavailable marker');
    }
    if (s.port < 1 || s.port > 65535) throw ArgumentError('Invalid FTP port');
    final fields = {
      'cc23': SonyProtocol.text(s.name),
      'cc24': SonyProtocol.text(s.host),
      'cc25': SonyProtocol.number(0),
      // The camera port uses the original String field, not a numeric selector.
      'cc27': SonyProtocol.text(s.port.toString()),
      'cc28': SonyProtocol.text(''),
      'cc29': SonyProtocol.number(0),
      'cc2a': SonyProtocol.number(0),
      'cc2b': SonyProtocol.text(s.user),
      'cc2c': SonyProtocol.text(s.password),
    };
    _require(['cc21', 'cc22', ...fields.keys]);
    // Preflight the entire transaction before modifying camera state.
    if (fields.values.any((b) => b.length > _maxWrite)) {
      throw StateError('FTP field exceeds negotiated BLE write limit');
    }
    _phase(SonyPhase.configuringFtp);
    await _result('cc21', g, () async {
      await _write('cc22', Uint8List.fromList([4, 0, 0, s.slot, 0]), g);
      if (_chars.contains(SonyProtocol.uuid('cc32'))) {
        await _write('cc32', SonyProtocol.number(s.slot, width: 2), g);
      }
      if (supportsAutoTransfer) {
        await _write('cc2d', SonyProtocol.number(s.autoTransfer ? 1 : 0), g);
      }
      for (final e in fields.entries) {
        await _write(e.key, e.value, g);
      }
      if (_chars.contains(SonyProtocol.uuid('cc34'))) {
        await _write('cc34', SonyProtocol.number(0), g);
      }
      await _write('cc22', Uint8List.fromList([4, 0, 0, 0, 1]), g);
    }, SonyProtocol.ftpResult);
    slots[s.slot - 1] = s.name;
    _phase(SonyPhase.configured);
  });
  Future<void> disconnect() async {
    _cancel('Disconnected');
    await _disconnectNative();
  }

  Future<void> dispose() async {
    await disconnect();
    await _subscription.cancel();
    await _changes.close();
  }
}
