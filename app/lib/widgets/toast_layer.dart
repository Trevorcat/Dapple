// The toast / undo layer (docs/design/ui/components/feedback.md; ux/recovery-feedback.md C1; EDT-05): a paper strip, not a dark pill.
// With an action ("撤销", "重试") it stays at least 8 s and the timer PAUSES while the user is working in the area the action came
// from, while a finger is on the toast, and while the screen reader is on it. A plain toast stays 2.4 s. When a toast is gone the
// action is still reachable: edits through the top bar's undo, deletions through 最近删除.
import 'dart:async';

import 'package:flutter/material.dart';

import '../state/app_state.dart';
import '../theme/tokens.dart';
import 'controls.dart';
import 'material/paper.dart';
import 'material/press.dart';

/// After a pause the toast stays at least this much longer, so the user can reach the action after lifting the finger.
const Duration kToastMinAfterPause = Duration(seconds: 2);

/// Single-instance toast layer. Place inside a Stack; [bottom] is computed per screen so it never covers a primary button.
class ToastLayer extends StatefulWidget {
  const ToastLayer({super.key, required this.app, required this.bottom, this.maxWidth});
  final AppState app;
  final double bottom;
  final double? maxWidth;

  @override
  State<ToastLayer> createState() => _ToastLayerState();
}

class _ToastLayerState extends State<ToastLayer> with SingleTickerProviderStateMixin {
  static const _step = Duration(milliseconds: 100);
  Timer? _timer;
  int? _shown;
  Duration _elapsed = Duration.zero;
  bool _wasPaused = false, _onToast = false, _a11y = false;
  Toast? _ghost;
  late final AnimationController _fade = AnimationController(vsync: this, duration: const Duration(milliseconds: 200))
    ..addStatusListener((s) {
      if (s == AnimationStatus.dismissed && _ghost != null) setState(() => _ghost = null);
    });

  bool get _paused => widget.app.toastHolds.value > 0 || _onToast || _a11y;
  bool get _reduce => MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  @override
  void initState() {
    super.initState();
    widget.app.addListener(_sync);
    widget.app.toastHolds.addListener(_holdChanged);
    _sync();
  }

  @override
  void dispose() {
    widget.app.removeListener(_sync);
    widget.app.toastHolds.removeListener(_holdChanged);
    _timer?.cancel();
    _fade.dispose();
    super.dispose();
  }

  void _sync() {
    final t = widget.app.toast;
    if (t != null && t.id != _shown) {
      _shown = t.id;
      _ghost = null;
      _elapsed = Duration.zero;
      _timer?.cancel();
      _timer = Timer.periodic(_step, (_) => _tick(t));
      if (_reduce) {
        _fade.value = 1;
      } else {
        _fade.forward(from: 0);
      }
    } else if (t == null && _shown != null) {
      _timer?.cancel();
      _timer = null;
      final gone = _lastToast;
      _shown = null;
      _onToast = false;
      _a11y = false;
      if (gone != null && !_reduce) {
        _ghost = gone;
        _fade.reverse();
      } else {
        _fade.value = 0;
      }
    }
    _lastToast = t ?? _lastToast;
    if (mounted) setState(() {});
  }

  Toast? _lastToast;

  void _tick(Toast t) {
    final paused = _paused;
    if (_wasPaused && !paused) {
      // the user lifted off: leave time to reach the action
      final floor = t.duration - kToastMinAfterPause;
      if (_elapsed > floor) _elapsed = floor.isNegative ? Duration.zero : floor;
    }
    _wasPaused = paused;
    if (paused) return;
    _elapsed += _step;
    if (_elapsed >= t.duration) widget.app.clearToast(t.id);
  }

  void _holdChanged() {
    if (mounted) setState(() {});
  }

  void _setOnToast(bool v) => _onToast = v;
  void _setA11y(bool v) => _a11y = v;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final t = widget.app.toast ?? _ghost;
    return Positioned(
      left: 8,
      right: 8,
      bottom: widget.bottom,
      child: Align(
        alignment: Alignment.bottomCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: widget.maxWidth ?? double.infinity),
          child: t == null
              ? const SizedBox.shrink()
              : IgnorePointer(
                  ignoring: widget.app.toast == null,
                  child: ExcludeSemantics(
                    excluding: widget.app.toast == null,
                    child: FadeTransition(
                      opacity: _fade,
                      child: Semantics(
                        liveRegion: true,
                        container: true,
                        label: t.message,
                        onDidGainAccessibilityFocus: () => _setA11y(true),
                        onDidLoseAccessibilityFocus: () => _setA11y(false),
                        child: Listener(
                          behavior: HitTestBehavior.translucent,
                          onPointerDown: (_) => _setOnToast(true),
                          onPointerUp: (_) => _setOnToast(false),
                          onPointerCancel: (_) => _setOnToast(false),
                          child: PaperSurface(
                            radius: MatRadii.paperToast,
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(minHeight: 40),
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(16, 0, 6, 0),
                                child: Row(children: [
                                  Expanded(child: Padding(padding: const EdgeInsets.symmetric(vertical: 9), child: Text(t.message, style: T.small(c.paperText)))),
                                  if (t.actionLabel != null) _Action(app: widget.app, toast: t, onFocus: _setA11y),
                                ]),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
        ),
      ),
    );
  }
}

/// The toast's action: a text link on the paper (no control chrome on paper), 44 high, and its own semantics node so the screen
/// reader can focus and activate it separately from the message.
class _Action extends StatelessWidget {
  const _Action({required this.app, required this.toast, required this.onFocus});
  final AppState app;
  final Toast toast;
  final ValueChanged<bool> onFocus;

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    void act() {
      toast.onAction?.call();
      app.clearToast(toast.id);
    }

    return Semantics(
      container: true,
      button: true,
      label: toast.actionLabel,
      onTap: act,
      onDidGainAccessibilityFocus: () => onFocus(true),
      onDidLoseAccessibilityFocus: () => onFocus(false),
      excludeSemantics: true,
      child: Pressable(
        key: const ValueKey('toast-action'),
        onTap: act,
        focusRadius: 8,
        delayInScrollable: false,
        builder: (context, p) => ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44, minWidth: kHit),
          child: Center(
            widthFactor: 1,
            child: Opacity(
              opacity: 1 - 0.45 * p,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Text(toast.actionLabel!, style: T.small(c.glaze.action.text, w: FontWeight.w500)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Wrap the photo (or the panel) an undoable action came from: while a finger is down in it the toast's timer is paused
/// ("the user is still working here"). No layout of its own.
class ToastPauseRegion extends StatefulWidget {
  const ToastPauseRegion({super.key, required this.app, required this.child});
  final AppState app;
  final Widget child;

  @override
  State<ToastPauseRegion> createState() => _ToastPauseRegionState();
}

class _ToastPauseRegionState extends State<ToastPauseRegion> {
  final Set<int> _pointers = {};

  void _down(int id) {
    if (_pointers.isEmpty) widget.app.toastHolds.value++;
    _pointers.add(id);
  }

  void _up(int id) {
    if (!_pointers.remove(id)) return;
    if (_pointers.isEmpty) widget.app.toastHolds.value--;
  }

  @override
  void dispose() {
    if (_pointers.isNotEmpty) widget.app.toastHolds.value--;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (e) => _down(e.pointer),
        onPointerUp: (e) => _up(e.pointer),
        onPointerCancel: (e) => _up(e.pointer),
        child: widget.child,
      );
}
