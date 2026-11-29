import 'package:flutter/animation.dart';

import '../services/perf_probe.dart';

/// One non-overshooting motion vocabulary for editor layout, paging and zoom settle.
abstract final class EditorMotion {
  static const small = Duration(milliseconds: 150);
  static const layout = Duration(milliseconds: 350);
  static const curve = Curves.easeInOutCubic;
  static Duration duration(bool reduced) => reduced ? small : layout;
  static void mark(String kind, String phase) {
    if (!kPerfProbe) return;
    PerfProbe.log('motion_$phase', {
      'kind': kind,
      'wallUs': DateTime.now().microsecondsSinceEpoch,
    });
  }
}
