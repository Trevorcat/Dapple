#ifndef DAPPLE_MERTENS_GAMMA_GLSL
#define DAPPLE_MERTENS_GAMMA_GLSL
// Positive x^(1.f/2.2f) for the materialized FP32 gamma input used by MergeMertens.
// Each pair stores the rounded value and residual of a constant. For x=m*2^-k,
// the tables supply (1+i/64)^p, 2^(-(k%16)*p), and 2^(-16*(k/16)*p).
// The residual is required when neighboring linear channels differ by just one
// float: rounding that difference away can change the normalized saturation weight.
const uvec2 mertensCenter[64] = uvec2[](
    uvec2(0x3f800000u,0x00000000u), uvec2(0x3f80e7beu,0x33234302u), uvec2(0x3f81cd8du,0xb296cf63u),
    uvec2(0x3f82b177u,0x32a7d562u), uvec2(0x3f839388u,0x33412035u), uvec2(0x3f8473cbu,0x32cf795au),
    uvec2(0x3f85524au,0xb1b1f9f8u), uvec2(0x3f862f0fu,0xb3562b10u), uvec2(0x3f870a23u,0xb32b3172u),
    uvec2(0x3f87e38fu,0x336a9b75u), uvec2(0x3f88bb5eu,0xb2657febu), uvec2(0x3f899197u,0xb3586df3u),
    uvec2(0x3f8a6642u,0xb2924b86u), uvec2(0x3f8b3968u,0xb2e0f602u), uvec2(0x3f8c0b10u,0x32899587u),
    uvec2(0x3f8cdb42u,0x33683732u), uvec2(0x3f8daa06u,0x3177600au), uvec2(0x3f8e7762u,0xb218d112u),
    uvec2(0x3f8f435du,0xb12bfd5fu), uvec2(0x3f900dfeu,0xb2b900adu), uvec2(0x3f90d74bu,0xb2830f61u),
    uvec2(0x3f919f4au,0x333cb759u), uvec2(0x3f926602u,0x33358b04u), uvec2(0x3f932b79u,0xb31b1352u),
    uvec2(0x3f93efb3u,0x323cdb06u), uvec2(0x3f94b2b7u,0x3212a6c4u), uvec2(0x3f95748au,0x30986328u),
    uvec2(0x3f963531u,0x3282d39fu), uvec2(0x3f96f4b2u,0xb37e0e81u), uvec2(0x3f97b310u,0x3217e102u),
    uvec2(0x3f987052u,0xb337df89u), uvec2(0x3f992c7bu,0xb27d5bfeu), uvec2(0x3f99e790u,0x3327e5b5u),
    uvec2(0x3f9aa196u,0x33589a0fu), uvec2(0x3f9b5a91u,0x337237a2u), uvec2(0x3f9c1286u,0xb324fdfdu),
    uvec2(0x3f9cc977u,0x32843339u), uvec2(0x3f9d7f6au,0xb2bd2275u), uvec2(0x3f9e3462u,0xb3406183u),
    uvec2(0x3f9ee862u,0x3331b9ecu), uvec2(0x3f9f9b70u,0xb3230621u), uvec2(0x3fa04d8du,0x32f0be8cu),
    uvec2(0x3fa0febfu,0xb371be51u), uvec2(0x3fa1af07u,0xb00ccfb0u), uvec2(0x3fa25e6au,0xb0649f44u),
    uvec2(0x3fa30cebu,0xb2d19f5cu), uvec2(0x3fa3ba8du,0xb34befb7u), uvec2(0x3fa46753u,0xb36cc730u),
    uvec2(0x3fa51340u,0xb32fc5f2u), uvec2(0x3fa5be57u,0xb1e67929u), uvec2(0x3fa6689bu,0x3321e2d2u),
    uvec2(0x3fa71210u,0xb33f30ebu), uvec2(0x3fa7bab7u,0xb32bcbabu), uvec2(0x3fa86293u,0x32a21924u),
    uvec2(0x3fa909a8u,0xb2e401beu), uvec2(0x3fa9aff7u,0x328892c2u), uvec2(0x3faa5584u,0xb2dec2d8u),
    uvec2(0x3faafa50u,0x32e7fe7bu), uvec2(0x3fab9e5fu,0xb22dde2eu), uvec2(0x3fac41b2u,0x32fc76f9u),
    uvec2(0x3face44du,0xb35c41feu), uvec2(0x3fad8630u,0x32be26a4u), uvec2(0x3fae275fu,0x33324ed4u),
    uvec2(0x3faec7dcu,0x3308401fu)
);
const uvec2 mertensExponentLow[16] = uvec2[](
    uvec2(0x3f800000u,0x00000000u), uvec2(0x3f3ad03fu,0xb2be4e1au), uvec2(0x3f085344u,0x32cf1fe8u),
    uvec2(0x3ec6f6c9u,0x3252937fu), uvec2(0x3e913128u,0xb2722678u), uvec2(0x3e53e7a4u,0x31b51bf5u),
    uvec2(0x3e1aa2adu,0x31ed25cau), uvec2(0x3de1aff8u,0x301a5ccdu), uvec2(0x3da4b170u,0x315bffdbu),
    uvec2(0x3d705dc8u,0x3096e416u), uvec2(0x3d2f67abu,0xb0f16a09u), uvec2(0x3d000001u,0x2f22b250u),
    uvec2(0x3cbad040u,0x2f9542b5u), uvec2(0x3c885346u,0xb079ea1du), uvec2(0x3c46f6cbu,0x2de0b557u),
    uvec2(0x3c113129u,0xaf96504bu)
);
const uvec2 mertensExponentHigh[10] = uvec2[](
    uvec2(0x3f800000u,0x00000000u), uvec2(0x3bd3e7a6u,0x2e19964au), uvec2(0x382f67adu,0x2bc19035u),
    uvec2(0x3491312cu,0x27fa64b4u), uvec2(0x30f05dd2u,0x22e95c21u), uvec2(0x2d46f6d5u,0xa08d2519u),
    uvec2(0x29a4b17bu,0x1c87090au), uvec2(0x2608534fu,0x19f4bc87u), uvec2(0x2261b00cu,0x15768f02u),
    uvec2(0x1ebad052u,0x1235dcbau)
);
float mertensEncode(float x){
    if(!(x>0.))return 0.;
    if(x>=1.)return 1.;
    int e;
    float m=frexp(x,e)*2.;
    int k=1-e,i=min(63,int((m-1.)*64.));
    vec2 scale=fpPairMultiply(uintBitsToFloat(mertensExponentLow[k&15]),uintBitsToFloat(mertensExponentHigh[k>>4]));
    vec2 base=fpPairMultiply(scale,uintBitsToFloat(mertensCenter[i]));
    const float p=0.45454543828964233;
    float center=1.+float(i)/64.;
    precise float d=m-center;
    precise float r=d/center;
    precise float rr=fpMultiplyAdd(-r,center,d)/center;
    // The binomial tail is evaluated only on 0 <= r < 1/64. At degree six
    // the omitted terms are smaller than 2e-14, before the final FP32 rounding.
    precise float tail=-0.021831030026078224;
    tail=tail*r+0.028816958889365196;
    tail=tail*r-0.040639299899339676;
    tail=tail*r+0.06386175751686096;
    tail=tail*r-0.12396693974733353;
    precise float first=p*r;
    precise float remainder=splitProductResidual(p,r,first)+p*rr+(r*r)*tail;
    vec2 factor=fpPairAdd(vec2(1.,0.),vec2(first,remainder));
    return fpPairMultiply(base,factor).x;
}
#endif
