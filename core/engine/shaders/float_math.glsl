#ifndef DAPPLE_FLOAT_MATH_GLSL
#define DAPPLE_FLOAT_MATH_GLSL
#include "float_product.glsl"
// CPU-double-equivalent ProPhoto log guide. Error-free products use the
// portable split helper; native GPU fma is never used as a residual oracle.
// Compensated pairs preserve the CPU's double intermediate before its final
// FP32 guide/weight cast. This uses ordinary FP32/FMA, including GLES, rather
// than depending on optional device FP64. A one-ulp gray bias is significant
// after derivatives and fourth-power focus weights in nearly flat regions.
vec2 fpPairAdd(vec2 a,vec2 b) {
  precise float sum=a.x+b.x;
  precise float bv=sum-a.x;
  precise float error=(a.x-(sum-bv))+(b.x-bv);
  error+=a.y+b.y;
  precise float high=sum+error;
  return vec2(high,error-(high-sum));
}
vec2 fpPairMultiply(vec2 a,vec2 b) {
  precise float high=a.x*b.x;
  precise float error=splitProductResidual(a.x,b.x,high);
  error+=a.x*b.y+a.y*b.x;
  precise float rounded=high+error;
  return vec2(rounded,error-(rounded-high));
}
// Correctly rounded multiply/add from the same portable compensated pair.
// Used only where the pinned CPU explicitly contracts its operation.
float fpMultiplyAdd(float a,float b,float c) {
  return fpPairAdd(fpPairMultiply(vec2(a,0),vec2(b,0)),vec2(c,0)).x;
}
vec2 fpPairDivide(vec2 a,vec2 b) {
  precise float high=a.x/b.x;
  vec2 residual=fpPairAdd(a,-fpPairMultiply(b,vec2(high,0)));
  precise float low=(residual.x+residual.y)/b.x;
  return fpPairAdd(vec2(high,0),vec2(low,0));
}
vec2 fpPairLog1p(vec2 x) {
  vec2 value=fpPairAdd(vec2(1,0),x);
  int exponent;
  float mantissa=frexp(value.x,exponent);
  // Division avoids a subnormal scaling factor for very large finite inputs.
  vec2 m=vec2(mantissa,(value.y/value.x)*mantissa);
  if(m.x<.75){m*=2.;--exponent;}
  vec2 r=fpPairDivide(fpPairAdd(m,vec2(-1,0)),fpPairAdd(m,vec2(1,0)));
  vec2 square=fpPairMultiply(r,r);
  // log(m)=2*r*(1+r^2/3+...+r^22/23), |r|<=.2. The omitted
  // term is below 3e-19; the pair arithmetic, not native log(), sets error.
  const vec2 coefficient[11]=vec2[](
    vec2(.3333333432674408,-9.9341077586245774e-9),
    vec2(.20000000298023224,-2.9802322831784522e-9),
    vec2(.1428571492433548,-6.3862120036617398e-9),
    vec2(.1111111119389534,-8.2784229471499771e-10),
    vec2(.090909093618392944,-2.7093021159885211e-9),
    vec2(.076923079788684845,-2.8656079731348427e-9),
    vec2(.066666670143604279,-3.4769376267007601e-9),
    vec2(.058823529630899429,-2.1913472425527658e-10),
    vec2(.052631579339504242,-3.9213582381236733e-10),
    vec2(.0476190485060215,-8.8697388322955817e-10),
    vec2(.043478261679410934,-8.0984574601927761e-10));
  vec2 polynomial=coefficient[10];
  for(int i=9;i>=0;--i)polynomial=fpPairAdd(coefficient[i],fpPairMultiply(square,polynomial));
  polynomial=fpPairAdd(vec2(1,0),fpPairMultiply(square,polynomial));
  vec2 logarithm=fpPairMultiply(2.*r,polynomial);
  return fpPairAdd(logarithm,fpPairMultiply(vec2(float(exponent),0),vec2(.69314718246459961,-1.9046542121259336e-9)));
}
vec2 proPhotoLumaPair(vec3 rgb) {
  vec2 y=fpPairMultiply(vec2(rgb.r,0),vec2(.28804019093513489,9.0648653028324588e-9));
  y=fpPairAdd(y,fpPairMultiply(vec2(rgb.g,0),vec2(.71187412738800049,-2.7388001200279177e-8)));
  return fpPairAdd(y,fpPairMultiply(vec2(rgb.b,0),vec2(.000085699997725896537,2.2741034316070552e-12)));
}
float proPhotoLogLuma(vec3 rgb) {
  vec2 y=fpPairMultiply(vec2(rgb.r,0),vec2(.28804019093513489,9.0648653028324588e-9));
  y=fpPairAdd(y,fpPairMultiply(vec2(rgb.g,0),vec2(.71187412738800049,-2.7388001200279177e-8)));
  y=fpPairAdd(y,fpPairMultiply(vec2(rgb.b,0),vec2(.000085699997725896537,2.2741034316070552e-12)));
  if(y.x<0.||(y.x==0.&&y.y<=0.))return 0.;
  if(y.x<.001){
    // Stable near zero: no forming 1+y and losing its low component.
    vec2 p=vec2(-1./6.,0);
    p=fpPairAdd(vec2(.2,0),fpPairMultiply(y,p));
    p=fpPairAdd(vec2(-.25,0),fpPairMultiply(y,p));
    p=fpPairAdd(vec2(.3333333432674408,-9.9341077586245774e-9),fpPairMultiply(y,p));
    p=fpPairAdd(vec2(-.5,0),fpPairMultiply(y,p));
    p=fpPairAdd(vec2(1,0),fpPairMultiply(y,p));
    vec2 result=fpPairMultiply(y,p);return result.x+result.y;
  }
  vec2 result=fpPairLog1p(y);return result.x+result.y;
}
float positiveLog1p(float x) {
  // log(1+x) discards all contrast below half an ulp of 1. Keep the
  // original signal instead of lifting the source RGB or flooring luminance.
  if (x < .001) return x * (1.0 + x * (-.5 + x * (1.0 / 3.0 - .25 * x)));
  float onePlus = 1.0 + x;
  return log(onePlus) * (x / (onePlus - 1.0));
}
#endif
