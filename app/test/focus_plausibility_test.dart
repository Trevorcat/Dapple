import 'dart:math';
import 'dart:typed_data';
import 'package:dapple/services/merge_check.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  FrameProbe focus(bool left) => FrameProbe(64, 48, Float32List.fromList([
    for (var y = 0; y < 48; y++)
      for (var x = 0; x < 64; x++)
        .5 + (((x ~/ 3 + y ~/ 3) % 2 == 0) ? 1 : -1) *
            ((x < 32) == left ? .4 : .025),
  ]));
  test('complementary focus planes share local structure despite low global NCC', () {
    final a = focus(true), b = focus(false);
    expect(checkBracket([a, b]).problem, MergeProblem.notSameScene);
    expect(checkFrames('focus', [a, b]).isOk, isTrue);
  });
  test('focus keeps unrelated scenes warning and flat scenes inconclusive', () {
    FrameProbe noise(int seed) {
      final r = Random(seed);
      return FrameProbe(64, 48, Float32List.fromList(List.generate(64 * 48, (_) => r.nextDouble())));
    }
    expect(checkFrames('focus', [noise(17), noise(800)]).problem, MergeProblem.notSameScene);
    final flat = FrameProbe(64, 48, Float32List.fromList(List.filled(64 * 48, .5)));
    expect(checkFrames('focus', [flat, flat]).isOk, isTrue);
  });
}
