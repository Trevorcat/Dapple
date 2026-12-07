/// One cancellation token per operation. Owners cancel it; long-running work
/// checks it or listens to it.
class Cancellation {
  final Set<void Function()> _listeners = {};
  bool _cancelled = false;
  bool get isCancelled => _cancelled;

  /// Runs [listener] when cancelled; the returned function removes it.
  void Function() listen(void Function() listener) {
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in _listeners.toList()) {
      listener();
    }
    _listeners.clear();
  }

  void check() {
    if (_cancelled) throw StateError('操作已取消');
  }
}
