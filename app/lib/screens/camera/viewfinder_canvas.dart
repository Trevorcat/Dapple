import 'package:flutter/material.dart';

import '../../camera/core/copy.dart';
import '../../camera/viewfinder/touch_map.dart';
import '../../camera/viewfinder/viewfinder_state.dart';
import '../../theme/tokens.dart';
import '../../widgets/controls.dart';
import '../../widgets/material/paper.dart';

/// The live picture on its own black matte (an evaluation surface, not a page colour: a coloured stage would change how the
/// exposure reads), fitted whole (contain), never cropped by the controls around it. Nothing is drawn over it but
/// the AF frames, the touch-focus frame and the optional thirds grid. While
/// there is no picture it shows one quiet line and at most one action.
class ViewfinderCanvas extends StatelessWidget {
  const ViewfinderCanvas({
    super.key,
    required this.state,
    required this.grid,
    required this.touchEnabled,
    required this.onTapImage,
    required this.onCancelTouch,
    required this.onRetry,
    required this.brand,
  });
  final ViewfinderState state;
  final bool grid, touchEnabled;
  final ValueChanged<Offset> onTapImage;
  final VoidCallback onCancelTouch, onRetry;
  final String brand;

  String? get _line => switch (state.phase) {
    ViewfinderPhase.idle || ViewfinderPhase.connecting => '正在连接 $brand',
    ViewfinderPhase.waitingForFrame => '等待取景画面',
    // the picture stays (dimmed) and the count is honest: the attempt we are on, not a made-up total
    ViewfinderPhase.reconnecting => '连接中断，正在重新连接（第 ${state.reconnectAttempt < 1 ? 1 : state.reconnectAttempt} 次）',
    ViewfinderPhase.failed => state.message ?? '取景没有连上',
    ViewfinderPhase.streaming => null,
  };

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final frame = state.frame;
    final line = _line;
    return ColoredBox(
      color: Colors.black,
      child: LayoutBuilder(
        builder: (context, box) {
          final size = box.biggest;
          return Stack(
            fit: StackFit.expand,
            children: [
              if (frame != null)
                GestureDetector(
                  key: const ValueKey('viewfinder-image'),
                  behavior: HitTestBehavior.opaque,
                  onTapUp: (d) {
                    final touch = state.touchPoint;
                    if (touch != null) {
                      final at = boxPointOf(touch, size, state.frameSize);
                      if ((at - d.localPosition).distance < 36) return onCancelTouch();
                    }
                    if (!touchEnabled) return;
                    final p = imagePointOf(d.localPosition, size, state.frameSize);
                    if (p != null) onTapImage(p);
                  },
                  child: Opacity(
                    opacity: state.phase == ViewfinderPhase.reconnecting ? .4 : 1,
                    child: RawImage(image: frame, fit: BoxFit.contain, filterQuality: FilterQuality.low),
                  ),
                ),
              if (frame != null)
                IgnorePointer(
                  child: CustomPaint(
                    painter: _OverlayPainter(state, grid, c.okIcon),
                  ),
                ),
              if (line != null)
                Center(
                  child: Padding(
                    padding: const EdgeInsets.all(Sp.xl),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // a failure is information with a named cause, so it is on paper; the other states are one quiet line
                        if (state.phase == ViewfinderPhase.failed || state.phase == ViewfinderPhase.reconnecting)
                          PaperSurface(
                            padding: const EdgeInsets.symmetric(horizontal: Sp.l, vertical: Sp.m),
                            child: Text(spaced(line), key: const ValueKey('viewfinder-line'), textAlign: TextAlign.center, style: T.body(c.paperText)),
                          )
                        else
                          Text(spaced(line), key: const ValueKey('viewfinder-line'), textAlign: TextAlign.center, style: T.body(c.text2)),
                        if (state.phase == ViewfinderPhase.failed || state.phase == ViewfinderPhase.reconnecting) ...[
                          const SizedBox(height: Sp.l),
                          SizedBox(
                            width: 160,
                            child: SecondaryButton(state.phase == ViewfinderPhase.failed ? '重试' : '立即重试', key: const ValueKey('viewfinder-retry'), onPressed: onRetry),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _OverlayPainter extends CustomPainter {
  _OverlayPainter(this.s, this.grid, this.locked);
  final ViewfinderState s;
  final bool grid;
  final Color locked;

  @override
  void paint(Canvas canvas, Size size) {
    final r = containRect(size, s.frameSize);
    if (r.isEmpty) return;
    if (grid) {
      final line = Paint()
        ..color = Colors.white.withValues(alpha: .35)
        ..strokeWidth = 1;
      for (var i = 1; i < 3; i++) {
        canvas.drawLine(Offset(r.left + r.width * i / 3, r.top), Offset(r.left + r.width * i / 3, r.bottom), line);
        canvas.drawLine(Offset(r.left, r.top + r.height * i / 3), Offset(r.right, r.top + r.height * i / 3), line);
      }
    }
    for (final f in s.focusFrames) {
      final box = Rect.fromLTWH(
        r.left + f.rect.left * r.width,
        r.top + f.rect.top * r.height,
        f.rect.width * r.width,
        f.rect.height * r.height,
      );
      canvas.drawRect(
        box,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = f.locked ? locked : Colors.white,
      );
    }
    final t = s.touchPoint;
    if (t != null) {
      final at = boxPointOf(t, size, s.frameSize);
      canvas.drawRect(
        Rect.fromCenter(center: at, width: 56, height: 56),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = s.hasFocusLock ? locked : Colors.white,
      );
    }
  }

  @override
  bool shouldRepaint(_OverlayPainter old) => old.s != s || old.grid != grid;
}
