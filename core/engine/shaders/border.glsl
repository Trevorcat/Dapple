#ifndef DAPPLE_BORDER_GLSL
#define DAPPLE_BORDER_GLSL
// Reflect101 is even. GLSL leaves % with negative operands undefined; adding
// the period after a negative remainder cannot make that operation portable.
int reflect101(int coordinate, int extent) {
  if (extent <= 1) return 0;
  int period = 2 * (extent - 1);
  int positive = abs(coordinate) % period;
  return min(positive, period - positive);
}
#endif
