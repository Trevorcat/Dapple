import 'dart:async';

import 'package:flutter/foundation.dart';

import '../net/local_network.dart';
import 'camera_ftp_server.dart';
import 'ftp_backend.dart';

/// Login the camera uses to upload, taken from the user's settings.
class ReceiverCredentials {
  const ReceiverCredentials(this.port, this.user, this.password);
  final int port;
  final String user, password;
}

/// What the camera session needs to write into the camera as its FTP server.
class ReceiverInfo {
  const ReceiverInfo(
    this.host,
    this.port,
    this.user,
    this.password, {
    this.newlyStarted = false,
    this.localAddresses = const [],
  });
  final String host, user, password;
  final int port;
  final bool newlyStarted;

  /// Addresses this device actually holds, as reported by the running receiver.
  final List<String> localAddresses;
}

/// One immutable snapshot of the receiver.
class ReceiverState {
  const ReceiverState({
    this.running = false,
    this.clients = 0,
    this.authenticated = 0,
    this.peers = const [],
    this.error,
    this.addresses = const [],
    this.root,
    this.busy = false,
  });
  final bool running, busy;
  final int clients, authenticated;
  final List<String> peers;
  final String? error, root;
  final List<LocalAddress> addresses;

  static const _keep = Object();
  ReceiverState copyWith({
    bool? running,
    bool? busy,
    int? clients,
    int? authenticated,
    List<String>? peers,
    Object? error = _keep,
    List<LocalAddress>? addresses,
    Object? root = _keep,
  }) => ReceiverState(
    running: running ?? this.running,
    busy: busy ?? this.busy,
    clients: clients ?? this.clients,
    authenticated: authenticated ?? this.authenticated,
    peers: peers ?? this.peers,
    error: identical(error, _keep) ? this.error : error as String?,
    addresses: addresses ?? this.addresses,
    root: identical(root, _keep) ? this.root : root as String?,
  );
}

/// Receives the camera's photos: wraps whichever [FtpBackend] the platform
/// provides (Android service, iOS foreground server, macOS Dart server), owns
/// its start/stop/pause lifecycle and exposes its state. Ingesting the received
/// files into the library stays with the app.
class PhotoReceiver extends ChangeNotifier {
  PhotoReceiver({
    required this.backend,
    required this.credentials,
    required this.network,
    this.demo = _never,
    this.persistEnabled,
    this.beforeStart,
    this.blockedReason,
    this.describeError,
    this.toast,
  });
  static bool _never() => false;

  FtpBackend backend;
  final LocalNetwork network;
  final ReceiverCredentials Function() credentials;
  final bool Function() demo;

  /// Remembers the user's on/off choice (settings).
  final Future<void> Function(bool on)? persistEnabled;

  /// OS prompts needed before a start (notification permission on Android).
  final Future<void> Function()? beforeStart;

  /// A reason the receiver must not start now (camera Wi-Fi in use).
  final String? Function()? blockedReason;
  final String Function(Object error)? describeError;
  final void Function(String message)? toast;

  ReceiverState _state = const ReceiverState();
  ReceiverState get state => _state;
  bool get running => _state.running;
  StreamSubscription<FtpEvent>? _sub;
  bool _closed = false;

  /// Transfer events of the backend, for the app's ingest.
  Stream<FtpEvent> get events => backend.events;

  void _set(ReceiverState next) {
    _state = next;
    if (!_closed) notifyListeners();
  }

  /// Replaces parts of the state without touching the backend (tests, demo).
  void patch({
    bool? running,
    int? clients,
    int? authenticated,
    List<String>? peers,
    Object? error = ReceiverState._keep,
    List<LocalAddress>? addresses,
  }) => _set(
    _state.copyWith(
      running: running,
      clients: clients,
      authenticated: authenticated,
      peers: peers,
      error: error,
      addresses: addresses,
    ),
  );

  void listen({void Function(Object error)? onError}) {
    _sub ??= backend.events.listen(applyEvent, onError: onError);
  }

  /// Folds a backend event into the state; refreshes from the backend where the
  /// event only says something changed.
  void applyEvent(FtpEvent e) {
    if (_closed) return;
    switch (e.type) {
      case 'state':
        final running = e.running ?? _state.running;
        _set(
          _state.copyWith(
            running: running,
            error: e.error,
            authenticated: running ? null : 0,
            peers: running ? null : const [],
          ),
        );
        unawaited(refresh());
      case 'clients':
        _set(_state.copyWith(clients: e.count ?? 0));
        unawaited(refresh());
      case 'authenticated':
        _set(
          _state.copyWith(
            authenticated: _state.authenticated + 1,
            peers: [..._state.peers, ?e.peer],
          ),
        );
      case 'clientDisconnected':
        _set(
          _state.copyWith(
            authenticated: (_state.authenticated - 1).clamp(0, 1000000),
            peers: [..._state.peers]..remove(e.peer),
          ),
        );
      case 'addresses':
        network.notifyChanged();
        unawaited(refresh());
    }
  }

  Future<void> refresh() async {
    try {
      final st = await backend.status();
      _set(
        _state.copyWith(
          running: st.running,
          clients: st.clients,
          authenticated: st.authenticated,
          peers: st.peers,
          error: st.error,
          addresses: st.addresses,
          root: st.root,
        ),
      );
    } catch (_) {}
  }

  /// Turns the receiver on or off. [persist] remembers the choice.
  Future<void> setEnabled(bool on, {bool persist = true}) async {
    final blocked = on ? blockedReason?.call() : null;
    if (blocked != null) {
      _set(_state.copyWith(error: blocked));
      toast?.call(blocked);
      return;
    }
    if (_state.busy) return;
    _set(_state.copyWith(busy: true));
    try {
      if (persist) await persistEnabled?.call(on);
      if (demo()) {
        _set(_state.copyWith(running: on));
        return;
      }
      try {
        if (on) {
          await beforeStart?.call();
          final c = credentials();
          await backend.start(port: c.port, user: c.user, pass: c.password);
          await Future<void>.delayed(const Duration(milliseconds: 400));
        } else {
          await backend.stop();
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      } catch (e) {
        _set(_state.copyWith(error: describeError?.call(e) ?? '$e'));
        toast?.call('无法启动相机无线接收');
      }
      await refresh();
    } finally {
      _set(_state.copyWith(busy: false));
    }
  }

  /// Applies a changed password to a running receiver.
  Future<void> restart() async {
    if (_state.running && !demo()) await setEnabled(true, persist: false);
  }

  /// Starts the receiver if needed and reports where the camera should upload.
  Future<ReceiverInfo> acquire() async {
    final wasRunning = _state.running;
    if (!_state.running) await setEnabled(true);
    await refresh();
    if (!_state.running) throw StateError('无法开启照片接收');
    final c = credentials();
    return ReceiverInfo(
      preferredAddress(_state.addresses)?.ip ?? '',
      c.port,
      c.user,
      c.password,
      newlyStarted: !wasRunning,
      localAddresses: [for (final a in _state.addresses) a.ip],
    );
  }

  /// Stops reception without forgetting that the user wants it on.
  Future<void> pause() => setEnabled(false, persist: false);

  void clearError() {
    final b = backend;
    if (b is CameraFtpServer) b.clearError();
    _set(_state.copyWith(error: null));
  }

  @override
  void dispose() {
    _closed = true;
    unawaited(_sub?.cancel());
    super.dispose();
  }
}

