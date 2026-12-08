import 'dart:async';

import 'package:dapple/camera/viewfinder/viewfinder_attempt.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a command that throws fails only itself; the ones queued after it still run, in order', () async {
    final a = ViewfinderAttempt(Completer<void>());
    final ran = <int>[];
    final failed = a.enqueue(() async {
      ran.add(1);
      throw StateError('camera went away');
    });
    final next = a.enqueue(() async => ran.add(2));
    final last = a.enqueue(() async => ran.add(3));
    await expectLater(failed, throwsStateError);
    await next;
    await last;
    expect(ran, [1, 2, 3]);
    expect(a.busy, isFalse);
  });
}
