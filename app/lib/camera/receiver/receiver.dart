import 'dart:async';

import 'package:flutter/foundation.dart';

import '../net/trace.dart';
import '../net/local_network.dart';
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
    required FtpBackend backend,
    required this.credentials,
    required this.network,
    this.demo = _never,
    this.persistEnabled,
    this.beforeStart,
    this.blockedReason,
    this.describeError,
    this.toast,
  }) : _backend = backend; // ignore: prefer_initializing_formals
  static bool _never() => false;

  FtpBackend _backend;
  FtpBackend get backend => _backend;

  /// Swapping the backend (tests, platform wiring before start) moves the one
  /// event subscription to the new backend.
  set backend(FtpBackend value) {
    if (identical(_backend, value)) return;
    _backend = value;
    if (_sub != null) {
      unawaited(_sub!.cancel());
      _sub = null;
      attach(onError: _onError);
    }
  }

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

  void Function(Object error)? _onError;

  // The one event path: this receiver is the only subscriber of the backend's
  // events. It folds state events into [state] and re-publishes every event on
  // [events], which the app's ingest listens to (nothing else subscribes to
  // the backend).
  final StreamController<FtpEvent> _events = StreamController<FtpEvent>.broadcast();

  /// Every backend event, after the receiver has folded it into its state.
  Stream<FtpEvent> get events => _events.stream;

  /// Starts consuming the backend's events (idempotent). [onError] hears
  /// stream failures.
  void attach({void Function(Object error)? onError}) {
    _onError = onError ?? _onError;
    _sub ??= _backend.events.listen(publish, onError: (Object e, StackTrace st) {
      traceSwallowed('PhotoReceiver.events', e, st);
      _onError?.call(e);
    });
  }

  /// Folds [e] into the state and publishes it on [events]: what the backend
  /// subscription does for every event (tests and demo call it directly).
  void publish(FtpEvent e) {
    if (_closed) return;
    applyEvent(e);
    _events.add(e);
  }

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
      final st = await _backend.status();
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
    } catch (e, st) {
      traceSwallowed('PhotoReceiver.refresh', e, st);
      _set(_state.copyWith(error: describeError?.call(e) ?? '$e'));
    }
  }

  // ------------------------------------------------------------ lifecycle
  // Start/stop requests are serialised and coalesced: while one is being
  // applied, newer requests replace each other (only the latest on/off intent
  // counts) and run right after it. Every caller's future completes when the
  // queue has drained, so nobody is silently dropped.
  bool? _pendingOn;
  bool? _persistOn; // the user's latest remembered choice not yet written
  bool? _lastIntentOn;
  Future<void>? _worker;

  /// Turns the receiver on or off. [persist] remembers the choice.
  Future<void> setEnabled(bool on, {bool persist = true}) {
    final blocked = on ? blockedReason?.call() : null;
    if (blocked != null) {
      _set(_state.copyWith(error: blocked));
      toast?.call(blocked);
      return Future.value();
    }
    _pendingOn = on;
    _lastIntentOn = on;
    if (persist) _persistOn = on;
    return _worker ??= _drain();
  }

  Future<void> _drain() async {
    await null; // the caller stores this future before any of the body runs
    _set(_state.copyWith(busy: true));
    try {
      while (_pendingOn != null) {
        final on = _pendingOn!;
        _pendingOn = null;
        await _apply(on);
      }
    } finally {
      _worker = null;
      _set(_state.copyWith(busy: false));
    }
  }

  Future<void> _apply(bool on) async {
    final remember = _persistOn;
    _persistOn = null;
    try {
      if (remember != null) await persistEnabled?.call(remember);
    } catch (e, st) {
      traceSwallowed('PhotoReceiver.persist', e, st);
    }
    if (demo()) {
      _set(_state.copyWith(running: on));
      return;
    }
    try {
      if (on) {
        await beforeStart?.call();
        final c = credentials();
        await _backend.start(port: c.port, user: c.user, pass: c.password);
        await Future<void>.delayed(const Duration(milliseconds: 400));
      } else {
        await _backend.stop();
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    } catch (e) {
      _set(_state.copyWith(error: describeError?.call(e) ?? '$e'));
      toast?.call('无法启动相机无线接收');
    }
    await refresh();
  }

  /// Applies a changed password to a running receiver: starts it again with
  /// the new credentials, unless the latest intent is to be off.
  Future<void> restart() {
    final wantOn = _worker != null ? _lastIntentOn == true : _state.running;
    if (!wantOn || demo()) return _worker ?? Future.value();
    return setEnabled(true, persist: false);
  }

  /// Starts the receiver if needed and reports where the camera should upload.
  /// Waits for a start/stop in flight first.
  Future<ReceiverInfo> acquire() async {
    while (_worker != null) {
      await _worker;
    }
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
    _backend.clearError();
    _set(_state.copyWith(error: null));
  }

  @override
  void dispose() {
    _closed = true;
    unawaited(_sub?.cancel());
    unawaited(_events.close());
    super.dispose();
  }
}

