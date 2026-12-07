#include "hdr_field.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <mutex>

#include "dapple/decoder.h"
#include "src/support/parallel.h"

namespace dapple {
namespace hdr {

namespace {

constexpr int kGridLong = 64;  // cells across the long edge
constexpr int kBins = 36;
constexpr float kSigmaSpace = 3.5f, kSigmaRange = 1.5f;  // cells / bins (0.75 EV)

inline float smooth(float a, float b, float x) {
  const float t = std::clamp((x - a) / (b - a), 0.f, 1.f);
  return t * t * (3.f - 2.f * t);
}

std::vector<float> gauss(float sigma) {
  const int r = std::max(1, int(std::ceil(3.f * sigma)));
  std::vector<float> k(std::size_t(2 * r + 1));
  float s = 0.f;
  for (int i = -r; i <= r; ++i) s += k[std::size_t(i + r)] = std::exp(-0.5f * float(i * i) / (sigma * sigma));
  for (float& v : k) v /= s;
  return k;
}

// zero-padded separable blur of a (gw x gh x nb x 2) volume along one axis (0 x, 1 y, 2 z)
void blurAxis(const std::vector<float>& in, std::vector<float>& out, int gw, int gh, int nb, int axis, const std::vector<float>& k) {
  const int r = int(k.size() / 2);
  const int n[3] = {gw, gh, nb};
  const std::size_t stride[3] = {2, std::size_t(gw) * 2, std::size_t(gw) * gh * 2};
  const int outer = (axis == 0 ? gh * nb : axis == 1 ? gw * nb : gw * gh);
  parallelFor(
      outer,
      [&](int o) {
        std::size_t base;
        if (axis == 0) base = std::size_t(o) * stride[1];                                       // o = z * gh + y
        else if (axis == 1) base = std::size_t(o / gw) * stride[2] + std::size_t(o % gw) * stride[0];  // o = z * gw + x
        else base = std::size_t(o / gw) * stride[1] + std::size_t(o % gw) * stride[0];          // o = y * gw + x
        for (int i = 0; i < n[axis]; ++i) {
          float a = 0.f, b = 0.f;
          for (int t = std::max(0, i - r); t <= std::min(n[axis] - 1, i + r); ++t) {
            const float w = k[std::size_t(t - i + r)];
            const float* p = &in[base + std::size_t(t) * stride[axis]];
            a += w * p[0];
            b += w * p[1];
          }
          out[base + std::size_t(i) * stride[axis]] = a;
          out[base + std::size_t(i) * stride[axis] + 1] = b;
        }
      },
      4);
}

std::vector<float> blur3(const std::vector<float>& v, int gw, int gh, int nb, float sxy, float sz) {
  std::vector<float> a(v.size()), b(v.size());
  const std::vector<float> kxy = gauss(sxy), kz = gauss(sz);
  blurAxis(v, a, gw, gh, nb, 0, kxy);
  blurAxis(a, b, gw, gh, nb, 1, kxy);
  blurAxis(b, a, gw, gh, nb, 2, kz);
  return a;
}

std::uint64_t fnv(const void* p, std::size_t n, std::uint64_t h = 1469598103934665603ull) {
  const auto* b = static_cast<const std::uint8_t*>(p);
  for (std::size_t i = 0; i < n; ++i) h = (h ^ b[i]) * 1099511628211ull;
  return h;
}

}  // namespace

float sliceBase(const HdrField& f, float u, float v, float lc0) {
  const float gx = std::clamp(u, 0.f, 1.f) * float(f.gw - 1), gy = std::clamp(v, 0.f, 1.f) * float(f.gh - 1);
  const float zmax = float(f.nb - 1);
  const float gz = std::clamp((lc0 - f.lmin) / f.lstep, 0.f, zmax);
  const int x0 = std::min(int(gx), f.gw - 2), y0 = std::min(int(gy), f.gh - 2), z0 = std::min(int(gz), f.nb - 2);
  const float fx = gx - float(x0), fy = gy - float(y0), fz = gz - float(z0);
  float num = 0.f, den = 0.f;
  for (int dz = 0; dz < 2; ++dz)
    for (int dy = 0; dy < 2; ++dy)
      for (int dx = 0; dx < 2; ++dx) {
        const float w = (dx ? fx : 1.f - fx) * (dy ? fy : 1.f - fy) * (dz ? fz : 1.f - fz);
        const float* c = &f.g[((std::size_t(z0 + dz) * f.gh + std::size_t(y0 + dy)) * f.gw + std::size_t(x0 + dx)) * 2];
        num += w * c[0];
        den += w * c[1];
      }
  const float lcc = std::clamp(lc0, f.lmin, f.lmin + zmax * f.lstep);
  return (num + kPrior * lcc) / (den + kPrior);
}

namespace {

}  // namespace

std::shared_ptr<HdrField> buildField(const std::vector<float>& lum, int pw, int ph) {
  auto f = std::make_shared<HdrField>();
  if (pw < 1 || ph < 1 || lum.size() < std::size_t(pw) * ph) return f;
  const bool wide = pw >= ph;
  f->gw = wide ? kGridLong : std::max(8, int(std::lround(double(kGridLong - 1) * pw / ph)) + 1);
  f->gh = wide ? std::max(8, int(std::lround(double(kGridLong - 1) * ph / pw)) + 1) : kGridLong;
  f->nb = kBins;
  const int gw = f->gw, gh = f->gh, nb = f->nb;
  std::vector<float> vol(std::size_t(gw) * gh * nb * 2, 0.f);
  double sumL = 0.0;
  for (int j = 0; j < ph; ++j) {
    const float gy = (float(j) + 0.5f) / float(ph) * float(gh - 1);
    const int y0 = std::min(int(gy), gh - 2);
    const float fy = gy - float(y0);
    for (int i = 0; i < pw; ++i) {
      const float gx = (float(i) + 0.5f) / float(pw) * float(gw - 1);
      const int x0 = std::min(int(gx), gw - 2);
      const float fx = gx - float(x0);
      const float L = std::log2(std::max(lum[std::size_t(j) * pw + i], kFloor));
      sumL += L;
      const float gz = std::clamp((L - f->lmin) / f->lstep, 0.f, float(nb - 1) - 1e-4f);
      const int z0 = int(gz);
      const float fz = gz - float(z0);
      for (int dz = 0; dz < 2; ++dz)
        for (int dy = 0; dy < 2; ++dy)
          for (int dx = 0; dx < 2; ++dx) {
            const float w = (dx ? fx : 1.f - fx) * (dy ? fy : 1.f - fy) * (dz ? fz : 1.f - fz);
            float* c = &vol[((std::size_t(z0 + dz) * gh + (y0 + dy)) * gw + (x0 + dx)) * 2];
            c[0] += w * L;
            c[1] += w;
          }
    }
  }
  f->key0 = float(sumL / (double(pw) * ph));
  std::vector<float> g = blur3(vol, gw, gh, nb, kSigmaSpace, kSigmaRange);
  float dmax = 1e-20f;
  for (std::size_t i = 1; i < g.size(); i += 2) dmax = std::max(dmax, g[i]);
  const float inv = 1.f / dmax;
  for (float& v : g) v *= inv;
  f->g = std::move(g);
  {  // p1 / p99 of the base over the proxy (exposure-free EV): the range the compression is measured against
    std::vector<int> hist(512, 0);
    for (int j = 0; j < ph; ++j)
      for (int i = 0; i < pw; ++i) {
        const float b = sliceBase(*f, (float(i) + 0.5f) / float(pw), (float(j) + 0.5f) / float(ph), std::log2(std::max(lum[std::size_t(j) * pw + i], kFloor)));
        ++hist[std::size_t(std::clamp(int((b - f->lmin) * 20.f), 0, 511))];
      }
    const double total = double(pw) * ph;
    double acc = 0;
    bool gotLo = false;
    f->lo0 = f->lmin, f->hi0 = f->lmin + 25.f;
    for (int k = 0; k < 512; ++k) {
      acc += hist[std::size_t(k)];
      if (!gotLo && acc >= 0.01 * total) f->lo0 = f->lmin + (float(k) + 0.5f) / 20.f, gotLo = true;
      if (acc >= 0.99 * total) {
        f->hi0 = f->lmin + (float(k) + 0.5f) / 20.f;
        break;
      }
    }
  }
  f->id = fnv(f->g.data(), f->g.size() * sizeof(float));
  return f;
}

std::shared_ptr<const HdrField> fieldFor(const SourceImage& src, const float wb[3]) {
  const ImageF& im = src.linear;
  if (im.empty()) return nullptr;
  struct Entry {
    const float* data = nullptr;
    int w = 0, h = 0;
    std::uint64_t fp = 0;
    std::shared_ptr<const HdrField> f;
  };
  static std::mutex mu;
  static std::vector<Entry> cache;
  // identity of the source pixels: address, size and a sample of 97 pixels (an address alone can be reused by another image)
  std::uint64_t fp = fnv(wb, 3 * sizeof(float));
  const std::size_t total = im.data.size();
  for (std::size_t i = 0; i < 97; ++i) fp = fnv(&im.data[(total / 97) * i], sizeof(float), fp);
  {
    std::lock_guard<std::mutex> lk(mu);
    for (std::size_t i = 0; i < cache.size(); ++i)
      if (cache[i].data == im.data.data() && cache[i].w == im.width && cache[i].h == im.height && cache[i].fp == fp) {
        Entry e = cache[i];
        cache.erase(cache.begin() + long(i));
        cache.push_back(e);  // most recent last
        return e.f;
      }
  }
  const ImageF small = resizeToLongEdge(im, kProxyEdge);
  std::vector<float> lum(std::size_t(small.width) * small.height);
  for (std::size_t i = 0; i < lum.size(); ++i) {
    const float* p = &small.data[3 * i];
    lum[i] = kLumR * p[0] * wb[0] + kLumG * p[1] * wb[1] + kLumB * p[2] * wb[2];
  }
  std::shared_ptr<const HdrField> f = buildField(lum, small.width, small.height);
  std::lock_guard<std::mutex> lk(mu);
  cache.push_back({im.data.data(), im.width, im.height, fp, f});
  if (cache.size() > 3) cache.erase(cache.begin());
  return f;
}

HdrParams resolve(const HdrField& f, float strength01, float expoLog2, float iso, const float gain[3], float targetRange) {
  HdrParams p;
  p.s = strength01;
  p.ev = expoLog2;
  p.yn = 0.002f * std::sqrt(std::max(iso > 0.f ? iso : 400.f, 100.f) / 100.f) * std::exp2(expoLog2);
  p.yclip = std::max(1e-4f, kLumR * gain[0] + kLumG * gain[1] + kLumB * gain[2]);
  p.lo = f.lo0 + expoLog2;
  p.hi = f.hi0 + expoLog2;
  const float R = p.hi - p.lo;
  if (R < 1.f) return p;
  const float mid = std::log2(0.18f);
  p.key = std::clamp(std::clamp(f.key0 + expoLog2, mid - 3.f, mid + 1.f), p.lo + 0.2f * R, p.hi - 0.2f * R);
  const float E0 = std::max(0.f, R - targetRange);
  const float E = E0 * E0 / (E0 + 2.f);  // soft onset: a small excess is compressed far less than its size (a 1.4 EV excess acts as 0.6 EV)
  p.ls = strength01 * std::min(kLiftCap * (p.key - p.lo), kShare * E);
  p.hp = strength01 * std::min(kPullCap * (p.hi - p.key), kShare * E);
  return p;
}

void resolveFilmHeadroom(HdrParams& p, float strength01, float up, float down) {
  p.s = strength01;
  p.ls = p.hp = 0.f;
  if (p.hi - p.lo < 1.f) return;
  const float E0u = std::max(0.f, (p.hi - p.key) - up), E0d = std::max(0.f, (p.key - p.lo) - down);
  const float Eup = E0u * E0u / (E0u + 1.f), Edn = E0d * E0d / (E0d + 1.f);  // soft onset: a small excess is compressed far less than its size (0.4 EV acts as 0.11 EV)
  p.ls = strength01 * std::min(kLiftCap * (p.key - p.lo), Edn);
  p.hp = strength01 * std::min(kPullCap * (p.hi - p.key), Eup);
}

float baseGain(const HdrParams& p, float b, float* slope) {
  float gl = 0.f, sl = 1.f;
  if (b < p.key) {
    const float r = p.key - p.lo, t = std::clamp((b - p.lo) / r, 0.f, 1.f), q = 1.f - t;
    gl = p.ls * 6.75f * t * q * q;
    if (b > p.lo) sl = 1.f + p.ls * 6.75f * (q * q - 2.f * t * q) / r;
  } else {
    const float r = p.hi - p.key, u = std::clamp((b - p.key) / r, 0.f, 1.f);
    gl = -p.hp * u * u;
    if (b < p.hi) sl = 1.f - p.hp * 2.f * u / r;
  }
  if (slope) *slope = sl;
  return gl;
}

float gainEv(const HdrParams& p, float L, float b) {
  float sl;
  float gl = baseGain(p, b, &sl);
  const float lyn = std::log2(p.yn);
  if (gl > 0.f) gl *= smooth(lyn, lyn + 3.f, b);
  else if (gl < 0.f) {
    const float lcl = std::log2(p.yclip);
    gl *= 1.f - smooth(lcl - 0.4f, lcl - 0.03f, L);
  }
  const float kc = std::min(0.5f * (1.f / std::max(sl, 0.4f) - 1.f), 0.35f);  // half of what restores the slope, capped
  const float det = std::clamp(L - b, -1.5f, 1.5f) * kc * smooth(lyn + 3.f, lyn + 7.f, b);
  return gl + det;
}

void apply(const HdrField& f, const HdrParams& p, float u, float v, float rgb[3]) {
  const float Y = kLumR * rgb[0] + kLumG * rgb[1] + kLumB * rgb[2];
  const float lc0 = std::log2(std::max(Y * std::exp2(-p.ev), kFloor));
  const float b = sliceBase(f, u, v, lc0) + p.ev;
  const float L = lc0 + p.ev;
  const float g = std::exp2(gainEv(p, L, b));
  if (Y <= 1e-9f) {
    for (int c = 0; c < 3; ++c) rgb[c] *= g;
    return;
  }
  // chroma in a cube-root space: a darkening keeps kKappa of the colourfulness it would lose, a lift is pulled toward grey near the noise floor
  float sc = 1.f;
  if (g < 1.f) sc = std::pow(g, (1.f - kKappa) / 3.f);
  else if (g > 1.f) sc = 1.f + (smooth(0.5f * p.yn, 12.f * p.yn, Y) - 1.f) * std::min((g - 1.f) * 2.f, 1.f);
  const float Yg = g * Y;
  const float m = std::cbrt(Yg), m0 = std::cbrt(Y);
  float out[3], lum = 0.f;
  for (int c = 0; c < 3; ++c) {
    const float w = m + (std::cbrt(std::max(rgb[c], 0.f)) - m0) * sc * std::cbrt(g);
    out[c] = std::max(w, 0.f);
    out[c] = out[c] * out[c] * out[c];
  }
  lum = kLumR * out[0] + kLumG * out[1] + kLumB * out[2];
  const float n = lum > 1e-12f ? Yg / lum : 0.f;
  for (int c = 0; c < 3; ++c) rgb[c] = out[c] * n;
}

// ---------------------------------------------------------------- row form
namespace {

constexpr int kChunk = 128;

inline float fbits(std::uint32_t i) {
  float f;
  std::memcpy(&f, &i, 4);
  return f;
}
inline std::uint32_t ubits(float f) {
  std::uint32_t i;
  std::memcpy(&i, &f, 4);
  return i;
}
// log2 for x > 0 normal (abs error ~2e-6): exponent bits + polynomial of the mantissa in [0.707, 1.414)
inline float flog2(float x) {
  const std::uint32_t b = ubits(x);
  const std::uint32_t big = (b & 0x007FFFFFu) > 0x3504F3u ? 1u : 0u;  // mantissa above sqrt(2) - 1: take the next octave
  const float e = float(int((b >> 23) & 0xFFu) - 127 + int(big));
  const float m = fbits((b & 0x007FFFFFu) | ((127u - big) << 23));
  const float x1 = m - 1.f;  // minimax polynomial of log2(1 + x1) on [-0.293, 0.414], abs error 2e-6
  float p = -2.009856274e-01f;
  p = p * x1 + 3.216487813e-01f;
  p = p * x1 - 3.688216833e-01f;
  p = p * x1 + 4.793922955e-01f;
  p = p * x1 - 7.210390278e-01f;
  p = p * x1 + 1.442713843e+00f;
  return e + p * x1 - 1.593166192e-06f;
}
// exp2 (relative error ~2e-7): integer part by bit insertion, fraction by a degree-6 polynomial
inline float fexp2(float x) {
  x = std::min(std::max(x, -125.f), 125.f);
  const float t = x + 12582912.f;  // round to nearest integer through the float mantissa
  const float n = t - 12582912.f;
  const float f = x - n;
  float p = 1.3333558e-3f;
  p = p * f + 9.6181291e-3f;
  p = p * f + 5.5504109e-2f;
  p = p * f + 2.4022651e-1f;
  p = p * f + 6.9314718e-1f;
  p = p * f + 1.f;
  return p * fbits(std::uint32_t(int(n) + 127) << 23);
}
inline float fsmooth(float a, float ib, float x) {  // smooth(a, b, x) with ib = 1 / (b - a)
  const float t = std::min(std::max((x - a) * ib, 0.f), 1.f);
  return t * t * (3.f - 2.f * t);
}

// cube root for x > 0 normal: integer bit trick (~4 % error) + one Halley step (cubic convergence, error 3e-5)
inline float fcbrt(float x) {
  const float y = fbits(ubits(x) / 3u + 709921077u);
  const float y3 = y * y * y;
  return y * (y3 + 2.f * x) / (2.f * y3 + x);
}

}  // namespace

// 2D gain table: rows = L (anchored log luminance, uniform steps kHL, finer around the clip fade), columns = b (base EV, steps kHB).
// Outside the domain gE does not change (b below min(lo, lyn, key) or above max(hi, lyn + 7, key); L below the noise floor cannot occur, above
// bmax + 1.5 / the clip fade the detail clamp and the fade have saturated), so clamping the lookup is exact. Cells hold {g - 1, chroma factor
// of a darkening - 1}: zero stays exactly zero through the bilinear lookup (a pixel the fit does not touch comes out bit-exact).
struct GainTable {
  bool film = false;  // cell layout: {g - 1, chroma factor of a darkening - 1} (applyRow), or {log2 g, chroma term} (fitTermsRow)
  float Llo = 0.f, ic = 16.f, Lz0 = 0.f, zw = 0.f, kz = 0.f;
  float segSt[5] = {0, 0, 0, 0, 0}, segLen[5] = {0, 0, 0, 0, 0}, segSc[5] = {0, 0, 0, 0, 0};  // column coordinate: sum of clamp(b - st, 0, len) * sc
  int nr = 2, nc = 2;
  std::vector<float> d;  // (r * nc + c) * 2
  // film layout (fitTermsRow): gE(L, b) = A(b) + Bm(b) fadeDn(L) + kcf(b) clamp(L - b, +-1.5), so only the three functions of b are tabulated: 4 floats per column {A, Bm, kcf, 0}
  std::vector<float> d1;
  float b0 = 0.f, b1 = 0.f;  // the b range of the columns
};

namespace {

constexpr float kHL = 1.f / 16.f, kHB = 1.f / 32.f, kJump = 1.f / 256.f;
constexpr int kFine = 8;  // subdivisions of the L rows inside the clip fade zone

std::shared_ptr<const GainTable> buildGainTable(const HdrField& f, const HdrParams& p, const HdrRowConsts& k, bool film) {
  auto t = std::make_shared<GainTable>();
  t->film = film;
  const float ev = p.ev, lyn = k.lyn, lcl = k.lcl;
  const float gmin = f.lmin + ev, gmax = f.lmin + float(f.nb - 1) * f.lstep + ev;
  const float bA = std::min(std::max(std::min(std::min(p.lo, lyn), p.key), gmin), p.lo - 2.f * kJump);
  float bB = std::min(std::max(std::max(p.hi, lyn + 7.f), p.key), gmax);
  bB = std::max(bB, std::max(bA + 0.25f, p.hi + 2.f * kJump));
  // the detail slope of baseGain jumps at lo (above it) and at hi (below it): a one-cell segment of width kJump holds each jump, so the lookup keeps it
  std::vector<float> bnodes{bA};
  int nseg = 0;
  float cur = bA;
  auto addSeg = [&](float to, int cells) {
    if (nseg >= 5 || !(to > cur)) return;
    t->segSt[nseg] = cur, t->segLen[nseg] = to - cur, t->segSc[nseg] = float(cells) / (to - cur);
    for (int j = 1; j <= cells; ++j) bnodes.push_back(j == cells ? to : cur + (to - cur) * float(j) / float(cells));
    cur = to;
    ++nseg;
  };
  auto addCoarse = [&](float to) { if (to > cur) addSeg(to, int(std::ceil((to - cur) / kHB))); };
  if (p.lo > bA && p.lo + kJump < bB) addCoarse(p.lo), addSeg(p.lo + kJump, 1);
  if (p.hi - kJump > cur && p.hi < bB) addCoarse(p.hi - kJump), addSeg(p.hi, 1);
  addCoarse(bB);
  t->nc = int(bnodes.size());
  const float Llo = std::log2(kFloor) + ev;
  float Lhi = std::max(bB + 1.5f, lcl);
  int nf = 0, i0 = 1 << 28;  // i0: index of the last coarse row before the fine zone
  float Lz0 = Llo;
  if (p.hp > 0.f) {  // the clip fade lives in [lcl - 0.4, lcl - 0.03]: finer rows there
    i0 = std::max(0, int(std::floor((lcl - 0.4f - Llo) / kHL)));
    Lz0 = Llo + float(i0) * kHL;
    nf = std::max(1, int(std::ceil((lcl - 0.03f - Lz0) / kHL)));
    Lhi = std::max(Lhi, Lz0 + float(nf) * kHL);
  }
  const int ncoarse = int(std::ceil((Lhi - Llo) / kHL)) + 1;
  t->Llo = Llo, t->ic = 1.f / kHL, t->Lz0 = Lz0;
  t->zw = float(nf) * kHL, t->kz = nf ? float(kFine - 1) / kHL : 0.f;
  t->nr = ncoarse + 1 + nf * (kFine - 1);
  if (!film) t->d.assign(std::size_t(t->nr) * t->nc * 2, 0.f);
  // per column (b): the parts of gE that depend on b only
  std::vector<float> glRaw(t->nc), fadeUp(t->nc), kcf(t->nc), bv(bnodes);
  for (int c = 0; c < t->nc; ++c) {
    const float b = bv[c];
    float sl;
    glRaw[c] = baseGain(p, b, &sl);
    fadeUp[c] = smooth(lyn, lyn + 3.f, b);
    kcf[c] = std::min(0.5f * (1.f / std::max(sl, 0.4f) - 1.f), 0.35f) * smooth(lyn + 3.f, lyn + 7.f, b);
  }
  if (film) {
    t->d1.assign(std::size_t(t->nc) * 4, 0.f);
    for (int c = 0; c < t->nc; ++c) {
      const float gl = glRaw[c];
      t->d1[4 * c] = gl > 0.f ? gl * fadeUp[c] : 0.f;
      t->d1[4 * c + 1] = gl < 0.f ? gl : 0.f;
      t->d1[4 * c + 2] = kcf[c];
    }
    t->b0 = bv.front(), t->b1 = bv.back();
    return t;
  }
  const float kExpSc = (1.f - kKappa) / 3.f;
  for (int r = 0; r < t->nr; ++r) {
    float L;
    if (r <= i0) L = Llo + float(r) * kHL;  // coarse rows below the fine zone
    else if (r <= i0 + nf * kFine) L = Lz0 + float(r - i0) * (kHL / float(kFine));
    else L = Lz0 + float(nf) * kHL + float(r - i0 - nf * kFine) * kHL;
    const float fadeDn = 1.f - smooth(lcl - 0.4f, lcl - 0.03f, L);
    float* row = t->d.data() + std::size_t(r) * t->nc * 2;
    for (int c = 0; c < t->nc; ++c) {
      const float gl = glRaw[c];
      const float gE = (gl > 0.f ? gl * fadeUp[c] : (gl < 0.f ? gl * fadeDn : 0.f)) + std::min(std::max(L - bv[c], -1.5f), 1.5f) * kcf[c];
      row[2 * c] = fexp2(gE) - 1.f;
      row[2 * c + 1] = gE < 0.f ? fexp2(gE * kExpSc) - 1.f : 0.f;
    }
  }
  return t;
}

std::shared_ptr<const GainTable> gainTableFor(const HdrField& f, const HdrParams& p, const HdrRowConsts& k, bool film) {
  struct Entry {
    float key[12];
    std::shared_ptr<const GainTable> t;
  };
  static std::mutex mu;
  static std::vector<Entry> cache;
  Entry e;
  const float kv[12] = {p.ev, p.key, p.yn, p.yclip, p.lo, p.hi, p.ls, p.hp, f.lmin, f.lstep, float(f.nb), film ? 1.f : 0.f};
  std::memcpy(e.key, kv, sizeof kv);
  {
    std::lock_guard<std::mutex> lk(mu);
    for (const Entry& c : cache)
      if (std::memcmp(c.key, e.key, sizeof kv) == 0) return c.t;
  }
  e.t = buildGainTable(f, p, k, film);
  std::lock_guard<std::mutex> lk(mu);
  if (cache.size() >= 8) cache.erase(cache.begin());
  cache.push_back(e);
  return e.t;
}

}  // namespace

HdrRowConsts HdrRowConsts::make(const HdrField& f, const HdrParams& p, bool film) {
  HdrRowConsts k;
  k.p = p;
  k.expNegEv = std::exp2(-p.ev);
  k.lyn = std::log2(p.yn);
  k.lcl = std::log2(p.yclip);
  k.invLstep = 1.f / f.lstep;
  k.invUp = 1.f / std::max(p.hi - p.key, 1e-6f);
  k.invDn = 1.f / std::max(p.key - p.lo, 1e-6f);
  k.tab = gainTableFor(f, p, k, film);
  return k;
}

void applyRow(const HdrField& f, const HdrRowConsts& k, const float* u, const float* v, const float* gain, float* rgb, int n, RowScratch* scr) {
  const HdrParams& p = k.p;
  const GainTable& T = *k.tab;
  const float g3[3] = {gain ? gain[0] : 1.f, gain ? gain[1] : 1.f, gain ? gain[2] : 1.f};
  const float ig3[3] = {g3[0] > 0.f ? 1.f / g3[0] : 0.f, g3[1] > 0.f ? 1.f / g3[1] : 0.f, g3[2] > 0.f ? 1.f / g3[2] : 0.f};
  const float zmax = float(f.nb - 1), gwm = float(f.gw - 1), ghm = float(f.gh - 1);
  const float lfloor = std::log2(kFloor), lhi = f.lmin + zmax * f.lstep;
  const float ev = p.ev;
  const float yn5 = 0.5f * p.yn, iyn = 1.f / (11.5f * p.yn);
  const int gwi = f.gw, ghi = f.gh, nbi = f.nb;
  const std::size_t sy = std::size_t(f.gw) * 2, sz = std::size_t(f.gh) * f.gw * 2;
  const float* gd = f.g.data();
  // a row with one v: the grid's y interpolation is done once per column and z (profile[z][x] = {num, den})
  bool vconst = n > 0;
  for (int i = 1; i < n; ++i) vconst &= v[i] == v[0];
  RowScratch local;
  const float* prof = nullptr;
  if (vconst) {
    RowScratch& s = scr ? *scr : local;
    if (s.v != v[0] || s.field != gd || s.prof.size() != std::size_t(nbi) * sy) {
      const float gy = std::min(std::max(v[0], 0.f), 1.f) * ghm;
      const int y0 = std::min(int(gy), ghi - 2);
      const float fy = gy - float(y0);
      s.prof.resize(std::size_t(nbi) * sy);
      for (int z = 0; z < nbi; ++z) {
        const float* a = gd + (std::size_t(z) * ghi + y0) * sy;
        const float* b = a + sy;
        float* o = s.prof.data() + std::size_t(z) * sy;
        for (std::size_t j = 0; j < sy; ++j) o[j] = a[j] + fy * (b[j] - a[j]);
      }
      s.v = v[0], s.field = gd;
    }
    prof = s.prof.data();
  }
  const float tLlo = T.Llo, tic = T.ic, tLz0 = T.Lz0, tzw = T.zw, tkz = T.kz;
  const float rmax = float(T.nr - 1), cmax = float(T.nc - 1);
  const int nrI = T.nr, ncI = T.nc;
  const std::size_t tsy = std::size_t(T.nc) * 2;
  for (int i0 = 0; i0 < n; i0 += kChunk) {
    const int m = std::min(kChunk, n - i0);
    float R[kChunk], G[kChunk], B[kChunk], Y[kChunk], LC[kChunk], BB[kChunk];
    float* px = rgb + 3 * std::size_t(i0);
    for (int i = 0; i < kChunk; ++i) {
      const int j = i < m ? i : m - 1;
      R[i] = std::max(px[3 * j] * g3[0], 0.f);
      G[i] = std::max(px[3 * j + 1] * g3[1], 0.f);
      B[i] = std::max(px[3 * j + 2] * g3[2], 0.f);
      Y[i] = kLumR * R[i] + kLumG * G[i] + kLumB * B[i];
      LC[i] = std::max(flog2(std::max(Y[i], 1e-9f)) - ev, lfloor);  // = log2(max(Y 2^-ev, kFloor))
    }
    // base layer: slice of the grid at (u, v, lc0): cell indices and fractions from a vectorised pass, then the reads
    int OFF[kChunk];
    float FX[kChunk], FY[kChunk], FZ[kChunk], LCC[kChunk], DEN[kChunk];
    for (int i = 0; i < kChunk; ++i) {
      const int j = i < m ? i : m - 1;
      const float lc0 = LC[i];
      const float gx = std::min(std::max(u[i0 + j], 0.f), 1.f) * gwm;
      const float gy = std::min(std::max(v[i0 + j], 0.f), 1.f) * ghm;
      const float gz = std::min(std::max((lc0 - f.lmin) * k.invLstep, 0.f), zmax);
      const int x0 = std::min(int(gx), gwi - 2), y0 = std::min(int(gy), ghi - 2), z0 = std::min(int(gz), nbi - 2);
      FX[i] = gx - float(x0), FY[i] = gy - float(y0), FZ[i] = gz - float(z0);
      OFF[i] = prof ? (z0 * gwi + x0) * 2 : ((z0 * ghi + y0) * gwi + x0) * 2;
      LCC[i] = std::min(std::max(lc0, f.lmin), lhi);
    }
    if (prof) {
      for (int i = 0; i < kChunk; ++i) {
        const float fx = FX[i], fz = FZ[i];
        const float* c = prof + OFF[i];
        const float* c2 = c + sy;
        float a[2], b2[2];  // {num, den} lerped in x at the two z rows, then in z (two lanes: the SLP vectoriser takes it as one 2-wide op)
        for (int q = 0; q < 2; ++q) a[q] = c[q] + fx * (c[2 + q] - c[q]), b2[q] = c2[q] + fx * (c2[2 + q] - c2[q]);
        BB[i] = a[0] + fz * (b2[0] - a[0]);  // num
        DEN[i] = a[1] + fz * (b2[1] - a[1]);
      }
#pragma clang loop vectorize(enable) interleave(enable)
      for (int i = 0; i < kChunk; ++i) BB[i] = (BB[i] + kPrior * LCC[i]) / (DEN[i] + kPrior) + ev;
    } else {
      for (int i = 0; i < kChunk; ++i) {
        const float fx = FX[i], fy = FY[i], fz = FZ[i];
        const float* c = gd + OFF[i];
        float acc[4] = {0.f, 0.f, 0.f, 0.f};  // {num, den} of the cell x0 and of x0 + 1
        for (int dz = 0; dz < 2; ++dz) {
          const float wz = dz ? fz : 1.f - fz;
          for (int dy = 0; dy < 2; ++dy) {
            const float wzy = wz * (dy ? fy : 1.f - fy);
            const float* q = c + std::size_t(dz) * sz + std::size_t(dy) * sy;
            const float w0 = wzy * (1.f - fx), w1 = wzy * fx;
            acc[0] += w0 * q[0], acc[1] += w0 * q[1], acc[2] += w1 * q[2], acc[3] += w1 * q[3];
          }
        }
        BB[i] = (acc[0] + acc[2] + kPrior * LCC[i]) / (acc[1] + acc[3] + kPrior) + ev;
      }
    }
    // gain table lookup (bilinear in (L, b))
    int TO[kChunk];
    float TFR[kChunk], TFC[kChunk];
    for (int i = 0; i < kChunk; ++i) {
      const float L = LC[i] + ev;
      float s = (L - tLlo) * tic + tkz * std::min(std::max(L - tLz0, 0.f), tzw);
      s = std::min(std::max(s, 0.f), rmax);
      const int r0 = std::min(int(s), nrI - 2);
      float cc = 0.f;
      for (int q = 0; q < 5; ++q) cc += std::min(std::max(BB[i] - T.segSt[q], 0.f), T.segLen[q]) * T.segSc[q];
      cc = std::min(cc, cmax);
      const int c0 = std::min(int(cc), ncI - 2);
      TFR[i] = s - float(r0), TFC[i] = cc - float(c0);
      TO[i] = (r0 * ncI + c0) * 2;
    }
    float DG[kChunk], DS[kChunk];
    const float* td = T.d.data();
    for (int i = 0; i < kChunk; ++i) {
      const float* q = td + TO[i];
      const float* q2 = q + tsy;
      const float fc = TFC[i], fr = TFR[i];
      const float a0 = q[0] + fc * (q[2] - q[0]), a1 = q2[0] + fc * (q2[2] - q2[0]);
      const float s0 = q[1] + fc * (q[3] - q[1]), s1 = q2[1] + fc * (q2[3] - q2[1]);
      DG[i] = a0 + fr * (a1 - a0);
      DS[i] = s0 + fr * (s1 - s0);
    }
    // chroma factor: a darkening from the table, a lift from the noise-floor smooth of Y
    float SC[kChunk];
    unsigned need = 0u;
#pragma clang loop vectorize(enable) interleave(enable)
    for (int i = 0; i < kChunk; ++i) {
      const float dg = DG[i];
      const float scUp = 1.f + (fsmooth(yn5, iyn, Y[i]) - 1.f) * std::min(dg * 2.f, 1.f);
      const float sc = dg < 0.f ? 1.f + DS[i] : (dg > 0.f ? scUp : 1.f);
      SC[i] = Y[i] <= 1e-9f ? 1.f : sc;
      need |= SC[i] != 1.f ? 1u : 0u;
    }
    float O[3][kChunk];
    if (need == 0u) {  // the fit leaves the chroma of this chunk alone: rgb * g
      for (int i = 0; i < kChunk; ++i) {
        const float g = 1.f + DG[i];
        O[0][i] = R[i] * g * ig3[0], O[1][i] = G[i] * g * ig3[1], O[2][i] = B[i] * g * ig3[2];
      }
    } else {
#pragma clang loop vectorize(enable) interleave_count(2)
      for (int i = 0; i < kChunk; ++i) {
        const float g = 1.f + DG[i], sc = SC[i];
        const float Yg = g * Y[i];
        // chroma in the cube-root space, divided by cbrt(g Y): channel c becomes s_c = 1 + (cbrt(rgb_c / Y) - 1) sc, out_c = g Y s_c^3 / sum(lum_c s_c^3)
        // (sc == 1 gives s_c^3 = rgb_c / Y, so the step is exactly rgb * g)
        const float iY = 1.f / std::max(Y[i], 1e-9f);
        const float in[3] = {R[i], G[i], B[i]};
        float s3[3];
        for (int c = 0; c < 3; ++c) {
          const float t = fcbrt(std::max(in[c] * iY, 1e-30f));
          const float s = std::max(1.f + (t - 1.f) * sc, 0.f);
          s3[c] = s * s * s;
        }
        const float S = kLumR * s3[0] + kLumG * s3[1] + kLumB * s3[2];
        const float nrm = Yg * S > 1e-12f ? Yg / S : 0.f;
        const bool plain = sc == 1.f;
        for (int c = 0; c < 3; ++c) O[c][i] = (plain ? in[c] * g : s3[c] * nrm) * ig3[c];
      }
    }
    for (int i = 0; i < m; ++i) {
      px[3 * i] = O[0][i];
      px[3 * i + 1] = O[1][i];
      px[3 * i + 2] = O[2][i];
    }
  }
}


#if defined(__clang__)
typedef float V4 __attribute__((ext_vector_type(4)));
static inline V4 V4ld(const float* p) {
  V4 v;
  std::memcpy(&v, p, 16);
  return v;
}
static inline V4 V4pair(V4 w, int k) { return k ? __builtin_shufflevector(w, w, 2, 3, 2, 3) : __builtin_shufflevector(w, w, 0, 1, 0, 1); }
#else
struct V4 {
  float v[4];
  float operator[](int i) const { return v[i]; }
};
static inline V4 operator+(V4 a, V4 b) { return {{a.v[0] + b.v[0], a.v[1] + b.v[1], a.v[2] + b.v[2], a.v[3] + b.v[3]}}; }
static inline V4 operator-(V4 a, V4 b) { return {{a.v[0] - b.v[0], a.v[1] - b.v[1], a.v[2] - b.v[2], a.v[3] - b.v[3]}}; }
static inline V4 operator*(float s, V4 a) { return {{s * a.v[0], s * a.v[1], s * a.v[2], s * a.v[3]}}; }
static inline V4 V4ld(const float* p) {
  V4 v;
  std::memcpy(&v, p, 16);
  return v;
}
static inline V4 V4pair(V4 w, int k) { return k ? V4{{w.v[2], w.v[3], w.v[2], w.v[3]}} : V4{{w.v[0], w.v[1], w.v[0], w.v[1]}}; }
#endif

// ---- the film-fused fit: per pixel (log10 g, chroma scale - 1) ---------------------------------------------------------------------------------
// The front half of applyRow (base slice, table lookup) with the table of {log2 g, chroma term}; the chroma step itself runs on the film's log exposure
// (film_kernels_impl.inc fitLog), so there are no cube roots and no rgb is written.
void fitTermsRow(const HdrField& f, const HdrRowConsts& k, const float* u, const float* v, const float* rgb, const float* gain, float* dl, float* ds, int n,
                 RowScratch* scr) {
  const HdrParams& p = k.p;
  const GainTable& T = *k.tab;
  const float g3[3] = {gain ? gain[0] : 1.f, gain ? gain[1] : 1.f, gain ? gain[2] : 1.f};
  const float zmax = float(f.nb - 1), gwm = float(f.gw - 1), ghm = float(f.gh - 1);
  const float lfloor = std::log2(kFloor), lhi = f.lmin + zmax * f.lstep;
  const float ev = p.ev;
  const float yn5 = 0.5f * p.yn, iyn = 1.f / (11.5f * p.yn);
  const int gwi = f.gw, ghi = f.gh, nbi = f.nb;
  const std::size_t sy = std::size_t(f.gw) * 2, sz = std::size_t(f.gh) * f.gw * 2;
  const float* gd = f.g.data();
  bool vconst = n > 0;
  for (int i = 1; i < n; ++i) vconst &= v[i] == v[0];
  RowScratch local;
  const float* prof = nullptr;
  if (vconst) {
    RowScratch& s = scr ? *scr : local;
    if (s.v != v[0] || s.field != gd || s.id != f.id || s.prof.size() != std::size_t(nbi) * sy) {
      const float gy = std::min(std::max(v[0], 0.f), 1.f) * ghm;
      const int y0 = std::min(int(gy), ghi - 2);
      const float fy = gy - float(y0);
      s.prof.resize(std::size_t(nbi) * sy);
      for (int z = 0; z < nbi; ++z) {
        const float* a = gd + (std::size_t(z) * ghi + y0) * sy;
        const float* b = a + sy;
        float* o = s.prof.data() + std::size_t(z) * sy;
        for (std::size_t j = 0; j < sy; ++j) o[j] = a[j] + fy * (b[j] - a[j]);
      }
      s.v = v[0], s.field = gd, s.id = f.id;
    }
    prof = s.prof.data();
  }
  const float cmax = float(T.nc - 1);
  const int ncI = T.nc;
  const float* td = T.d1.data();
  const float lclLo = k.lcl - 0.4f, iFade = 1.f / 0.37f, tb0 = T.b0, tb1 = T.b1, kExpSc = (1.f - kKappa) / 3.f;
  constexpr float kLog10of2 = 0.30102999566f;
  for (int i0 = 0; i0 < n; i0 += kChunk) {
    const int m = std::min(kChunk, n - i0);
    float Y[kChunk], LC[kChunk], BB[kChunk];
    const float* px = rgb + 3 * std::size_t(i0);
    const float* us = u + i0;
    const float* vs = v + i0;
    float rgbP[3 * kChunk], uP[kChunk], vP[kChunk];
    if (m < kChunk) {  // the tail of a row: padded with its last pixel so that the loops below run on whole chunks (no index clamp in them: they vectorise)
      for (int i = 0; i < kChunk; ++i) {
        const int j = i < m ? i : m - 1;
        rgbP[3 * i] = px[3 * j], rgbP[3 * i + 1] = px[3 * j + 1], rgbP[3 * i + 2] = px[3 * j + 2], uP[i] = us[j], vP[i] = vs[j];
      }
      px = rgbP, us = uP, vs = vP;
    }
    for (int i = 0; i < kChunk; ++i) {
      const float r = std::max(px[3 * i] * g3[0], 0.f), g = std::max(px[3 * i + 1] * g3[1], 0.f), b = std::max(px[3 * i + 2] * g3[2], 0.f);
      Y[i] = kLumR * r + kLumG * g + kLumB * b;
      LC[i] = std::max(flog2(std::max(Y[i], 1e-9f)) - ev, lfloor);
    }
    int OFF[kChunk];
    float FX[kChunk], FY[kChunk], FZ[kChunk], LCC[kChunk], DEN[kChunk];
    for (int i = 0; i < kChunk; ++i) {
      const float lc0 = LC[i];
      const float gx = std::min(std::max(us[i], 0.f), 1.f) * gwm;
      const float gy = std::min(std::max(vs[i], 0.f), 1.f) * ghm;
      const float gz = std::min(std::max((lc0 - f.lmin) * k.invLstep, 0.f), zmax);
      const int x0 = std::min(int(gx), gwi - 2), y0 = std::min(int(gy), ghi - 2), z0 = std::min(int(gz), nbi - 2);
      FX[i] = gx - float(x0), FY[i] = gy - float(y0), FZ[i] = gz - float(z0);
      OFF[i] = prof ? (z0 * gwi + x0) * 2 : ((z0 * ghi + y0) * gwi + x0) * 2;
      LCC[i] = std::min(std::max(lc0, f.lmin), lhi);
    }
    if (prof) {
      for (int i = 0; i < kChunk; ++i) {  // the two cells (x0, x0 + 1) of a z level are 4 contiguous floats {num, den, num, den}: one 16-byte load per level, lerp in z, then in x
        const float* c = prof + OFF[i];
        const V4 w = V4ld(c) + FZ[i] * (V4ld(c + sy) - V4ld(c));
        const V4 lo = V4pair(w, 0), hi = V4pair(w, 2);
        const V4 r = lo + FX[i] * (hi - lo);
        BB[i] = r[0];
        DEN[i] = r[1];
      }
#pragma clang loop vectorize(enable) interleave(enable)
      for (int i = 0; i < kChunk; ++i) BB[i] = (BB[i] + kPrior * LCC[i]) / (DEN[i] + kPrior) + ev;
    } else {
      for (int i = 0; i < kChunk; ++i) {
        const float fx = FX[i], fy = FY[i], fz = FZ[i];
        const float* c = gd + OFF[i];
        float acc[4] = {0.f, 0.f, 0.f, 0.f};
        for (int dz = 0; dz < 2; ++dz) {
          const float wz = dz ? fz : 1.f - fz;
          for (int dy = 0; dy < 2; ++dy) {
            const float wzy = wz * (dy ? fy : 1.f - fy);
            const float* q = c + std::size_t(dz) * sz + std::size_t(dy) * sy;
            const float w0 = wzy * (1.f - fx), w1 = wzy * fx;
            acc[0] += w0 * q[0], acc[1] += w0 * q[1], acc[2] += w1 * q[2], acc[3] += w1 * q[3];
          }
        }
        BB[i] = (acc[0] + acc[2] + kPrior * LCC[i]) / (acc[1] + acc[3] + kPrior) + ev;
      }
    }
    // gE(L, b) = A(b) + Bm(b) fadeDn(L) + kcf(b) clamp(L - b, +-1.5): the three functions of b come from a 1D table (4 floats per column, piecewise linear in b)
    int CO[kChunk];
    float CF[kChunk];
#pragma clang loop vectorize(enable) interleave(enable)
    for (int i = 0; i < kChunk; ++i) {
      float cc = 0.f;
      for (int q = 0; q < 5; ++q) cc += std::min(std::max(BB[i] - T.segSt[q], 0.f), T.segLen[q]) * T.segSc[q];
      cc = std::min(cc, cmax);
      const int c0 = std::min(int(cc), ncI - 2);
      CF[i] = cc - float(c0);
      CO[i] = c0 * 4;
    }
    float AA[kChunk], BM[kChunk], KC[kChunk];
    for (int i = 0; i < kChunk; ++i) {
      const float* q = td + CO[i];
      const V4 v4 = V4ld(q) + CF[i] * (V4ld(q + 4) - V4ld(q));
      AA[i] = v4[0];
      BM[i] = v4[1];
      KC[i] = v4[2];
    }
    float GE[kChunk];
#pragma clang loop vectorize(enable) interleave(enable)
    for (int i = 0; i < kChunk; ++i) {
      const float L = LC[i] + ev;
      const float fadeDn = 1.f - fsmooth(lclLo, iFade, L);
      const float dlt = std::min(std::max(L - std::min(std::max(BB[i], tb0), tb1), -1.5f), 1.5f);
      const float ge = AA[i] + BM[i] * fadeDn + KC[i] * dlt;
      GE[i] = ge;
    }
    float DS[kChunk];
    // chroma term: a darkening keeps kKappa of the colourfulness it would lose; a lift is pulled toward grey near the noise floor, weighted by min(2 (g - 1), 1)
#pragma clang loop vectorize(enable) interleave(enable)
    for (int i = 0; i < kChunk; ++i) {
      const float ge = GE[i];
      // expm1 of ge ln2 (a lift) or of ge kExpSc ln2 (a darkening): one polynomial, valid for the clamped argument (error < 4e-6)
      const float y = std::min(std::max(ge * (ge < 0.f ? kExpSc * 0.69314718f : 0.69314718f), -0.5f), 0.45f);
      const float em = y * (1.f + y * (0.5f + y * (1.f / 6.f + y * (1.f / 24.f + y * (1.f / 120.f + y * (1.f / 720.f))))));
      const float sc = ge < 0.f ? em : (ge > 0.f ? (fsmooth(yn5, iyn, Y[i]) - 1.f) * std::min(2.f * em, 1.f) : 0.f);
      DS[i] = Y[i] <= 1e-9f ? 0.f : sc;
      GE[i] = ge * kLog10of2;
    }
    std::memcpy(dl + i0, GE, sizeof(float) * std::size_t(m));
    std::memcpy(ds + i0, DS, sizeof(float) * std::size_t(m));
  }
}

void fitTermsRef(const HdrField& f, const HdrRowConsts& k, float u, float v, const float rgb[3], const float gain[3], float* dl, float* ds) {
  const HdrParams& p = k.p;
  const GainTable& T = *k.tab;
  const float gg[3] = {gain ? gain[0] : 1.f, gain ? gain[1] : 1.f, gain ? gain[2] : 1.f};
  const float r = std::max(rgb[0] * gg[0], 0.f), g = std::max(rgb[1] * gg[1], 0.f), b = std::max(rgb[2] * gg[2], 0.f);
  const float Y = kLumR * r + kLumG * g + kLumB * b;
  const float lc0 = std::max(std::log2(std::max(Y, 1e-9f)) - p.ev, std::log2(kFloor));
  const float base = sliceBase(f, u, v, lc0) + p.ev;
  const float L = lc0 + p.ev;
  float cc = 0.f;
  for (int q = 0; q < 5; ++q) cc += std::min(std::max(base - T.segSt[q], 0.f), T.segLen[q]) * T.segSc[q];
  cc = std::min(cc, float(T.nc - 1));
  const int c0 = std::min(int(cc), T.nc - 2);
  const float fc = cc - float(c0);
  auto col = [&](int c, int j) { return T.d1[std::size_t(c) * 4 + j]; };
  const float A = col(c0, 0) + fc * (col(c0 + 1, 0) - col(c0, 0)), Bm = col(c0, 1) + fc * (col(c0 + 1, 1) - col(c0, 1)), Kc = col(c0, 2) + fc * (col(c0 + 1, 2) - col(c0, 2));
  const float fadeDn = 1.f - smooth(k.lcl - 0.4f, k.lcl - 0.03f, L);
  const float ge = A + Bm * fadeDn + Kc * std::min(std::max(L - std::min(std::max(base, T.b0), T.b1), -1.5f), 1.5f);
  const float sd = std::exp2(ge * ((1.f - kKappa) / 3.f)) - 1.f;
  const float wl = std::min((std::exp2(ge) - 1.f) * 2.f, 1.f);
  const float sc = ge < 0.f ? sd : (ge > 0.f ? (smooth(0.5f * p.yn, 12.f * p.yn, Y) - 1.f) * wl : 0.f);
  *dl = ge * 0.30102999566f;
  *ds = Y <= 1e-9f ? 0.f : sc;
}

void fitTermsExact(const HdrField& f, const HdrParams& p, float u, float v, const float rgb[3], const float gain[3], float* dl, float* ds) {
  const float gg[3] = {gain ? gain[0] : 1.f, gain ? gain[1] : 1.f, gain ? gain[2] : 1.f};
  const float Y = kLumR * std::max(rgb[0] * gg[0], 0.f) + kLumG * std::max(rgb[1] * gg[1], 0.f) + kLumB * std::max(rgb[2] * gg[2], 0.f);
  const float lc0 = std::log2(std::max(Y * std::exp2(-p.ev), kFloor));
  const float b = sliceBase(f, u, v, lc0) + p.ev;
  const float gE = gainEv(p, lc0 + p.ev, b);
  const float g = std::exp2(gE);
  float sc = 0.f;
  if (g < 1.f) sc = std::pow(g, (1.f - kKappa) / 3.f) - 1.f;
  else if (g > 1.f) sc = (smooth(0.5f * p.yn, 12.f * p.yn, Y) - 1.f) * std::min((g - 1.f) * 2.f, 1.f);
  *dl = gE * 0.30102999566f;
  *ds = Y <= 1e-9f ? 0.f : sc;
}

}  // namespace hdr
}  // namespace dapple
