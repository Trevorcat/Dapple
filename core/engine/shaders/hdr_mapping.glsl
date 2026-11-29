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
    // Compare (value.x-nearest, value.y) with +/-0.5 lexicographically, not
    // after adding them in float: the low part can be lost when the high part
    // is already 0.5, and the old low-sign shortcut is not equivalent.
    vec2 delta=hdrSum(value.x-nearest,value.y);
    int step=int(delta.x);
    int k=int(nearest)+step;
    vec2 fraction=hdrSum(delta.x-float(step),delta.y);
    if(fraction.x>.5||(fraction.x==.5&&(fraction.y>0.||(fraction.y==0.&&(k&1)!=0))))++k;
    if(fraction.x<-.5||(fraction.x==-.5&&(fraction.y<0.||(fraction.y==0.&&(k&1)!=0))))--k;
    return float(clamp(k>>5,-32768,32767))+float(k&31)/32.;
}
vec2 hdrProjectRaw(ivec2 pixel,vec4 h0,vec4 h1,vec4 h2,vec4 l0,vec4 l1,vec4 l2) {
    int bw=max(1,int(h0.w)),x1=pixel.x%bw;
    float x0=float(pixel.x-x1),x=float(x1),y=float(pixel.y);
    vec2 w=hdrRow(h2,l2,x0,x,y);
    if(w.x==0.&&w.y==0.)return vec2(0);
    precise float r=1./w.x;
    vec2 remainder=hdrAdd(vec2(1.,0.),-hdrMul(w,vec2(r,0.)));
    vec2 scale=hdrSum(r,(remainder.x+remainder.y)/w.x);
    vec2 raw=vec2(hdrMul(hdrRow(h0,l0,x0,x,y),scale).x,
                  hdrMul(hdrRow(h1,l1,x0,x,y),scale).x);
    return clamp(raw,vec2(-32768),vec2(32767));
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
