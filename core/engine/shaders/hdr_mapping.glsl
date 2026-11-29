#ifndef DAPPLE_HDR_MAPPING_GLSL
#define DAPPLE_HDR_MAPPING_GLSL
#include "float_product.glsl"

// OpenCV warpPerspectiveBlockline: inverse CV_64F H, then fixed-point
// interpolation coordinates. Keep the residual only for coordinate arithmetic.
// Neither weight computation nor image pyramid arithmetic changes precision.
vec2 hdrSum(float a,float b) {
    precise float s=a+b;
    precise float v=s-a;
    precise float e=(a-(s-v))+(b-v);
    return vec2(s,e);
}
vec2 hdrAdd(vec2 a,vec2 b) {
    vec2 hi=hdrSum(a.x,b.x);
    precise float low=hi.y+(a.y+b.y);
    return hdrSum(hi.x,low);
}
vec2 hdrMul(vec2 a,vec2 b) {
    precise float p=a.x*b.x;
    precise float error=splitProductResidual(a.x,b.x,p);
    precise float tail=error+(a.x*b.y+a.y*b.x);
    return hdrSum(p,tail);
}
vec2 hdrRow(vec4 high,vec4 low,float x0,float x1,float y) {
    vec2 X=hdrMul(vec2(high.x,low.x),vec2(x0,0));
    vec2 Y=hdrMul(vec2(high.y,low.y),vec2(y,0));
    vec2 start=hdrAdd(hdrAdd(X,Y),vec2(high.z,low.z));
    return hdrAdd(start,hdrMul(vec2(high.x,low.x),vec2(x1,0)));
}
float hdrTabCoordinate(vec2 value) {
    if(value.x>=2147483648.)return 32767.+31./32.;
    if(value.x<=-2147483648.)return -32768.;
    precise float nearest=roundEven(value.x);
    precise float delta=(value.x-nearest)+value.y;
    int k=int(nearest);
    if(delta>.5||(delta==.5&&(k&1)!=0))++k;
    if(delta<-.5||(delta==-.5&&(k&1)!=0))--k;
    return float(clamp(k>>5,-32768,32767))+float(k&31)/32.;
}
vec2 hdrProject64(ivec2 pixel,vec4 h0,vec4 h1,vec4 h2,vec4 l0,vec4 l1,vec4 l2) {
    int bw=max(1,int(h0.w)),x1=pixel.x%bw;
    float x0=float(pixel.x-x1),x=float(x1),y=float(pixel.y);
    vec2 w=hdrRow(h2,l2,x0,x,y);
    if(w.x==0.&&w.y==0.)return vec2(0);
    precise float r=32./w.x;
    vec2 remainder=hdrAdd(vec2(32.,0.),-hdrMul(w,vec2(r,0.)));
    vec2 scale=hdrSum(r,(remainder.x+remainder.y)/w.x);
    return vec2(hdrTabCoordinate(hdrMul(hdrRow(h0,l0,x0,x,y),scale)),
                hdrTabCoordinate(hdrMul(hdrRow(h1,l1,x0,x,y),scale)));
}
#endif
