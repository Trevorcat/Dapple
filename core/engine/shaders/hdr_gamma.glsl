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
const vec2 powLogInv[16]=vec2[](
    vec2(1.3989071846008301,-2.2454301973340307e-08),
    vec2(1.3403141498565674,3.980723239926931e-08),
    vec2(1.2864322662353516,-5.6111236546030341e-08),
    vec2(1.2367150783538818,-5.6926892311182087e-08),
    vec2(1.1906976699829102,4.6688265031846754e-08),
    vec2(1.147982120513916,-1.8458273132182512e-08),
    vec2(1.1082251071929932,3.7634222627147551e-08),
    vec2(1.0711297988891602,-5.7583422030660358e-08),
    vec2(1.0364372730255127,5.9517704098510649e-09),
    vec2(1,0),
    vec2(0.94928598403930664,-4.4654009379030413e-09),
    vec2(0.89510494470596313,-1.8450627692345734e-09),
    vec2(0.84768217802047729,-1.5985367030069142e-08),
    vec2(0.80503147840499878,6.7642013101831822e-09),
    vec2(0.76646709442138672,6.4629240847935421e-09),
    vec2(0.73142862319946289,-1.9883134916298673e-08));
const vec2 powLogCenter[16]=vec2[](
    vec2(-15.497607231140137,1.3152744138267281e-07),
    vec2(-13.522279739379883,3.9243757754547914e-07),
    vec2(-11.628013610839844,-3.0171553611069157e-07),
    vec2(-9.8084192276000977,1.6603031305351124e-07),
    vec2(-8.057830810546875,3.5917483209857437e-07),
    vec2(-6.3712048530578613,7.1043601224118902e-08),
    vec2(-4.7440323829650879,1.8351497121926741e-07),
    vec2(-3.1722636222839355,3.9420502417897296e-09),
    vec2(-1.6522500514984131,3.6214271137424703e-08),
    vec2(0,0),
    vec2(2.4027302265167236,-6.374962335797818e-09),
    vec2(5.1158804893493652,-1.7552117093089237e-07),
    vec2(7.6289491653442383,1.6047234119298537e-07),
    vec2(10.012252807617188,-4.5374094526096087e-07),
    vec2(12.278534889221191,3.6084382770695811e-07),
    vec2(14.438753128051758,4.3789432169205611e-07));
const vec2 powLogCoeff[5]=vec2[](
    vec2(9.2306423187255859,2.767692617311468e-07),
    vec2(-11.549633979797363,-1.37108493447613e-08),
    vec2(15.388751029968262,3.7715420297956825e-07),
    vec2(-23.083118438720703,-5.2129942673673213e-07),
    vec2(46.166240692138672,6.1593922140446011e-07));
const vec2 powExpCoeff[3]=vec2[](
    vec2(1.6938358839979628e-06,4.1094058392959504e-14),
    vec2(0.00023459810472559184,-6.8305017945999996e-12),
    vec2(0.021660849452018738,-5.5405603716085494e-11));
const vec2 powExpScale[32]=vec2[](
    vec2(1,0),
    vec2(1.0218971967697144,-4.811559772832652e-08),
    vec2(1.0442737340927124,4.8334701352459319e-08),
    vec2(1.0671404600143433,-5.9337519564550689e-08),
    vec2(1.0905077457427979,-1.3077540161887669e-08),
    vec2(1.1143867969512939,-5.4355401513106472e-08),
    vec2(1.1387885808944702,5.3862221349731954e-08),
    vec2(1.1637248992919922,-4.0514414711978475e-08),
    vec2(1.1892070770263672,3.7976353839397348e-08),
    vec2(1.2152473926544189,-3.2673949990069673e-08),
    vec2(1.2418577671051025,4.4968381462950902e-08),
    vec2(1.2690509557723999,1.4193333175427369e-09),
    vec2(1.2968395948410034,-4.0189993777417499e-08),
    vec2(1.3252366781234741,-3.4963732797876901e-08),
    vec2(1.3542555570602417,-1.0123349047930219e-08),
    vec2(1.3839099407196045,-5.8755772469609724e-08),
    vec2(1.4142135381698608,2.4203234305630872e-08),
    vec2(1.4451807737350464,3.3242000263555838e-08),
    vec2(1.4768261909484863,-4.5008986981898147e-08),
    vec2(1.5091644525527954,-2.4959372568744698e-08),
    vec2(1.5422108173370361,8.0709046113014438e-09),
    vec2(1.5759809017181396,-5.6610253151845313e-08),
    vec2(1.6104903221130371,9.8362171740973281e-09),
    vec2(1.6457555294036865,-5.1249721577661944e-08),
    vec2(1.6817928552627563,-2.4755327343584099e-08),
    vec2(1.7186193466186523,-4.8496174409606851e-08),
    vec2(1.7562521696090698,-9.2357703707079963e-09),
    vec2(1.7947090864181519,-1.1415044687268505e-08),
    vec2(1.8340080976486206,-1.1239278174812739e-08),
    vec2(1.8741676807403564,-4.6630056482754867e-08),
    vec2(1.9152065515518188,9.8453285524158218e-09),
    vec2(1.9571441411972046,-1.7021804410433106e-08));

// Android's libm rounds its scaled log2/exp2 approximation to FP32. A
// correctly rounded mathematical pow can differ by one ulp from that oracle.
vec2 hdrPolynomialStep(vec2 a,vec2 b,vec2 c){return fpPairAdd(fpPairMultiply(a,b),c);}
float mertensLibmEncode(float x){
    if(!(x>0.))return 0.;
    if(x>=1.)return 1.;
    uint ix=floatBitsToUint(x);int correction=0;
    if(ix<0x00800000u){ix=floatBitsToUint(x*16777216.);correction=-24*32;}
    uint tmp=ix-0x3f330000u;
    int i=int((tmp>>19)&15u),k=(int(tmp&0xff800000u)>>18)+correction;
    vec2 z=vec2(uintBitsToFloat(ix-(tmp&0xff800000u)),0.);
    vec2 r=hdrPolynomialStep(z,powLogInv[i],vec2(-1.,0.));
    vec2 r2=fpPairMultiply(r,r);
    vec2 logv=hdrPolynomialStep(r,powLogCoeff[4],fpPairAdd(powLogCenter[i],vec2(float(k),0.)));
    logv=hdrPolynomialStep(r2,hdrPolynomialStep(powLogCoeff[2],r,powLogCoeff[3]),logv);
    logv=hdrPolynomialStep(fpPairMultiply(r2,r2),hdrPolynomialStep(powLogCoeff[0],r,powLogCoeff[1]),logv);
    vec2 y=fpPairMultiply(logv,vec2(0.45454543828964233,0.));
    int n=int(round(y.x));
    vec2 t=fpPairAdd(y,vec2(-float(n),0.));
    if(t.x>.5||(t.x==.5&&t.y>0.)){++n;t=fpPairAdd(t,vec2(-1.,0.));}
    if(t.x<-.5||(t.x==-.5&&t.y<0.)){--n;t=fpPairAdd(t,vec2(1.,0.));}
    vec2 e=hdrPolynomialStep(fpPairMultiply(t,t),hdrPolynomialStep(t,powExpCoeff[0],powExpCoeff[1]),
                             hdrPolynomialStep(t,powExpCoeff[2],vec2(1.,0.)));
    return ldexp(fpPairMultiply(e,powExpScale[n&31]).x,n>>5);
}
#endif
