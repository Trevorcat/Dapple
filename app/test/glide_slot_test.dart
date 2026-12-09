// GlideSlot: a control that replaces another (the pad after a category change) starts where the old one stood.
import 'package:dapple/widgets/material/brush.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the replacement starts at the old value and sees the old one gone after it closes', () {
    final old = GlideSlot.open('t', () => [0.25, -0.5]);
    expect(old.start, isNull);
    final next = GlideSlot.open('t', () => [0.0, 0.0]);
    expect(next.start, [0.25, -0.5]);
    expect(next.replaced, isFalse);
    old.close('t');
    expect(next.replaced, isTrue);
    next.close('t');
    final fresh = GlideSlot.open('t', () => [1.0]);
    expect(fresh.start, isNull, reason: 'a panel opened from nothing has nothing to carry');
    fresh.close('t');
  });

  test('a second live control is not a replacement', () {
    final a = GlideSlot.open('u', () => [0.0]);
    final b = GlideSlot.open('u', () => [1.0]);
    expect(b.replaced, isFalse);
    a.close('u');
    b.close('u');
  });
}
