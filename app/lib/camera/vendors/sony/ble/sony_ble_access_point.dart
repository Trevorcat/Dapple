part of 'sony_ble.dart';

/// Starting the camera's own access point over BLE (CC08). Shares the BLE
/// connection state of [SonyBle]; the state it owns for the preparation lives here.
mixin SonyBleAccessPoint {
  SonyGatt get platform;
  Duration get timeout;
  int get _generation;
  bool get _paired;
  Set<String> get _chars;
  void _require(Iterable<String> ids);
  Future<T> _run<T>(
    Future<T> Function(int generation) body, {
    bool closeOnFailure,
  });
  Future<T> _step<T>(Future<T> action, int g);
  Future<void> _write(String id, Uint8List b, int g);

  Future<SonyCameraAccessPoint>? _cameraApPreparing;
  void Function(Uint8List)? _cameraWifiListener;
  void Function()? _cameraApAbort;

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
            } catch (e, st) { traceSwallowed('sony_ble_access_point#1', e, st); }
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
}
