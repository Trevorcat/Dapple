import 'dart:async';

/// Deadlines for native channel calls (native sides have their own shorter
/// ones; these only make sure Dart never waits for ever on a lost reply).
class ChannelDeadlines {
  const ChannelDeadlines._();

  /// Releases and cheap reads/writes: the work is local and quick.
  static const quick = Duration(seconds: 10);

  /// A scan (native scans for 5 s).
  static const scan = Duration(seconds: 15);

  /// Hotspot start (native gives up after 30 s).
  static const hotspot = Duration(seconds: 40);

  /// GATT connect (native 45 s) and platform pairing (native 45 s).
  static const connect = Duration(seconds: 60);

  /// One GATT operation (native 30 s).
  static const gatt = Duration(seconds: 40);

  /// Joining the camera's access point (the lease layer allows 50 s).
  static const join = Duration(seconds: 60);
}

/// Awaits a native channel [call] for at most [limit]; a missing reply is a
/// [TimeoutException] naming [what], never an endless wait.
Future<T> channelCall<T>(String what, Duration limit, Future<T> Function() call) =>
    call().timeout(
      limit,
      onTimeout: () => throw TimeoutException('$what: no reply from the platform', limit),
    );
