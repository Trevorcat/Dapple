#include "spatial.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

#include "engine/nodes/detail/detail.h"
#include "src/support/parallel.h"

namespace dapple {

namespace {

using Plane = std::vector<float>;

// Reusable full-size planes (page-faulting fresh 10 MB buffers costs more than the filters).
Plane& arena(int slot) {
  static thread_local Plane planes[6];
  return planes[slot];
}

constexpr float kR = 0.2126729f, kG = 0.7151522f, kB = 0.0721750f;

inline float clamp01(float v) { return v < 0.f ? 0.f : (v > 1.f ? 1.f : v); }

// --------------------------------------------------------------------------- box blur ---

// Horizontal running-sum blur with replicated edges. The running sum is a double: floats add and subtract exactly in it, so an output depends only on
// its own window (a float sum carried its rounding error along the whole row / column: one changed pixel flipped codes 60 px away).
void boxH(const float* src, float* dst, int w, int h, int r) {
  const double inv = 1.0 / double(2 * r + 1);
  parallelFor(
      h,
      [&](int y) {
        const float* s = src + std::size_t(y) * w;
        float* d = dst + std::size_t(y) * w;
        double sum = double(r + 1) * double(s[0]);
        for (int i = 1; i <= r; ++i) sum += s[std::min(i, w - 1)];
        for (int x = 0; x < w; ++x) {
          d[x] = float(sum * inv);
          sum += double(s[std::min(x + r + 1, w - 1)]);
          sum -= double(s[std::max(x - r, 0)]);
        }
      },
      4);
}

// Vertical running-sum blur, processing strips of columns so memory access stays contiguous.
void boxV(const float* src, float* dst, int w, int h, int r) {
  constexpr int kStrip = 64;
  const double inv = 1.0 / double(2 * r + 1);
  const int strips = (w + kStrip - 1) / kStrip;
  parallelFor(strips, [&](int sIdx) {
    const int x0 = sIdx * kStrip, n = std::min(kStrip, w - x0);
    double sum[kStrip];
    const float* top = src + x0;
    for (int j = 0; j < n; ++j) sum[j] = double(r + 1) * double(top[j]);
    for (int i = 1; i <= r; ++i) {
      const float* row = src + std::size_t(std::min(i, h - 1)) * w + x0;
      for (int j = 0; j < n; ++j) sum[j] += row[j];
    }
    for (int y = 0; y < h; ++y) {
      float* d = dst + std::size_t(y) * w + x0;
      const float* add = src + std::size_t(std::min(y + r + 1, h - 1)) * w + x0;
      const float* sub = src + std::size_t(std::max(y - r, 0)) * w + x0;
      for (int j = 0; j < n; ++j) {
        d[j] = float(sum[j] * inv);
        sum[j] += double(add[j]);
        sum[j] -= double(sub[j]);
      }
    }
  });
}

// In-place blur: `iters` passes of box(r) in both directions (2 passes ~ triangle, 3 ~ gaussian).
void boxBlur(Plane& data, Plane& tmp, int w, int h, int r, int iters) {
  r = std::max(1, r);
  tmp.resize(data.size());
  for (int i = 0; i < iters; ++i) {
    boxH(data.data(), tmp.data(), w, h, r);
    boxV(tmp.data(), data.data(), w, h, r);
  }
}

// Gaussian blur src -> dst (tmp is scratch). Direct kernel for small sigma, 3 boxes otherwise.
// boxR > 0: three box iterations of that radius (sigma > 2.6), else a direct kernel of half width R (the Detail block decides)
void gaussBlur(const Plane& src, Plane& dst, Plane& tmp, int w, int h, float sigma, int boxR, int R) {
  dst.resize(src.size());
  tmp.resize(src.size());
  if (boxR > 0) {
    dst = src;
    boxBlur(dst, tmp, w, h, boxR, 3);
    return;
  }
  std::vector<float> k(2 * R + 1);
  float s = 0.f;
  for (int i = -R; i <= R; ++i) s += (k[i + R] = std::exp(-0.5f * float(i * i) / (sigma * sigma)));
  for (float& v : k) v /= s;
  parallelFor(
      h,
      [&](int y) {
        const float* in = src.data() + std::size_t(y) * w;
        float* out = tmp.data() + std::size_t(y) * w;
        for (int x = 0; x < w; ++x) {
          float acc = 0.f;
          if (x >= R && x < w - R) {
            for (int i = -R; i <= R; ++i) acc += k[i + R] * in[x + i];
          } else {
            for (int i = -R; i <= R; ++i) acc += k[i + R] * in[std::clamp(x + i, 0, w - 1)];
          }
          out[x] = acc;
        }
      },
      4);
  parallelFor(
      h,
      [&](int y) {
        float* out = dst.data() + std::size_t(y) * w;
        for (int x = 0; x < w; ++x) out[x] = 0.f;
        for (int i = -R; i <= R; ++i) {
          const float* in = tmp.data() + std::size_t(std::clamp(y + i, 0, h - 1)) * w;
          const float kk = k[i + R];
          for (int x = 0; x < w; ++x) out[x] += kk * in[x];
        }
      },
      4);
}

// -------------------------------------------------------------- low resolution helpers ---

struct Axis {
  std::vector<int> i0, i1;
  std::vector<float> t;
};

// Bilinear sampling positions of a low-res grid (factor f) for every full-res coordinate.
Axis makeAxis(int n, int ln, int f) {
  Axis a;
  a.i0.resize(n);
  a.i1.resize(n);
  a.t.resize(n);
  for (int i = 0; i < n; ++i) {
    const float p = std::clamp((float(i) + 0.5f) / float(f) - 0.5f, 0.f, float(ln - 1));
    const int i0 = std::min(int(p), ln - 1);
    a.i0[i] = i0;
    a.i1[i] = std::min(i0 + 1, ln - 1);
    a.t[i] = p - float(i0);
  }
  return a;
}

inline float sampleLow(const float* low, int lw, const Axis& ax, const Axis& ay, int x, int y) {
  const float* r0 = low + std::size_t(ay.i0[y]) * lw;
  const float* r1 = low + std::size_t(ay.i1[y]) * lw;
  const float tx = ax.t[x], ty = ay.t[y];
  const float a = r0[ax.i0[x]] + (r0[ax.i1[x]] - r0[ax.i0[x]]) * tx;
  const float b = r1[ax.i0[x]] + (r1[ax.i1[x]] - r1[ax.i0[x]]) * tx;
  return a + (b - a) * ty;
}

// Area average of `ch` interleaved channels by integer factor f.
void downscale(const float* src, int ch, int w, int h, int f, std::vector<float>& dst, int& lw, int& lh) {
  lw = (w + f - 1) / f;
  lh = (h + f - 1) / f;
  dst.assign(std::size_t(lw) * lh * ch, 0.f);
  parallelFor(lh, [&](int ly) {
    const int y0 = ly * f, y1 = std::min(h, y0 + f);
    for (int lx = 0; lx < lw; ++lx) {
      const int x0 = lx * f, x1 = std::min(w, x0 + f);
      float acc[3] = {0.f, 0.f, 0.f};
      for (int y = y0; y < y1; ++y) {
        const float* row = src + (std::size_t(y) * w + x0) * ch;
        for (int x = x0; x < x1; ++x)
          for (int c = 0; c < ch; ++c) acc[c] += row[(x - x0) * ch + c];
      }
      const float inv = 1.f / float((y1 - y0) * (x1 - x0));
      for (int c = 0; c < ch; ++c) dst[(std::size_t(ly) * lw + lx) * ch + c] = acc[c] * inv;
    }
  });
}

void lumaOf(const ImageF& img, Plane& Y) {
  const int w = img.width, h = img.height;
  Y.resize(std::size_t(w) * h);
  parallelFor(
      h,
      [&](int y) {
        const float* p = img.row(y);
        float* o = Y.data() + std::size_t(y) * w;
        for (int x = 0; x < w; ++x) o[x] = kR * p[3 * x] + kG * p[3 * x + 1] + kB * p[3 * x + 2];
      },
      8);
}

// --------------------------------------------------------------------- noise reduction ---

// Edge-stopped blend towards a blurred copy. Strong where the pixel agrees with its
// neighbourhood (flat, noisy), weak where it differs (edges).
// radius / blend / inv2: the NRLuma block (core/engine/nodes/nr/nr.cpp lumaFor)
void denoiseLuma(ImageF& img, Plane& Y, Plane& tmp, int r, float blend, float inv2) {
  const int w = img.width, h = img.height;
  Plane& Yb = arena(3);
  Yb = Y;
  boxBlur(Yb, tmp, w, h, r, 2);
  parallelFor(
      h,
      [&](int y) {
        float* p = img.row(y);
        float* yy = Y.data() + std::size_t(y) * w;
        const float* yb = Yb.data() + std::size_t(y) * w;
        for (int x = 0; x < w; ++x) {
          const float e = yy[x] - yb[x];
          const float k = blend / (1.f + e * e * inv2);
          const float d = -e * k;
          p[3 * x] = clamp01(p[3 * x] + d);
          p[3 * x + 1] = clamp01(p[3 * x + 1] + d);
          p[3 * x + 2] = clamp01(p[3 * x + 2] + d);
          yy[x] += d;
        }
      },
      8);
}

// factor / rl / rY / blend / inv2: the NRChroma block (core/engine/nodes/nr/nr.cpp chromaFor)
void denoiseChroma(ImageF& img, const Plane& Y, int f, int rl, int rY, float blend, float inv2) {
  const int w = img.width, h = img.height;
  std::vector<float> low;
  int lw = 0, lh = 0;
  downscale(img.data.data(), 3, w, h, f, low, lw, lh);
  const std::size_t LN = std::size_t(lw) * lh;
  Plane u(LN), v(LN), yb(LN), tmp;
  for (std::size_t i = 0; i < LN; ++i) {
    const float yy = kR * low[3 * i] + kG * low[3 * i + 1] + kB * low[3 * i + 2];
    yb[i] = yy;
    u[i] = low[3 * i] - yy;
    v[i] = low[3 * i + 2] - yy;
  }
  boxBlur(u, tmp, lw, lh, rl, 2);
  boxBlur(v, tmp, lw, lh, rl, 2);
  boxBlur(yb, tmp, lw, lh, rY, 2);
  const Axis ax = makeAxis(w, lw, f), ay = makeAxis(h, lh, f);
  parallelFor(
      h,
      [&](int y) {
        float* p = img.row(y);
        const float* yy = Y.data() + std::size_t(y) * w;
        for (int x = 0; x < w; ++x) {
          const float Yv = yy[x];
          const float e = Yv - sampleLow(yb.data(), lw, ax, ay, x, y);
          const float k = blend / (1.f + e * e * inv2);
          const float R0 = p[3 * x], B0 = p[3 * x + 2];
          const float un = (R0 - Yv) + (sampleLow(u.data(), lw, ax, ay, x, y) - (R0 - Yv)) * k;
          const float vn = (B0 - Yv) + (sampleLow(v.data(), lw, ax, ay, x, y) - (B0 - Yv)) * k;
          const float R = Yv + un, B = Yv + vn;
          p[3 * x] = clamp01(R);
          p[3 * x + 2] = clamp01(B);
          p[3 * x + 1] = clamp01((Yv - kR * R - kB * B) / kG);
        }
      },
      8);
}

// --------------------------------------------------------------------------- dehaze ---

// Frame-global part of the dehaze (dark channel on the 1/4 grid, airlight, transmission). The 1/4 grid of the picture is
// the only thing the solve reads, so a tiled run accumulates it tile by tile and solves once.
// rm / rb / omega: the Dehaze block (core/engine/nodes/dehaze/dehaze.cpp)
void dehazeSolve(const std::vector<float>& low, int lw, int lh, int rm, int rb, float omega, DehazeSolve& sv) {
  const std::size_t LN = std::size_t(lw) * lh;
  // dark channel: per-pixel min over RGB, min filter, smoothing
  Plane dc(LN), tmp(LN);
  for (std::size_t i = 0; i < LN; ++i) dc[i] = std::min({low[3 * i], low[3 * i + 1], low[3 * i + 2]});
  for (int y = 0; y < lh; ++y)
    for (int x = 0; x < lw; ++x) {
      float m = 1.f;
      for (int i = -rm; i <= rm; ++i) m = std::min(m, dc[std::size_t(y) * lw + std::clamp(x + i, 0, lw - 1)]);
      tmp[std::size_t(y) * lw + x] = m;
    }
  for (int y = 0; y < lh; ++y)
    for (int x = 0; x < lw; ++x) {
      float m = 1.f;
      for (int i = -rm; i <= rm; ++i) m = std::min(m, tmp[std::size_t(std::clamp(y + i, 0, lh - 1)) * lw + x]);
      dc[std::size_t(y) * lw + x] = m;
    }
  boxBlur(dc, tmp, lw, lh, rb, 2);
  // airlight: mean colour of the pixels with the highest dark channel
  float mx = 0.f;
  for (float v : dc) mx = std::max(mx, v);
  double air[3] = {0, 0, 0};
  int cnt = 0;
  for (std::size_t i = 0; i < LN; ++i)
    if (dc[i] >= 0.96f * mx) {
      for (int c = 0; c < 3; ++c) air[c] += low[3 * i + c];
      ++cnt;
    }
  for (int c = 0; c < 3; ++c) sv.A[c] = std::clamp(cnt ? float(air[c] / cnt) : 1.f, 0.7f, 1.f);
  const float Amin = std::min({sv.A[0], sv.A[1], sv.A[2]});
  sv.t.resize(LN);
  for (std::size_t i = 0; i < LN; ++i) sv.t[i] = std::clamp(1.f - omega * dc[i] / Amin, 0.25f, 1.f);
  sv.lw = lw;
  sv.lh = lh;
  sv.valid = true;
}

// `img` is a window at (ox, oy) of a frame of fw x fh pixels; the solve was made on the whole frame.
void dehazeApply(ImageF& img, int ox, int oy, int fw, int fh, const DehazeSolve& sv) {
  const int w = img.width, h = img.height;
  const Axis ax = makeAxis(fw, sv.lw, 4), ay = makeAxis(fh, sv.lh, 4);
  parallelFor(
      h,
      [&](int y) {
        float* p = img.row(y);
        for (int x = 0; x < w; ++x) {
          const float inv = 1.f / sampleLow(sv.t.data(), sv.lw, ax, ay, ox + x, oy + y);
          for (int c = 0; c < 3; ++c) p[3 * x + c] = clamp01((p[3 * x + c] - sv.A[c]) * inv + sv.A[c]);
        }
      },
      8);
}

void dehazeVeil(ImageF& img, float k, float air) {  // amount < 0: add haze (veil of light grey, weight k)
  const int w = img.width, h = img.height;
  parallelFor(
      h,
      [&](int y) {
        float* p = img.row(y);
        for (int i = 0; i < 3 * w; ++i) p[i] = p[i] * (1.f - k) + air * k;
      },
      8);
}

// ------------------------------------------------------- clarity / texture / sharpening ---

// Frame-global part of the guided filter: the linear coefficients a, b on the 1/4 grid, solved from the 1/4 grid of the
// luminance (`low`, lw x lh). A tiled run accumulates `low` tile by tile and solves once.
// r / eps: the Detail block's guided radius and engine::detail::kGuidedEps
void guidedSolve(const std::vector<float>& low, int lw, int lh, int r, float eps, GuidedSolve& gs) {
  const std::size_t LN = std::size_t(lw) * lh;
  Plane mI = low, mII(LN), tmp(LN);
  for (std::size_t i = 0; i < LN; ++i) mII[i] = low[i] * low[i];
  boxBlur(mI, tmp, lw, lh, r, 1);
  boxBlur(mII, tmp, lw, lh, r, 1);
  Plane& a = gs.a;
  Plane& b = gs.b;
  a.resize(LN);
  b.resize(LN);
  for (std::size_t i = 0; i < LN; ++i) {
    const float var = std::max(0.f, mII[i] - mI[i] * mI[i]);
    a[i] = var / (var + eps);
    b[i] = mI[i] - a[i] * mI[i];
  }
  boxBlur(a, tmp, lw, lh, r, 1);
  boxBlur(b, tmp, lw, lh, r, 1);
  gs.lw = lw;
  gs.lh = lh;
  gs.valid = true;
}

// Edge-aware base layer of the luminance of a window (Y: w x h) at (ox, oy) of a fw x fh frame.
void guidedApply(const Plane& Y, int w, int h, int ox, int oy, int fw, int fh, const GuidedSolve& gs, Plane& base) {
  constexpr int f = 4;
  const Axis ax = makeAxis(fw, gs.lw, f), ay = makeAxis(fh, gs.lh, f);
  base.resize(Y.size());
  parallelFor(
      h,
      [&](int y) {
        const std::size_t o = std::size_t(y) * w;
        for (int x = 0; x < w; ++x)
          base[o + x] = sampleLow(gs.a.data(), gs.lw, ax, ay, ox + x, oy + y) * Y[o + x] +
                        sampleLow(gs.b.data(), gs.lw, ax, ay, ox + x, oy + y);
      },
      8);
}

void detailPass(ImageF& img, const Plane& Y, const engine::detail::Block& p, const GuidedSolve* gsIn, int ox, int oy, int fw, int fh) {
  const int w = img.width, h = img.height;
  const std::size_t N = std::size_t(w) * h;
  Plane& dY = arena(2);
  dY.assign(N, 0.f);
  Plane& tmp = arena(1);
  Plane& work = arena(3);
  Plane& work2 = arena(4);

  if (p.clarity != 0.f) {
    GuidedSolve own;
    const GuidedSolve* gs = gsIn;
    if (!gs) {  // whole picture: solve from its own 1/4 grid
      std::vector<float> low;
      int lw = 0, lh = 0;
      downscale(Y.data(), 1, w, h, 4, low, lw, lh);
      guidedSolve(low, lw, lh, p.guidedRadius, engine::detail::kGuidedEps, own);
      gs = &own;
    }
    guidedApply(Y, w, h, gsIn ? ox : 0, gsIn ? oy : 0, gsIn ? fw : w, gsIn ? fh : h, *gs, work);
    const float g = p.clarityGain;
    parallelFor(
        h,
        [&](int y) {
          const std::size_t o = std::size_t(y) * w;
          for (int x = 0; x < w; ++x) {
            const float v = Y[o + x];
            const float mid = 0.4f + 0.6f * (1.f - (2.f * v - 1.f) * (2.f * v - 1.f));
            dY[o + x] += g * (v - work[o + x]) * mid;
          }
        },
        8);
  }
  if (p.texture != 0.f) {
    work = Y;
    boxBlur(work, tmp, w, h, p.textureRadius, 2);
    const bool pos = p.texturePos != 0;
    const float g = p.textureGain;
    parallelFor(
        h,
        [&](int y) {
          const std::size_t o = std::size_t(y) * w;
          for (int x = 0; x < w; ++x) {
            const float d = Y[o + x] - work[o + x];
            // positive: compress big edges so only fine texture is boosted (no halos)
            const float dd = pos ? d / (1.f + 10.f * std::fabs(d)) : d;
            dY[o + x] += g * dd;
          }
        },
        8);
  }
  if (p.sharpAmount > 0.f) {
    gaussBlur(Y, work2, tmp, w, h, p.sharpSigma, p.sharpBox, p.sharpGauss);
    const float k = p.sharpAmount;
    constexpr float lim = engine::detail::kSharpLimit, gate = engine::detail::kSharpGate;
    parallelFor(
        h,
        [&](int y) {
          const std::size_t o = std::size_t(y) * w;
          for (int x = 0; x < w; ++x) {
            const float d = Y[o + x] - work2[o + x];
            const float a = std::fabs(d);
            // soft limit (no big halos), and a gate that leaves sensor-noise-sized detail alone
            dY[o + x] += k * d * (lim / (lim + a)) * (a / (a + gate));
          }
        },
        8);
  }
  parallelFor(
      h,
      [&](int y) {
        float* px = img.row(y);
        const std::size_t o = std::size_t(y) * w;
        for (int x = 0; x < w; ++x) {
          const float d = dY[o + x];
          px[3 * x] = clamp01(px[3 * x] + d);
          px[3 * x + 1] = clamp01(px[3 * x + 1] + d);
          px[3 * x + 2] = clamp01(px[3 * x + 2] + d);
        }
      },
      8);
}

// ---------------------------------------------------------------------------- grain ---

inline std::uint32_t hash2(std::uint32_t x, std::uint32_t y) {
  std::uint32_t h = x * 374761393u + y * 668265263u + 0x9E3779B9u;
  h = (h ^ (h >> 13)) * 1274126177u;
  return h ^ (h >> 16);
}
// Triangular noise in [-1, 1] at an integer lattice point.
inline float lattice(int ix, int iy) {
  const std::uint32_t a = hash2(std::uint32_t(ix), std::uint32_t(iy));
  const std::uint32_t b = hash2(std::uint32_t(ix) + 7919u, std::uint32_t(iy) + 104729u);
  return float((a & 0xFFFF) + (b & 0xFFFF)) * (1.f / 65535.f) - 1.f;
}

// period / inv / amp: the Grain block (core/engine/nodes/grain/grain.cpp grainFor)
void addGrain(ImageF& img, float period, float inv, float amp, int ox, int oy) {
  const int w = img.width, h = img.height;
  parallelFor(
      h,
      [&](int y) {
        float* p = img.row(y);
        const float fy = float(y + oy) * inv;
        const int iy = int(fy);
        const float ty0 = fy - float(iy);
        const float ty = ty0 * ty0 * (3.f - 2.f * ty0);
        for (int x = 0; x < w; ++x) {
          float n;
          if (period <= 1.01f) {
            n = lattice(x + ox, y + oy);
          } else {
            const float fx = float(x + ox) * inv;
            const int ix = int(fx);
            const float tx0 = fx - float(ix);
            const float tx = tx0 * tx0 * (3.f - 2.f * tx0);
            const float a = lattice(ix, iy) + (lattice(ix + 1, iy) - lattice(ix, iy)) * tx;
            const float b = lattice(ix, iy + 1) + (lattice(ix + 1, iy + 1) - lattice(ix, iy + 1)) * tx;
            n = a + (b - a) * ty;
          }
          const float Yv = kR * p[3 * x] + kG * p[3 * x + 1] + kB * p[3 * x + 2];
          const float wgt = 0.25f + 0.75f * 4.f * Yv * (1.f - Yv);  // strongest in the mid-tones
          const float d = n * amp * wgt;
          p[3 * x] = clamp01(p[3 * x] + d);
          p[3 * x + 1] = clamp01(p[3 * x + 1] + d);
          p[3 * x + 2] = clamp01(p[3 * x + 2] + d);
        }
      },
      8);
}

}  // namespace

// ---- stage API (the engine's CPU spatial nodes, core/engine/nodes/main) ------------------------------------------------
// The executors call them in chain order (NR luma, NR chroma, dehaze, detail, grain) on a frame or a tile of it.

void stageNRLuma(ImageF& img, SpatialScratch& sc, int radius, float blend, float inv2) {
  if (!sc.yValid) {
    lumaOf(img, sc.Y);
    sc.yValid = true;
  }
  denoiseLuma(img, sc.Y, sc.tmp, radius, blend, inv2);
}

void stageNRChroma(ImageF& img, SpatialScratch& sc, int factor, int lowRadius, int lumaRadius, float blend, float inv2) {
  if (!sc.yValid) {
    lumaOf(img, sc.Y);
    sc.yValid = true;
  }
  denoiseChroma(img, sc.Y, factor, lowRadius, lumaRadius, blend, inv2);
}

void dehazeLowGrid(const ImageF& img, std::vector<float>& low, int& lw, int& lh) {
  downscale(img.data.data(), 3, img.width, img.height, 4, low, lw, lh);
}
void dehazeSolveGrid(const std::vector<float>& low, int lw, int lh, int minRadius, int boxRadius, float omega, DehazeSolve& sv) {
  dehazeSolve(low, lw, lh, minRadius, boxRadius, omega, sv);
}
void stageDehazeApply(ImageF& img, SpatialScratch& sc, int ox, int oy, int fw, int fh, const DehazeSolve& sv) {
  dehazeApply(img, ox, oy, fw, fh, sv);
  sc.yValid = false;  // the luminance is taken again for the detail stage
}
void stageDehazeVeil(ImageF& img, SpatialScratch& sc, float k, float air) {
  dehazeVeil(img, k, air);
  sc.yValid = false;
}

void lumaGrid(const ImageF& img, SpatialScratch& sc, int x0, int y0, int x1, int y1, std::vector<float>& low, int& lw,
              int& lh) {
  if (!sc.yValid) {  // else the luminance the earlier stages kept (the chain hands the detail stage that very plane)
    lumaOf(img, sc.Y);
    sc.yValid = true;
  }
  const int w = img.width, iw = x1 - x0, ih = y1 - y0;
  if (x0 == 0 && y0 == 0 && iw == w && ih == img.height) {
    downscale(sc.Y.data(), 1, w, img.height, 4, low, lw, lh);
    return;
  }
  Plane crop(std::size_t(iw) * ih);
  for (int y = 0; y < ih; ++y)
    std::copy_n(sc.Y.data() + std::size_t(y0 + y) * w + x0, iw, crop.data() + std::size_t(y) * iw);
  downscale(crop.data(), 1, iw, ih, 4, low, lw, lh);
}
void guidedSolveGrid(const std::vector<float>& low, int lw, int lh, int radius, float eps, GuidedSolve& gs) {
  guidedSolve(low, lw, lh, radius, eps, gs);
}

void stageDetail(ImageF& img, SpatialScratch& sc, const engine::detail::Block& p, const GuidedSolve* gs, int ox, int oy, int fw, int fh) {
  if (!sc.yValid) {
    lumaOf(img, sc.Y);
    sc.yValid = true;
  }
  detailPass(img, sc.Y, p, gs, ox, oy, fw, fh);
}

void stageGrain(ImageF& img, float period, float inv, float amp, int ox, int oy) { addGrain(img, period, inv, amp, ox, oy); }

}  // namespace dapple
