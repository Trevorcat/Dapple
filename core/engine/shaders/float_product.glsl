#ifndef DAPPLE_FLOAT_PRODUCT_GLSL
#define DAPPLE_FLOAT_PRODUCT_GLSL
// Error-free normal-range product residual using exact 12/12-bit products.
// GLSL Fma is not assumed fused: actual mobile drivers may lower it to mul/add.
float splitProductResidual(float a,float b,float product) {
  precise float ah=uintBitsToFloat(floatBitsToUint(a)&0xfffff000u);
  precise float bh=uintBitsToFloat(floatBitsToUint(b)&0xfffff000u);
  precise float al=a-ah,bl=b-bh;
  precise float error=ah*bh-product;
  error=error+ah*bl;error=error+al*bh;error=error+al*bl;
  return error;
}
#endif
