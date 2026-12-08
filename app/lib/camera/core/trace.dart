import 'package:flutter/foundation.dart';

/// Optional sink for swallowed errors (tests and diagnostics set it).
void Function(String where, Object error, StackTrace? stack)? swallowedErrorHook;

/// The one place where an error that is deliberately not propagated is
/// recorded: a debug print plus the optional [swallowedErrorHook]. Use it
/// instead of an empty `catch (_) {}` anywhere under `camera/`.
void traceSwallowed(String where, Object error, [StackTrace? stack]) {
  debugPrint('Camera swallowed [$where]: $error');
  swallowedErrorHook?.call(where, error, stack);
}
