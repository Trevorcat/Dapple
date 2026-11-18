// The single-image HDR gain terms of one pixel: twin of hdr::gainEv (core/src/hdr_field.cpp), line by line the same as the copy in point.comp.
// Included by film_src.comp (the scene range fit in front of the film, point::filmFitBind). The includer declares the uniform block `u` with
//   vec4 h0;  strength, exposure EV, key EV, noise floor
//   vec4 h1;  clip luminance, grid w, h, bins
//   vec4 h2;  lmin, lstep, black end EV, top end EV
//   vec4 h3;  shadow lift peak, highlight pull (EV)
// and `#define HDR_AT(i)` = the float buffer that holds the grid ({normalised sum of L, normalised weight} per cell, the HdrField::g layout).
float hdrSmooth(float a, float b, float x) {
  const float t = clamp((x - a) / (b - a), 0.0, 1.0);
  return t * t * (3.0 - 2.0 * t);
}
vec2 hdrCell(int x, int y, int z) {
  const int gw = int(u.h1.y), gh = int(u.h1.z);
  const int i = ((z * gh + y) * gw + x) * 2;
  return vec2(HDR_AT(i), HDR_AT(i + 1));
}
// Film-fused form (hdr::fitTermsRow, dapple/film_fit.h): (log10 g, chroma scale - 1) of the gained pixel `v` (>= 0) at source position uv. The chroma step runs on the film's
// log exposure in film_point.comp (fitApply); the gain is exact here (the CPU reads it from a table: bilinear in (L, b)).
vec2 hdrFitTerms(vec3 v, vec2 uv) {
  const float Y = dot(v, vec3(0.2880402, 0.7118741, 0.0000857));
  const float ev = u.h0.y, key = u.h0.z, yn = u.h0.w, lo = u.h2.z, hi = u.h2.w, ls = u.h3.x, hp = u.h3.y;
  const float lc0 = log2(max(Y * exp2(-ev), 1.2e-4));
  const int gw = int(u.h1.y), gh = int(u.h1.z), nb = int(u.h1.w);
  const float gx = clamp(uv.x, 0.0, 1.0) * float(gw - 1), gy = clamp(uv.y, 0.0, 1.0) * float(gh - 1);
  const float zmax = float(nb - 1);
  const float gz = clamp((lc0 - u.h2.x) / u.h2.y, 0.0, zmax);
  const int x0 = min(int(gx), gw - 2), y0 = min(int(gy), gh - 2), z0 = min(int(gz), nb - 2);
  const float fx = gx - float(x0), fy = gy - float(y0), fz = gz - float(z0);
  vec2 nd = vec2(0.0);
  for (int dz = 0; dz < 2; ++dz)
    for (int dy = 0; dy < 2; ++dy)
      for (int dx = 0; dx < 2; ++dx) {
        const float w = (dx != 0 ? fx : 1.0 - fx) * (dy != 0 ? fy : 1.0 - fy) * (dz != 0 ? fz : 1.0 - fz);
        nd += w * hdrCell(x0 + dx, y0 + dy, z0 + dz);
      }
  const float lcc = clamp(lc0, u.h2.x, u.h2.x + zmax * u.h2.y);
  const float b = (nd.x + 0.003 * lcc) / (nd.y + 0.003) + ev;
  const float L = lc0 + ev;
  // base curve with fixed ends (hdr::baseGain)
  float gl, sl = 1.0;
  if (b < key) {
    const float r = key - lo, t = clamp((b - lo) / r, 0.0, 1.0), q = 1.0 - t;
    gl = ls * 6.75 * t * q * q;
    if (b > lo) sl = 1.0 + ls * 6.75 * (q * q - 2.0 * t * q) / r;
  } else {
    const float r = hi - key, uu = clamp((b - key) / r, 0.0, 1.0);
    gl = -hp * uu * uu;
    if (b < hi) sl = 1.0 - hp * 2.0 * uu / r;
  }
  const float lyn = log2(yn);
  if (gl > 0.0) gl *= hdrSmooth(lyn, lyn + 3.0, b);
  else if (gl < 0.0) {
    const float lcl = log2(u.h1.x);
    gl *= 1.0 - hdrSmooth(lcl - 0.4, lcl - 0.03, L);
  }
  const float kc = min(0.5 * (1.0 / max(sl, 0.4) - 1.0), 0.35);
  const float det = clamp(L - b, -1.5, 1.5) * kc * hdrSmooth(lyn + 3.0, lyn + 7.0, b);
  const float gE = gl + det;
  const float g = exp2(gE);
  float sc = 0.0;
  if (Y <= 1e-9) sc = 0.0;
  else if (g < 1.0) sc = exp2(gE * (0.4 / 3.0)) - 1.0;
  else if (g > 1.0) sc = (hdrSmooth(0.5 * yn, 12.0 * yn, Y) - 1.0) * min((g - 1.0) * 2.0, 1.0);
  return vec2(gE * 0.30102999566, sc);
}
