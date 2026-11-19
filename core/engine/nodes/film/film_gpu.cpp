// Film nodes as GPU passes. See film_gpu.h.
#include "engine/nodes/film/film_gpu.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "engine/nodes/film/film_node_internal.h"

namespace dapple::engine::filmnode {

float halfToFloat(std::uint16_t h) {
  const std::uint32_t sign = std::uint32_t(h & 0x8000u) << 16, exp = (h >> 10) & 0x1Fu, man = h & 0x3FFu;
  std::uint32_t bits;
  if (exp == 0) {
    if (man == 0) {
      bits = sign;
    } else {  // denormal
      int e = -1;
      std::uint32_t m = man;
      do {
        ++e;
        m <<= 1;
      } while (!(m & 0x400u));
      bits = sign | std::uint32_t(127 - 15 - e) << 23 | (m & 0x3FFu) << 13;
    }
  } else if (exp == 31) {
    bits = sign | 0x7F800000u | man << 13;
  } else {
    bits = sign | (exp + 112) << 23 | man << 13;
  }
  float f;
  std::memcpy(&f, &bits, 4);
  return f;
}

using gpu::GpuGraph;
using gpu::H;

namespace {

struct PointU {
  float m0[4], m1[4], m2[4];
  float gam[4];
  float dq[4][4];
  float dmin[4], dscale[4];
  std::int32_t dim[4];
  std::int32_t lutN[4];
  float misc[4];
  std::int32_t src[4];
  float dsub[4];
  std::int32_t org[4];  // origin of the window in the frame (frame sized source / inhibitor field), 0 for a whole frame
};

struct GrainU {
  std::int32_t dim[4], org[4];
  std::uint32_t stream[4];
  float pa[3][4], pb[3][4], pc[3][4], pd[3][4];
};
// film_grain.comp: stream[3] = (layer + 1) | mask << 4 (layer -1: the sum of the layers; mask: channels whose layers are blurred separately),
// pd[0][3] / pd[1][3] = int bit patterns frame w | h << 16 and origin x | y << 16 of the density image in the frame.
void packGrainWindow(GrainU& u, int layer, unsigned mask, int fw, int fh, int x0, int y0) {
  u.stream[3] = std::uint32_t(layer + 1) | (mask << 4);
  const std::int32_t f = fw | (fh << 16), o = x0 | (y0 << 16);
  std::memcpy(&u.pd[0][3], &f, 4);
  std::memcpy(&u.pd[1][3], &o, 4);
}
constexpr int kDyeTaps = 255;  // film_dye.comp: half taps per channel (the tap table is a buffer)
struct DyeU {                  // film_dye.comp
  std::int32_t dim[4], rad[4], tr[4], tp[4];
  float ln[4];
  std::uint32_t stream[4];
  std::int32_t rad1[4], rad2[4];
};
struct PostU {
  std::int32_t dim[4], org[4];
  float glare[4], white[4];
  std::uint32_t stream[4];
  float taps[20];
};

PointU pointUniforms(const FilmResolved& r, const GpuFilmTables& tb, int w, int h) {
  PointU u{};
  for (int c = 0; c < 3; ++c)
    for (int i = 0; i < 4; ++i) {
      const float v = tb.mIn[c * 4 + i] * std::max(0.f, r.gain[c]);
      (c == 0 ? u.m0 : c == 1 ? u.m1 : u.m2)[i] = v;
    }
  for (int c = 0; c < 3; ++c) u.gam[c] = tb.gamma[c];
  u.gam[3] = tb.curveX0;
  for (int k = 0; k < 3; ++k)
    for (int i = 0; i < 4; ++i) u.dq[k][i] = tb.dirQ[k * 4 + i];
  for (int i = 0; i < 4; ++i) u.dq[3][i] = tb.dirQ0[i];
  for (int i = 0; i < 4; ++i) {
    u.dmin[i] = tb.dmin[i];
    u.dscale[i] = tb.dscale[i];
  }
  u.dim[0] = w;
  u.dim[1] = h;
  u.dim[2] = tb.rawN;
  u.dim[3] = tb.curveN;
  u.lutN[0] = tb.lutN;
  u.misc[0] = tb.curveInvDx;
  u.misc[1] = 1.f;
  u.misc[2] = r.displayRef ? 1.f : 0.f;  // display-referred source: film_point.comp drInverse in front of the input matrix
  // the scene range fit (film_point.comp fitApply) rides in the unused w components: weights of the neutral axis in m0.w m1.w m2.w, neutral offsets in dq0.w dq1.w dq2.w,
  // dq3.w = 1 when the input carries the packed terms (the uniform block is at its 256-byte limit)
  u.m0[3] = tb.fitW[0], u.m1[3] = tb.fitW[1], u.m2[3] = tb.fitW[2];
  u.dq[0][3] = tb.fitK[0], u.dq[1][3] = tb.fitK[1], u.dq[2][3] = tb.fitK[2];
  u.dq[3][3] = r.fitGpu ? 1.f : 0.f;
  return u;
}

// ---- Gaussian mixtures (mirror of film_spatial.cpp mixImpl / levelCombine) --------------------------------------------------------------
struct MixU {
  std::int32_t dim[4];
  float s[4];
  float taps[20];
};
constexpr int kMaxTaps = 19;

struct LevelComp {
  std::vector<float> w;  // half taps, unit sum
  float weight = 0;
  int r = 0;
};

struct Mix {
  gpu::GpuRecorder& r;
  bool ok = true;
  H img(int w, int h) { return r.g.transient(hal::Format::R32F, std::uint32_t(w), std::uint32_t(h)); }
  void disp(const char* shader, const MixU& u, std::initializer_list<GpuGraph::Use> uses, int w, int h) {
    const hal::PipelineH p = r.pl(shader, {});
    if (!p) {
      ok = false;
      return;
    }
    r.g.dispatch(shader, p, uses, r.gx(w), r.gy(h), &u, sizeof u);
  }
  H down(H src, int sw, int sh) {
    const int dw = (sw + 1) / 2, dh = (sh + 1) / 2;
    const H d = img(dw, dh);
    MixU u{};
    u.dim[0] = dw;
    u.dim[1] = dh;
    u.dim[2] = sw;
    u.dim[3] = sh;
    disp("film_down", u, {GpuGraph::R(src), GpuGraph::W(d)}, dw, dh);
    return d;
  }
  // dst = w0 * src + sum of components of src (+ upsample of `up`), size w x h
  H levelCombine(H src, int w, int h, double w0, const std::vector<LevelComp>& comps, H up, int upW = 0, int upH = 0) {
    const H dst = img(w, h);
    MixU u{};
    u.dim[0] = w;
    u.dim[1] = h;
    u.dim[2] = up >= 0 ? upW : 0;
    u.dim[3] = up >= 0 ? upH : 0;
    u.s[0] = float(w0);
    disp("film_base", u, {GpuGraph::R(src), GpuGraph::R(up >= 0 ? up : src), GpuGraph::W(dst)}, w, h);
    for (const LevelComp& c : comps) {
      if (c.r > kMaxTaps) {
        ok = false;
        r.unsupported = true, r.err = "film GPU: mixture component too wide for the tap table";
        return dst;
      }
      MixU f{};
      f.dim[0] = w;
      f.dim[1] = h;
      f.dim[2] = c.r;
      f.s[0] = c.weight;
      for (int i = 0; i <= c.r; ++i) f.taps[i] = c.w[std::size_t(i)];
      const H tmp = img(w, h);
      disp("film_firh", f, {GpuGraph::R(src), GpuGraph::W(tmp)}, w, h);
      disp("film_firv", f, {GpuGraph::R(tmp), GpuGraph::RW(dst)}, w, h);
    }
    return dst;
  }
  // `src`: full resolution (w x h) input, or the half-resolution input when `half`.
  H mixture(H src, int W, int Hh, const fd::Mixture& mix, bool half) {
    const double kMinLowSigma = half ? 1.6 : 2.0;
    double w0 = mix.w0;
    int avail = 0;
    {
      int w = W, h = Hh;
      while (avail < 14) {
        const int nw = (w + 1) / 2, nh = (h + 1) / 2;
        if (nw < 2 || nh < 2) break;
        w = nw;
        h = nh;
        ++avail;
      }
    }
    std::vector<std::vector<LevelComp>> per(std::size_t(avail) + 1);
    int maxLevel = 0;
    for (const fd::GaussComp& g : mix.comps) {
      if (g.w == 0) continue;
      LevelComp lc;
      int k = 0;
      double sl = g.sigma;
      if (g.sigma >= 3.0) {
        k = int(std::floor(std::log2(g.sigma / kMinLowSigma)));
        k = std::clamp(k, half ? 1 : 0, avail);
        if (k > 0) {
          const double f = double(1 << std::min(k, 30));
          sl = std::sqrt(std::max(g.sigma * g.sigma - (f * f - 1.0) / 12.0, 0.25)) / f;
        }
      }
      std::vector<float> taps;
      int rr;
      if (g.sigma < 3.0) {
        fd::gaussTaps(g.sigma, taps, rr);
      } else {
        rr = fd::wideGaussRadius(sl);
        std::vector<double> t(std::size_t(rr) + 1);
        double sum = 0;
        for (int i = 0; i <= rr; ++i) {
          t[std::size_t(i)] = std::exp(-double(i) * i / (2.0 * sl * sl));
          sum += i == 0 ? t[std::size_t(i)] : 2 * t[std::size_t(i)];
        }
        taps.resize(std::size_t(rr) + 1);
        for (int i = 0; i <= rr; ++i) taps[std::size_t(i)] = float(t[std::size_t(i)] / sum);
      }
      if (rr == 0) {
        w0 += g.w;
        continue;
      }
      lc.r = rr;
      lc.w = taps;
      lc.weight = float(g.w);
      per[std::size_t(k)].push_back(std::move(lc));
      maxLevel = std::max(maxLevel, k);
    }
    if (maxLevel == 0) return levelCombine(src, W, Hh, w0, per[0], -1);
    std::vector<H> P(std::size_t(maxLevel) + 1, -1), L(std::size_t(maxLevel) + 2, -1);
    std::vector<int> pw(std::size_t(maxLevel) + 1), ph(std::size_t(maxLevel) + 1);
    pw[0] = W;
    ph[0] = Hh;
    if (!half) P[0] = src;
    for (int k = 1; k <= maxLevel; ++k) {
      pw[std::size_t(k)] = (pw[std::size_t(k) - 1] + 1) / 2;
      ph[std::size_t(k)] = (ph[std::size_t(k) - 1] + 1) / 2;
      if (k == 1 && half) {
        P[1] = src;
        continue;
      }
      P[std::size_t(k)] = down(P[std::size_t(k) - 1], pw[std::size_t(k) - 1], ph[std::size_t(k) - 1]);
    }
    for (int k = maxLevel; k >= 1; --k)
      L[std::size_t(k)] = levelCombine(P[std::size_t(k)], pw[std::size_t(k)], ph[std::size_t(k)], 0.0, per[std::size_t(k)], k < maxLevel ? L[std::size_t(k) + 1] : -1,
                              k < maxLevel ? pw[std::size_t(k) + 1] : 0, k < maxLevel ? ph[std::size_t(k) + 1] : 0);
    // final level: dst = w0 * src + comps(src) + up2(L1); the half input has no level-0 components
    return half ? levelCombine(L[1], W, Hh, 0.0, {}, L[1], pw[1], ph[1]) : levelCombine(src, W, Hh, w0, per[0], L[1], pw[1], ph[1]);
  }

  H split(H rgba, int w, int h, int c) {
    const H d = img(w, h);
    MixU u{};
    u.dim[0] = w;
    u.dim[1] = h;
    u.dim[3] = c;
    disp("film_split", u, {GpuGraph::R(rgba), GpuGraph::W(d)}, w, h);
    return d;
  }
  H merge(H a, H b, H c, int w, int h) {
    const H d = r.g.transient(hal::Format::RGBA32F, std::uint32_t(w), std::uint32_t(h));
    MixU u{};
    u.dim[0] = w;
    u.dim[1] = h;
    disp("film_merge", u, {GpuGraph::R(a), GpuGraph::R(b), GpuGraph::R(c), GpuGraph::W(d)}, w, h);
    return d;
  }
};

// ---- Gaussian mixtures of all three channels at once (film_mix3.comp, section 20.3) -------------------------------------------------------
// The same decomposition as Mix::mixture (pyramid level per component, direct taps below sigma 3), but the planes are RGBA32F with one
// channel per colour and a pass filters up to four component slots of all channels while it reads its input once. A V pass sums its
// slots and carries the accumulator, so a level costs one H and one V pass per four component slots (the base pass is folded in).
struct Comp3 {
  int r = 0;
  std::vector<float> w;  // half taps, unit sum
  float weight = 0;
  float sigma = 0;  // the component's sigma in pixels of the picture (the quarter-scale evaluation of levels 0 and 1 scales it)
};
struct Mix3U {
  std::int32_t dim[4];
  std::int32_t sz[4];
  float w0[4];
  std::int32_t org[4];  // film_mix3.comp: MODE 0 destination / source offsets, MODE 2 / 3 origin of the window in the picture
};
// film_v3 reads its taps straight through the texture path (no shared-memory column tile) on unified-memory GPUs (phone SoCs: Adreno
// 840 runs it 2.2x faster, find-n5.md); the staged version stays for discrete GPUs (a few percent faster there).
// DAPPLE_FILM_V3_DIRECT=0 / 1 forces either.
std::atomic<int> g_v3Override{-1}, g_v3Verdict{-1};
bool v3Direct(const hal::Device& d) {
  static const int forced = [] { const char* e = std::getenv("DAPPLE_FILM_V3_DIRECT"); return e && (e[0] == '0' || e[0] == '1') ? e[0] - '0' : -1; }();
  if (forced >= 0) return forced == 1;
  const int o = g_v3Override.load();  // the warm-up measurement renders the frame with each variant
  if (o >= 0) return o == 1;
  const int v = g_v3Verdict.load();  // the measured verdict of this device (cached with the probe); no rule on platform or vendor
  if (v >= 0) return v == 1;
  if (d.caps().vendorId == 0x106b) return false;  // Apple GPUs (unified memory, but threadgroup memory is fast): the staged, register-blocked pass is 2x faster (M1)
  return d.caps().unifiedMemory;  // before the measurement: the rule measured on Adreno
}
struct Mix3 {
  gpu::GpuRecorder& r;
  bool ok = true;
  // interactive tier (quality 1): every component of sigma >= 3 goes to pyramid level >= 1 (kMinLowSigma 1.5 instead of 2.0): the wide halation tail then
  // costs a quarter of the pixels (wave 8, Adreno 710: film_h3 + film_v3 were 60 % of the frame); DAPPLE_FILM_FASTLOW=0 turns it off
  bool fastLow = false;
  H img(int w, int h) { return r.g.transient(hal::Format::RGBA16F, std::uint32_t(w), std::uint32_t(h)); }
  H tapsH = -1;
  // `n` vec4 of tap table in the slot's host-visible buffer; returns the offset (vec4 units) or -1
  float* tapTable(int n, std::int32_t& off) {
    if (!r.taps.mapped || std::uint64_t(r.tapNext + n) * 16 > r.taps.bytes) {
      ok = false;
      r.unsupported = true, r.err = "film GPU: tap table buffer full";
      return nullptr;
    }
    if (tapsH < 0) tapsH = r.g.externalBuf(r.taps);
    off = std::int32_t(r.tapNext);
    float* p = static_cast<float*>(r.taps.mapped) + std::size_t(r.tapNext) * 4;
    r.tapNext += std::uint32_t(n);
    std::memset(p, 0, std::size_t(n) * 16);
    return p;
  }
  bool pass(const char* shader, std::initializer_list<hal::SpecConst> spec, const Mix3U& u, std::initializer_list<GpuGraph::Use> uses, int w, int h) {
    const hal::PipelineH p = r.pl(shader, spec);
    if (!p) return ok = false;
    r.g.dispatch(shader, p, uses, r.gx(w), r.gy(h), &u, sizeof u);
    return true;
  }
  H down(H src, int sw, int sh) {
    const int dw = (sw + 1) / 2, dh = (sh + 1) / 2;
    const H d = img(dw, dh);
    Mix3U u{};
    u.dim[0] = dw;
    u.dim[1] = dh;
    u.sz[0] = sw;
    u.sz[1] = sh;
    pass("film_d3", {}, u, {GpuGraph::R(src), GpuGraph::W(d)}, dw, dh);
    return d;
  }
  // The box average of the window `src` (sw x sh) for the output pixels [sx, sx + cw) x [sy, sy + ch) of its down plane, written into `dst` (a plane of
  // the whole picture's size) at (dx, dy): the tile's share of a plane that is assembled window by window.
  void downInto(H src, int sw, int sh, int sx, int sy, int cw, int ch, H dst, int dx, int dy) {
    Mix3U u{};
    u.dim[0] = cw;
    u.dim[1] = ch;
    u.sz[0] = sw;
    u.sz[1] = sh;
    u.org[0] = dx;
    u.org[1] = dy;
    u.org[2] = sx;
    u.org[3] = sy;
    pass("film_d3", {}, u, {GpuGraph::R(src), GpuGraph::W(dst)}, cw, ch);
  }
  // dst = w0 * src + comps(src) (+ upsample of `up`), size w x h; comps[c] = the components of channel c at this level
  // `upSame`: `up` is a plane of the output's size that is added as it is (the quarter-scale evaluation), not a lower level that is upsampled
  H combine(H src, int w, int h, const double w0[3], std::vector<Comp3> comps[3], H up, int upW, int upH, int orgX = 0, int orgY = 0, bool upSame = false) {
    for (int c = 0; c < 3; ++c)
      std::stable_sort(comps[c].begin(), comps[c].end(), [](const Comp3& a, const Comp3& b) { return a.r > b.r; });
    std::size_t nj = 0;
    for (int c = 0; c < 3; ++c) nj = std::max(nj, comps[c].size());
    const int hasUp = up >= 0 ? 1 : 0;
    Mix3U base{};
    base.dim[0] = w;
    base.dim[1] = h;
    base.sz[0] = hasUp ? upW : 0;
    base.sz[1] = hasUp ? upH : 0;
    for (int c = 0; c < 3; ++c) base.w0[c] = float(w0[c]);
    base.org[0] = orgX;
    base.org[1] = orgY;
    if (nj == 0) {
      const H dst = img(w, h);
      pass("film_b3", {{2, hasUp}, {4, upSame ? 1 : 0}}, base, {GpuGraph::R(src), GpuGraph::R(hasUp ? up : src), GpuGraph::W(dst)}, w, h);
      return dst;
    }
    H acc = -1;
    const bool staged = !v3Direct(r.dev);
    auto slotRadius = [&](std::size_t j) {
      int rj = 0;
      for (int c = 0; c < 3; ++c)
        if (j < comps[c].size()) rj = std::max(rj, comps[c][j].r);
      return rj;
    };
    for (std::size_t j0 = 0, step = 0; j0 < nj; j0 += step) {
      // a chunk of up to four slots; with the staged passes the narrow slots (radius <= 4) and the wide ones go to different chunks
      auto radiusClass = [&](std::size_t j) { const int rj = slotRadius(j); return rj <= 4 ? 0 : 1; };
      int nc = 1;
      while (nc < 4 && j0 + std::size_t(nc) < nj && (!staged || radiusClass(j0 + std::size_t(nc)) == radiusClass(j0))) ++nc;
      step = std::size_t(nc);
      const bool fused = staged && radiusClass(j0) == 0 && nc >= 2;  // a single narrow slot is not faster fused
      Mix3U hu = base, vu = base;
      float* ht = tapTable(nc * 20, hu.dim[3]);
      float* vt = tapTable(nc * 20, vu.dim[3]);
      if (!ht || !vt) return src;
      int R = 0;
      for (int jj = 0; jj < nc; ++jj)
        for (int c = 0; c < 3; ++c) {
          if (j0 + jj >= comps[c].size()) continue;
          const Comp3& cp = comps[c][j0 + jj];
          if (cp.r > kMaxTaps) {
            ok = false;
            r.unsupported = true, r.err = "film GPU: mixture component too wide for the tap table";
            return src;
          }
          R = std::max(R, cp.r);
          for (int k = 0; k <= cp.r; ++k) {
            ht[(jj * 20 + k) * 4 + c] = cp.w[std::size_t(k)];
            vt[(jj * 20 + k) * 4 + c] = cp.weight * cp.w[std::size_t(k)];
          }
        }
      if (std::getenv("DAPPLE_FILM_MIXDBG")) {
        std::fprintf(stderr, "mix3 %dx%d chunk %zu nc %d R %d hasUp %d comps r:", w, h, j0 / 4, nc, R, hasUp);
        for (int c = 0; c < 3; ++c) {
          std::fprintf(stderr, " [");
          for (std::size_t j = 0; j < comps[c].size(); ++j) std::fprintf(stderr, "%d(%.3f) ", comps[c][j].r, comps[c][j].weight);
          std::fprintf(stderr, "]");
        }
        std::fprintf(stderr, "\n");
      }
      // per-slot radius for the direct vertical pass (tap table entry 0, w; the taps use rgb): a slot of radius 1 next to a slot of radius 16 loops 1, not 16
      for (int jj = 0; jj < nc; ++jj) {
        int rj = 0;
        for (int c = 0; c < 3; ++c)
          if (j0 + jj < comps[c].size()) rj = std::max(rj, comps[c][j0 + jj].r);
        vt[(jj * 20) * 4 + 3] = float(rj);
      }
      hu.dim[2] = vu.dim[2] = R;
      vu.sz[2] = r.lx;
      vu.sz[3] = r.ly;
      if (fused) {  // narrow slots (radius <= 4): horizontal and vertical FIR in one pass, no intermediate planes (film_mix3.comp MODE 4)
        const bool first = j0 == 0;
        const H A = first ? src : acc;
        const H dst = img(w, h);
        vu.org[2] = hu.dim[3];
        pass("film_hv3", {{0, nc}, {1, first ? 1 : 0}, {2, first && hasUp ? 1 : 0}, {4, upSame ? 1 : 0}}, vu,
             {GpuGraph::R(src), GpuGraph::R(A), GpuGraph::R(first && hasUp ? up : A), GpuGraph::W(dst), GpuGraph::R(tapsH)}, w, h);
        acc = dst;
        continue;
      }
      H t[4];
      for (int jj = 0; jj < 4; ++jj) t[jj] = r.g.transient(hal::Format::RGBA16F, std::uint32_t(jj < nc ? w : 1), std::uint32_t(jj < nc ? h : 1));
      pass("film_h3", {{0, nc}}, hu,
           {GpuGraph::R(src), GpuGraph::W(t[0]), GpuGraph::W(t[1]), GpuGraph::W(t[2]), GpuGraph::W(t[3]), GpuGraph::R(tapsH)}, (w + 3) / 4, h);
      const bool first = j0 == 0;
      const H A = first ? src : acc;
      const H dst = img(w, h);
      const H d = r.dummy(hal::Format::RGBA16F);
      pass("film_v3", {{0, nc}, {1, first ? 1 : 0}, {2, first && hasUp ? 1 : 0}, {3, v3Direct(r.dev) ? 1 : 0}, {4, upSame ? 1 : 0}}, vu,
           {GpuGraph::R(t[0]), GpuGraph::R(nc > 1 ? t[1] : d), GpuGraph::R(nc > 2 ? t[2] : d), GpuGraph::R(nc > 3 ? t[3] : d), GpuGraph::R(A),
            GpuGraph::R(first && hasUp ? up : A), GpuGraph::W(dst), GpuGraph::R(tapsH)},
           w, v3Direct(r.dev) ? h : (h + 3) / 4);  // the staged pass computes four rows per thread
      acc = dst;
    }
    return acc;
  }
  // The components of a mixture by pyramid level, for a picture of W x Hh (or its half-resolution input when `half`).
  struct Plan {
    double w0[3] = {0, 0, 0};
    std::vector<std::vector<Comp3>> per[3];  // [channel][level]
    int maxLevel = 0;
    bool half = false;
    void level(int k, std::vector<Comp3> (&out)[3]) const {
      for (int c = 0; c < 3; ++c) out[c] = per[c][std::size_t(k)];
    }
  };
  static constexpr double faintWeight() { return 0.003; }
  static Plan plan(int W, int Hh, const fd::Mixture* mix, bool half, bool fastLow) {
    Plan pn;
    pn.half = half;
    double* w0 = pn.w0;
    std::vector<std::vector<Comp3>>* per = pn.per;
    int& maxLevel = pn.maxLevel;
    const double kMinLowSigma = half ? 1.6 : (fastLow ? 1.0 : 2.0), lowCut = fastLow ? 2.0 : 3.0;
    int avail = 0;
    {
      int w = W, h = Hh;
      while (avail < 14) {
        const int nw = (w + 1) / 2, nh = (h + 1) / 2;
        if (nw < 2 || nh < 2) break;
        w = nw;
        h = nh;
        ++avail;
      }
    }
    for (int c = 0; c < 3; ++c) {
      w0[c] = mix[c].w0;
      per[c].resize(std::size_t(avail) + 1);
      for (const fd::GaussComp& g : mix[c].comps) {
        if (g.w == 0) continue;
        Comp3 lc;
        int k = 0;
        double sl = g.sigma;
        // a faint wide component (weight < 0.3 %: the tails of the halation mixtures) goes to the half-resolution level as soon as its sigma allows (GPU only,
        // the same rule as the interactive tier: its share of the output is below 0.1 % of the range, and it costs 27 taps of a full-resolution pass)
        const bool faint = !half && g.w < faintWeight() && g.sigma >= 2.0;
        if (g.sigma >= lowCut || faint) {
          k = int(std::floor(std::log2(g.sigma / (faint ? std::min(kMinLowSigma, 1.0) : kMinLowSigma))));
          k = std::clamp(k, half ? 1 : 0, avail);
          if (k > 0) {
            const double f = double(1 << std::min(k, 30));
            sl = std::sqrt(std::max(g.sigma * g.sigma - (f * f - 1.0) / 12.0, 0.25)) / f;
          }
        }
        std::vector<float> taps;
        int rr;
        if (g.sigma < lowCut && !faint) {
          fd::gaussTaps(g.sigma, taps, rr);
        } else {
          rr = fd::wideGaussRadius(sl);
          std::vector<double> t(std::size_t(rr) + 1);
          double sum = 0;
          for (int i = 0; i <= rr; ++i) {
            t[std::size_t(i)] = std::exp(-double(i) * i / (2.0 * sl * sl));
            sum += i == 0 ? t[std::size_t(i)] : 2 * t[std::size_t(i)];
          }
          taps.resize(std::size_t(rr) + 1);
          for (int i = 0; i <= rr; ++i) taps[std::size_t(i)] = float(t[std::size_t(i)] / sum);
        }
        if (rr == 0) {
          w0[c] += g.w;
          continue;
        }
        lc.r = rr;
        lc.w = taps;
        lc.weight = float(g.w);
        lc.sigma = float(g.sigma);
        per[c][std::size_t(k)].push_back(std::move(lc));
        maxLevel = std::max(maxLevel, k);
      }
    }
    return pn;
  }
  // Size of pyramid level k of a W x Hh picture (a half-resolution input is level 1).
  static void levelSize(int W, int Hh, int k, int& w, int& h) {
    w = W;
    h = Hh;
    for (int i = 0; i < k; ++i) w = (w + 1) / 2, h = (h + 1) / 2;
  }
  // The level-2 input plane of the picture (the 4 x 4 box average of the mixture's input); `p1` = its level-1 plane (the input itself when `half`).
  // Only a mixture with components on levels >= 2 needs it.
  H level1(H src, int W, int Hh, bool half) {
    if (half) return src;
    return down(src, W, Hh);
  }
  H level2Input(H p1, int W, int Hh, bool half) {
    int w1, h1;
    levelSize(W, Hh, 1, w1, h1);
    return down(p1, w1, h1);
  }
  // L2: the accumulator plane of every component on levels >= 2, upsampled level by level to level 2. `p2` = level2Input of the whole picture.
  // -1 when the plan has no component above level 1.
  H buildLow(const Plan& pn, H p2, int W, int Hh) {
    if (pn.maxLevel < 2) return -1;
    const double zero[3] = {0, 0, 0};
    std::vector<H> P(std::size_t(pn.maxLevel) + 1, -1);
    std::vector<int> pw(std::size_t(pn.maxLevel) + 2), ph(std::size_t(pn.maxLevel) + 2);
    for (int k = 2; k <= pn.maxLevel + 0; ++k) levelSize(W, Hh, k, pw[std::size_t(k)], ph[std::size_t(k)]);
    P[2] = p2;
    for (int k = 3; k <= pn.maxLevel; ++k) P[std::size_t(k)] = down(P[std::size_t(k) - 1], pw[std::size_t(k) - 1], ph[std::size_t(k) - 1]);
    H L = -1;
    std::vector<Comp3> lv[3];
    for (int k = pn.maxLevel; k >= 2; --k) {
      pn.level(k, lv);
      L = combine(P[std::size_t(k)], pw[std::size_t(k)], ph[std::size_t(k)], zero, lv, k < pn.maxLevel ? L : -1, k < pn.maxLevel ? pw[std::size_t(k) + 1] : 0,
                  k < pn.maxLevel ? ph[std::size_t(k) + 1] : 0);
    }
    return L;
  }
  // Levels 1 and 0 of a window of the picture: the window's input `src` (ww x wh) with origin (ox, oy) in the picture (multiples of 4 unless 0; the window
  // ends on a multiple of 4 or at the picture's edge), plus the Catmull-Rom upsample of `L2`, the whole picture's level-2 accumulator plane
  // (l2w x l2h). `p1` = level1(src). Inside the window shrunk by the support of the level-1 / level-0 components every value is that of the whole picture.
  H combineWindow(const Plan& pn, H src, H p1, int ww, int wh, H L2, int l2w, int l2h, int ox, int oy) {
    std::vector<Comp3> lv[3];
    const double zero[3] = {0, 0, 0};
    if (pn.maxLevel == 0) {
      pn.level(0, lv);
      return combine(src, ww, wh, pn.w0, lv, -1, 0, 0);
    }
    int w1, h1;
    levelSize(ww, wh, 1, w1, h1);
    pn.level(1, lv);
    const H L1 = combine(p1, w1, h1, zero, lv, L2, L2 >= 0 ? l2w : 0, L2 >= 0 ? l2h : 0, ox / 2, oy / 2);
    // final level: dst = w0 * src + comps(src) + up2(L1); the half input has no level-0 components
    if (pn.half) {
      std::vector<Comp3> none[3];
      return combine(L1, ww, wh, zero, none, L1, w1, h1);
    }
    pn.level(0, lv);
    return combine(src, ww, wh, pn.w0, lv, L1, w1, h1);
  }
  // The mixture on the quarter-scale plane `in` (qw x qh, the level-2 grid of the picture): w0 * in + the components of levels 0 and 1 evaluated directly on
  // it with their sigma divided by 4 (a component below 0.3 px counts as identity weight) + `L2`, the accumulator of the components above (the same size,
  // -1 when there are none). It is the mixture's output at level 2 (section 59).
  H quarterApply(const Plan& pn, H in, int qw, int qh, H L2) {
    double w0[3] = {pn.w0[0], pn.w0[1], pn.w0[2]};
    std::vector<Comp3> lv[3];
    for (int c = 0; c < 3; ++c)
      for (std::size_t k = 0; k < std::min<std::size_t>(2, pn.per[c].size()); ++k)
        for (const Comp3& cp : pn.per[c][k]) {
          const double sq = double(cp.sigma) / 4.0;
          std::vector<float> taps;
          int rr = 0;
          if (sq >= 0.3) fd::gaussTaps(sq, taps, rr);
          if (sq < 0.3 || rr == 0) {
            w0[c] += cp.weight;
            continue;
          }
          Comp3 q;
          q.r = rr;
          q.w = taps;
          q.weight = cp.weight;
          q.sigma = cp.sigma;
          lv[c].push_back(std::move(q));
        }
    return combine(in, qw, qh, w0, lv, L2, qw, qh, 0, 0, true);
  }
  // The whole picture W x Hh as one window: levels 2.. built here.
  H mixture(const Plan& pn, H src, int W, int Hh) {
    if (pn.maxLevel == 0) return combineWindow(pn, src, -1, W, Hh, -1, 0, 0, 0, 0);
    const H p1 = level1(src, W, Hh, pn.half);
    const H L2 = pn.maxLevel >= 2 ? buildLow(pn, level2Input(p1, W, Hh, pn.half), W, Hh) : H(-1);
    int l2w, l2h;
    levelSize(W, Hh, 2, l2w, l2h);
    return combineWindow(pn, src, p1, W, Hh, L2, l2w, l2h, 0, 0);
  }
  // `src`: full resolution (W x Hh) RGBA32F input, or the half-resolution input when `half`.
  H mixture(H src, int W, int Hh, const fd::Mixture* mix, bool half) { return mixture(plan(W, Hh, mix, half, fastLow), src, W, Hh); }
  // Reach of a plan in full-resolution pixels: how far from a pixel the input must be valid for the value of the window combine to be the picture's.
  // Level 0 components read the input directly; level 1 components read the 2 x 2 box plane (2 x radius), the Catmull-Rom up-sample of level 1 reaches 2
  // pixels of level 1 and the box adds one pixel. Levels >= 2 come from the whole-picture plane.
  static int planReach(const Plan& pn) {
    int r0 = 0, r1 = 0;
    for (int c = 0; c < 3; ++c) {
      for (const Comp3& k : pn.per[c][0]) r0 = std::max(r0, k.r);
      if (pn.per[c].size() > 1)
        for (const Comp3& k : pn.per[c][1]) r1 = std::max(r1, k.r);
    }
    bool any1 = false;
    for (int c = 0; c < 3; ++c) any1 |= pn.per[c].size() > 1 && !pn.per[c][1].empty();
    int h = pn.half ? 0 : r0;
    if (any1) h = std::max(h, 2 * (r1 + 2) + 3);
    return h;
  }
};

// Separable FIR on a 3-channel image (half taps, unit sum), reflect boundary.
H fir4(gpu::GpuRecorder& r, H in, int w, int h, const Taps& t) {
  if (t.r > kMaxTaps) {
    r.unsupported = true, r.err = "film GPU: blur kernel too wide";
    return -1;
  }
  const hal::PipelineH ph = r.pl("film_f4h", {}), pv = r.pl("film_f4v", {});
  if (!ph || !pv) return -1;
  PostU u{};
  u.dim[0] = w;
  u.dim[1] = h;
  u.dim[2] = t.r;
  for (int i = 0; i <= t.r; ++i) u.taps[i] = t.w[std::size_t(i)];
  const H tmp = r.g.transient(hal::Format::RGBA16F, std::uint32_t(w), std::uint32_t(h));
  const H out = r.g.transient(hal::Format::RGBA16F, std::uint32_t(w), std::uint32_t(h));
  r.g.dispatch("film_f4h", ph, {GpuGraph::R(in), GpuGraph::W(tmp)}, r.gx((w + 3) / 4), r.gy(h), &u, sizeof u);
  r.g.dispatch("film_f4v", pv, {GpuGraph::R(tmp), GpuGraph::W(out)}, r.gx(w), r.gy((h + 3) / 4), &u, sizeof u);
  return out;
}

// Highlight boost on the exposure planes E (RGBA16F): film_boost.comp. Uses the dehaze statistics buffer (g[8..12]) and the reduction
// partials of the slot; nothing reads them between these three passes.
struct BoostU {
  std::int32_t s[4];
  float c[4];
};
H recordBoost(gpu::GpuRecorder& r, H E, int w, int h, const fd::SpatialPlan& pl) {
  if (!r.gBuf || !r.partBuf) return r.unsupported = true, r.err = "film GPU: no reduction buffers for the highlight boost", -1;
  const int groups = gpu::cdiv(w * h, r.rwg * 16);  // 16 samples per thread
  if (std::uint64_t(groups) * 4 > 256u * 1024u) return r.unsupported = true, r.err = "film GPU: frame too large for the boost reduction", -1;
  const H gH = r.g.externalBuf(r.gBuf), partH = r.g.externalBuf(r.partBuf);
  BoostU u{};
  u.s[0] = w;
  u.s[1] = h;
  u.s[2] = groups;
  u.c[0] = float(pl.boostM);
  u.c[1] = float(pl.boostA);
  u.c[2] = float(pl.boostP);
  const hal::PipelineH p0 = r.pl("film_bmax", {}), p1 = r.pl("film_bcon", {}), p2 = r.pl("film_bapp", {});
  if (!p0 || !p1 || !p2) return -1;
  r.g.dispatch("film_bmax", p0, {GpuGraph::R(E), GpuGraph::RW(partH)}, std::uint32_t(groups), 1, &u, sizeof u);
  r.g.dispatch("film_bcon", p1, {GpuGraph::RW(gH), GpuGraph::RW(partH)}, 1, 1, &u, sizeof u);
  const H out = r.g.transient(hal::Format::RGBA16F, std::uint32_t(w), std::uint32_t(h));
  r.g.dispatch("film_bapp", p2, {GpuGraph::R(E), GpuGraph::R(gH), GpuGraph::W(out)}, r.gx(w), r.gy(h), &u, sizeof u);
  return out;
}

// The boost curve on another plane of the same frame (the quarter-scale exposure), with the constants recordBoost made from the frame's maximum (still in the
// statistics buffer).
H applyBoost(gpu::GpuRecorder& r, H E, int w, int h, const fd::SpatialPlan& pl) {
  const H gH = r.g.externalBuf(r.gBuf);
  BoostU u{};
  u.s[0] = w;
  u.s[1] = h;
  u.c[0] = float(pl.boostM);
  u.c[1] = float(pl.boostA);
  u.c[2] = float(pl.boostP);
  const hal::PipelineH p2 = r.pl("film_bapp", {});
  if (!p2) return -1;
  const H out = r.g.transient(hal::Format::RGBA16F, std::uint32_t(w), std::uint32_t(h));
  r.g.dispatch("film_bapp", p2, {GpuGraph::R(E), GpuGraph::R(gH), GpuGraph::W(out)}, r.gx(w), r.gy(h), &u, sizeof u);
  return out;
}

}  // namespace

// float -> half bits (round to nearest even, saturating): the raw exposure table is stored as RGBA16F (values 0.05 .. 10, 11-bit mantissa)
std::uint16_t floatToHalfBits(float f) {
  std::uint32_t b;
  std::memcpy(&b, &f, 4);
  const std::uint32_t s = (b >> 16) & 0x8000u;
  b &= 0x7FFFFFFFu;
  if (b >= 0x477FF000u) return std::uint16_t(s | 0x7BFFu);
  if (b < 0x33000001u) return std::uint16_t(s);
  if (b < 0x38800000u) {
    const int sh = 126 - int(b >> 23);
    const std::uint32_t m = (b & 0x7FFFFFu) | 0x800000u;
    std::uint32_t r = m >> (sh + 1);
    const std::uint32_t rem = m & ((1u << (sh + 1)) - 1), half = 1u << sh;
    if (rem > half || (rem == half && (r & 1u))) ++r;
    return std::uint16_t(s | r);
  }
  std::uint32_t r = (b - 0x38000000u) >> 13;
  const std::uint32_t rem = b & 0x1FFFu;
  if (rem > 0x1000u || (rem == 0x1000u && (r & 1u))) ++r;
  return std::uint16_t(s | r);
}

bool uploadGpuTables(gpu::Core& core, const FilmTablesHandle& tb, GpuFilmTables& out, std::string& err) {
  hal::Device& dev = core.dev();
  const fd::FilmTables& raw = tb.raw->t;
  const fd::FilmTables& cur = tb.curves->t;
  const fd::FilmTables& pr = tb.print->t;
  out.rawN = raw.rawN;
  out.curveN = cur.curveN;
  out.lutN = pr.lutN;
  std::copy(raw.mIn, raw.mIn + 12, out.mIn);
  {  // the neutral axis of the film's log exposure for the scene range fit (dapple/film_fit.h)
    fd::KView v{};
    v.mIn = raw.mIn;
    v.rawN = raw.rawN;
    v.rawStride = raw.rawN + 2;
    v.raw = raw.raw.data();
    fd::fitNeutral(v, out.fitW, out.fitK);
  }
  std::copy(cur.gamma, cur.gamma + 4, out.gamma);
  out.curveX0 = cur.curveX0;
  out.curveInvDx = cur.curveInvDx;
  std::copy(cur.dirQ, cur.dirQ + 12, out.dirQ);
  std::copy(cur.dirQ0, cur.dirQ0 + 4, out.dirQ0);
  std::copy(pr.dmin, pr.dmin + 4, out.dmin);
  std::copy(pr.dscale, pr.dscale + 4, out.dscale);
  std::copy(pr.glareRgb, pr.glareRgb + 4, out.glareRgb);
  const std::uint64_t rawBytes = raw.raw.size() * 4, lutBytes = pr.lut.size() * 4, curveBytes = (cur.dn.size() + cur.d0.size()) * 4,
                      decBytes = pr.srgbDecode.size() * 4;
  const bool split = pr.split && !pr.lut1.empty() && !pr.lut3.empty() && !pr.paperCurve.empty() && pr.paperN > 1;
  const std::uint64_t l1Bytes = split ? pr.lut1.size() * 4 : 0, l3Bytes = split ? pr.lut3.size() * 4 : 0,
                      pcBytes = split ? pr.paperCurve.size() * 4 : 0;
  const std::uint32_t rp = std::uint32_t(raw.rawN + 2);
  if (dev.createImage({hal::Format::RGBA16F, rp, rp, 1}, &out.raw) != hal::Status::Ok ||
      dev.createImage({hal::Format::RGBA32F, std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN)}, &out.lut) != hal::Status::Ok ||
      dev.createBuffer({curveBytes, hal::MemKind::DeviceLocal, true}, &out.curves) != hal::Status::Ok ||
      dev.createBuffer({decBytes, hal::MemKind::DeviceLocal, true}, &out.decode) != hal::Status::Ok)
    return err = dev.lastError(), false;
  if (split) {
    if (dev.createImage({hal::Format::RGBA32F, std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN)}, &out.lut1) != hal::Status::Ok ||
        dev.createImage({hal::Format::RGBA32F, std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN)}, &out.lut3) != hal::Status::Ok ||
        dev.createBuffer({pcBytes, hal::MemKind::DeviceLocal, true}, &out.paper) != hal::Status::Ok)
      return err = dev.lastError(), false;
    out.split = true;
    out.paperN = pr.paperN;
    out.paperX0 = pr.paperX0;
    out.paperInvDx = pr.paperInvDx;
    std::copy(pr.dminS, pr.dminS + 4, out.dminS);
    std::copy(pr.dscaleS, pr.dscaleS + 4, out.dscaleS);
  }
  auto cl = dev.begin();
  if (!cl) return err = dev.lastError(), false;
  if (!core.ensureStaging(cl->slot(), rawBytes + lutBytes + curveBytes + decBytes + l1Bytes + l3Bytes + pcBytes + 1024, err)) return false;
  gpu::SlotRes& s = core.slot(cl->slot());
  auto* base = static_cast<std::uint8_t*>(s.staging.mapped);
  for (std::size_t i = 0; i < raw.raw.size(); ++i) reinterpret_cast<std::uint16_t*>(base)[i] = floatToHalfBits(raw.raw[i]);
  std::memcpy(base + rawBytes, pr.lut.data(), lutBytes);
  std::memcpy(base + rawBytes + lutBytes, cur.dn.data(), cur.dn.size() * 4);
  std::memcpy(base + rawBytes + lutBytes + cur.dn.size() * 4, cur.d0.data(), cur.d0.size() * 4);
  std::memcpy(base + rawBytes + lutBytes + curveBytes, pr.srgbDecode.data(), decBytes);
  GpuGraph g(dev, core.pool());
  g.copyBufferToImage(s.staging, g.external(out.raw), rp, rp, 1, 0);
  g.copyBufferToImage(s.staging, g.external(out.lut), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), rawBytes);
  g.copyBufferToBuffer(s.staging, g.externalBuf(out.curves), curveBytes, rawBytes + lutBytes);
  g.copyBufferToBuffer(s.staging, g.externalBuf(out.decode), decBytes, rawBytes + lutBytes + curveBytes);
  if (split) {
    // bufferOffset of a buffer-to-image copy must be a multiple of the texel size (16 B for RGBA32F). The sRGB decode table is 16388 B,
    // so the unaligned offsets shifted lut1 / lut3 by one float on Adreno Vulkan (red read as 0 in the enlarger diffusion path).
    const auto al = [](std::uint64_t v) { return (v + 255) & ~std::uint64_t(255); };
    const std::uint64_t o1 = al(rawBytes + lutBytes + curveBytes + decBytes), o3 = o1 + al(l1Bytes), op = o3 + al(l3Bytes);
    std::memcpy(base + o1, pr.lut1.data(), l1Bytes);
    std::memcpy(base + o3, pr.lut3.data(), l3Bytes);
    std::memcpy(base + op, pr.paperCurve.data(), pcBytes);
    g.copyBufferToImage(s.staging, g.external(out.lut1), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), o1);
    g.copyBufferToImage(s.staging, g.external(out.lut3), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), o3);
    g.copyBufferToBuffer(s.staging, g.externalBuf(out.paper), pcBytes, op);
  }
  if (gpu::runGraph(dev, g, *cl, nullptr, err) != hal::Status::Ok) return false;
  if (dev.waitAll() != hal::Status::Ok) return err = dev.lastError(), false;
  return true;
}

// Sub-data update of the print LUT of already uploaded tables (wave 8): only the print table changed (a table-moving drag lands a new coarse table), the
// raw / curve / decode resources and the LUT image stay, only its texels are replaced. Not for the split (enlarger diffusion) path or a different size.
bool updateGpuPrintLut(gpu::Core& core, const FilmTablesHandle& tb, GpuFilmTables& out, std::string& err) {
  const fd::FilmTables& pr = tb.print->t;
  if (out.split || pr.split || !out.lut.impl) return err = "print LUT update not applicable", false;
  hal::Device& dev = core.dev();
  if (out.lutN != pr.lutN) {  // the exact 33^3 table of the settled frame <-> the coarse 17^3 of a drag: only the LUT image is re-created
    core.retire(out.lut);
    out.lut = {};
    if (dev.createImage({hal::Format::RGBA32F, std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN)}, &out.lut) != hal::Status::Ok) return err = dev.lastError(), false;
    out.lutN = pr.lutN;
  }
  std::copy(pr.dmin, pr.dmin + 4, out.dmin);
  std::copy(pr.dscale, pr.dscale + 4, out.dscale);
  std::copy(pr.glareRgb, pr.glareRgb + 4, out.glareRgb);
  const std::uint64_t lutBytes = pr.lut.size() * 4;
  auto cl = dev.begin();
  if (!cl) return err = dev.lastError(), false;
  if (!core.ensureStaging(cl->slot(), lutBytes + 256, err)) return false;
  gpu::SlotRes& s = core.slot(cl->slot());
  std::memcpy(s.staging.mapped, pr.lut.data(), lutBytes);
  GpuGraph g(dev, core.pool());
  g.copyBufferToImage(s.staging, g.external(out.lut), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), 0);
  if (gpu::runGraph(dev, g, *cl, nullptr, err) != hal::Status::Ok) return false;
  if (dev.waitAll() != hal::Status::Ok) return err = dev.lastError(), false;
  return true;
}

bool startGpuPrintLutUpdate(gpu::Core& core, const FilmTablesHandle& tb, GpuFilmTables& out, std::string& err) {
  const fd::FilmTables& pr = tb.print->t;
  if (out.lutNextActive) return err = "a print LUT update is already pending", false;
  if (out.split || pr.split || !out.lut.impl) return err = "print LUT update not applicable", false;
  hal::Device& dev = core.dev();
  hal::ImageH img;
  if (dev.createImage({hal::Format::RGBA32F, std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN)}, &img) != hal::Status::Ok) return err = dev.lastError(), false;
  const std::uint64_t lutBytes = pr.lut.size() * 4;
  auto cl = dev.begin();
  if (!cl) {
    dev.destroy(img);
    return err = dev.lastError(), false;
  }
  if (!core.ensureStaging(cl->slot(), lutBytes + 256, err)) {
    dev.destroy(img);
    return false;
  }
  gpu::SlotRes& s = core.slot(cl->slot());
  std::memcpy(s.staging.mapped, pr.lut.data(), lutBytes);
  GpuGraph g(dev, core.pool());
  g.copyBufferToImage(s.staging, g.external(img), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), std::uint32_t(pr.lutN), 0);
  hal::FenceH f;
  if (gpu::runGraph(dev, g, *cl, &f, err) != hal::Status::Ok) {
    dev.destroy(img);
    return false;
  }
  out.lutNext = img;
  out.lutFence = f;
  out.lutNextActive = true;
  out.lutNextN = pr.lutN;
  std::copy(pr.dmin, pr.dmin + 4, out.dminNext);
  std::copy(pr.dscale, pr.dscale + 4, out.dscaleNext);
  std::copy(pr.glareRgb, pr.glareRgb + 4, out.glareRgbNext);
  out.printNext = tb.print;
  return true;
}

bool finishGpuPrintLutUpdate(gpu::Core& core, GpuFilmTables& out) {
  if (!out.lutNextActive) return false;
  hal::Device& dev = core.dev();
  if (!dev.poll(out.lutFence)) return false;  // the copy is still running: the frame keeps the old table
  core.retire(out.lut);  // a frame into the presenter's image is not waited for: destroyed once the work submitted before has completed
  out.lut = out.lutNext;
  out.lutNext = {};
  out.lutN = out.lutNextN;
  std::copy(out.dminNext, out.dminNext + 4, out.dmin);
  std::copy(out.dscaleNext, out.dscaleNext + 4, out.dscale);
  std::copy(out.glareRgbNext, out.glareRgbNext + 4, out.glareRgb);
  out.lutNextActive = false;
  return true;
}

void releaseGpuTables(gpu::Core& core, GpuFilmTables& t) {
  // frames in flight may still read them: destroyed once the work submitted before has completed (Core::retire)
  if (t.lutNextActive) core.retire(t.lutNext);
  core.retire(t.raw);
  core.retire(t.lut);
  core.retire(t.curves);
  core.retire(t.decode);
  core.retire(t.lut1);
  core.retire(t.lut3);
  core.retire(t.paper);
  t = GpuFilmTables{};
}

bool uploadGpuPlan(gpu::Core& core, const FilmResolved& res, GpuFilmPlanRes& out, std::string& err) {
  out = GpuFilmPlanRes{};
  const auto pd = planOf(res);
  const fd::GrainPlan& gp = pd->plan.grain;
  if (!gp.active) return true;
  hal::Device& dev = core.dev();
  const int N = gp.ch[0].tableN;
  const std::size_t per = std::size_t(N + 2) * 4;
  const std::size_t normFloats = std::size_t(fd::kNormalQuantileCells) + 2;  // the quantile table of film_grain.comp follows the per-channel tables
  const std::uint64_t bytes = (per * 2 * 3 + normFloats) * 4;
  if (dev.createBuffer({bytes, hal::MemKind::DeviceLocal, true}, &out.grainTab) != hal::Status::Ok) return err = dev.lastError(), false;
  auto cl = dev.begin();
  if (!cl || !core.ensureStaging(cl->slot(), bytes, err)) return false;
  auto* dst = static_cast<float*>(core.slot(cl->slot()).staging.mapped);
  for (int c = 0; c < 3; ++c) {
    std::memcpy(dst + std::size_t(c) * 2 * per, gp.ch[c].inv.data(), per * 4);
    std::memcpy(dst + std::size_t(c) * 2 * per + per, gp.ch[c].merged.data(), per * 4);
  }
  std::memcpy(dst + 6 * per, fd::normalQuantileTable(), normFloats * 4);
  GpuGraph g(dev, core.pool());
  g.copyBufferToBuffer(core.slot(cl->slot()).staging, g.externalBuf(out.grainTab), bytes, 0);
  if (gpu::runGraph(dev, g, *cl, nullptr, err) != hal::Status::Ok) return false;
  if (dev.waitAll() != hal::Status::Ok) return err = dev.lastError(), false;
  out.grainTableN = N;
  return true;
}

void releaseGpuPlan(gpu::Core& core, GpuFilmPlanRes& t) {
  core.retire(t.grainTab);
  t = GpuFilmPlanRes{};
}

bool filmGpuSupported(const FilmResolved& res, std::string& why) {
  const auto pd = planOf(res);
  if (!pd->error.empty()) return why = "film GPU: unsupported effect", false;
  // every blur of the grain / scan chain runs from the tap table of its pass
  int rmax = std::max({pd->scan.r, pd->unsharp.r, pd->grain.r, pd->glare.r});
  int dmax = pd->micro.r;
  for (int ch = 0; ch < 3; ++ch)
    for (int l = 0; l < 3; ++l) dmax = std::max(dmax, pd->dye[ch][l].r);
  if (rmax > kMaxTaps || dmax > kDyeTaps) return why = "film GPU: blur kernel too wide", false;
  return true;
}

// The enlarger diffusion filter blurs the whole frame between the grain and the print step: no window decomposition.
bool filmWindowable(const FilmResolved& res) { return !planOf(res)->split; }

int filmWindowHalo(const FilmResolved& res) {
  const auto pd = planOf(res);
  if (!pd->error.empty() || !pd->plan.any()) return 0;
  int h = 0;
  if (pd->scanStage) h += pd->Hs;
  if (pd->plan.grain.active) h += pd->Hg + pd->Hd;
  return h;
}

namespace {

// Everything one film pass needs from the resolved film and its device tables.
struct FilmCtx {
  gpu::GpuRecorder& r;
  const GpuFilmTables& tb;
  std::shared_ptr<const FilmPlanData> pd;
  PointU u0;
  H rawH, lutH, curH;
  // the enlarger diffusion path's second LUT pair: paper exposure LUT (MODE 6) and paper density -> display LUT with the paper curves (MODE 7)
  H lut1H = -1, lut3H = -1, paperH = -1;
  FilmCtx(gpu::GpuRecorder& rec, const FilmResolved& res, const GpuFilmTables& t)
      : r(rec), tb(t), pd(planOf(res)), u0(pointUniforms(res, t, 0, 0)), rawH(rec.g.external(t.raw)), lutH(rec.g.external(t.lut)),
        curH(rec.g.externalBuf(t.curves)) {
    if (t.split) {
      lut1H = rec.g.external(t.lut1);
      lut3H = rec.g.external(t.lut3);
      paperH = rec.g.externalBuf(t.paper);
    }
  }
  // uniforms of MODE 7: the paper curve takes the place of the film density curve (pxCurves), the paper density grid that of the print grid
  PointU paperU(PointU u) const {
    for (int i = 0; i < 4; ++i) {
      u.dmin[i] = tb.dminS[i];
      u.dscale[i] = tb.dscaleS[i];
    }
    u.gam[0] = u.gam[1] = u.gam[2] = 1.f;
    u.gam[3] = tb.paperX0;
    u.dim[3] = tb.paperN;
    u.misc[0] = tb.paperInvDx;
    return u;
  }
  // one film_point pass producing an ow x oh RGBA16F image; `org` = origin of the window in the (frame sized) inputs
  H fit = -1;  // the film input's fit plane (film_src), read by the exposure passes (modes 0 / 3)
  // `down` (mode 0 only): also write the 2 x 2 box average (the first level of the mixtures' pyramid, film_mix3.comp film_d3) to a new plane
  H point(int mode, bool hasQ, H in, H aux, int ow, int oh, int offset = 0, const float* dsub = nullptr, int srcW = 0, int srcH = 0, int orgX = 0,
          int orgY = 0, H* down = nullptr) {
    const bool wantDown = down && mode == 0;
    const hal::PipelineH p = r.pl("film_point", {{0, mode}, {1, hasQ ? 1 : 0}, {4, wantDown ? 1 : 0}});
    if (!p) return -1;
    PointU u = mode == 7 ? paperU(u0) : u0;
    u.dim[0] = ow;
    u.dim[1] = oh;
    u.lutN[1] = u.lutN[2] = offset;
    u.src[0] = srcW;
    u.src[1] = srcH;
    u.org[0] = orgX;
    u.org[1] = orgY;
    if (dsub)
      for (int c = 0; c < 3; ++c) u.dsub[c] = dsub[c];
    const H out = r.g.transient(hal::Format::RGBA16F, std::uint32_t(ow), std::uint32_t(oh));
    const H lutUse = mode == 6 ? lut1H : mode == 7 ? lut3H : lutH, curUse = mode == 7 ? paperH : curH;
    const H fitUse = (mode == 0 || mode == 3) && fit >= 0 ? fit : r.dummy(hal::Format::R32F);
    const H dn = r.g.transient(hal::Format::RGBA16F, std::uint32_t(wantDown ? (ow + 1) / 2 : 1), std::uint32_t(wantDown ? (oh + 1) / 2 : 1));
    if (wantDown) *down = dn;
    r.g.dispatch("film_point", p, {GpuGraph::R(in), GpuGraph::R(aux), GpuGraph::R(lutUse), GpuGraph::R(curUse), GpuGraph::W(out), GpuGraph::R(fitUse), GpuGraph::W(dn)}, r.gx(ow), r.gy(oh), &u,
                 sizeof u);
    return out;
  }
};

// One pass of film_dye.comp MODE 0: per-channel FIR along an axis with the blur margin trimmed (no boundary handling). The taps of the
// three channels go through the tap table of the slot (like the mixtures); false when it is full.
bool dyePass(gpu::GpuRecorder& r, H in, int ow, int oh, bool horizontal, int trim, const Taps* taps[3], int op, H acc, H& out) {
  const hal::PipelineH p = r.pl("film_dfir", {});
  if (!p) return false;
  int rmax = 0;
  for (int c = 0; c < 3; ++c) rmax = std::max(rmax, taps[c]->r);
  const int stride = rmax / 4 + 1;
  if (!r.taps.mapped || std::uint64_t(r.tapNext + 3 * stride) * 16 > r.taps.bytes) return r.unsupported = true, r.err = "film GPU: tap table buffer full", false;
  DyeU u{};
  u.dim[0] = ow;
  u.dim[1] = oh;
  u.dim[2] = op;
  u.tr[0] = horizontal ? trim : 0;
  u.tr[1] = horizontal ? 0 : trim;
  u.tr[2] = horizontal ? 1 : 0;
  u.tr[3] = horizontal ? 0 : 1;
  u.tp[0] = std::int32_t(r.tapNext);
  u.tp[1] = stride;
  float* tab = static_cast<float*>(r.taps.mapped) + std::size_t(r.tapNext) * 4;
  std::memset(tab, 0, std::size_t(3 * stride) * 16);
  r.tapNext += std::uint32_t(3 * stride);
  for (int c = 0; c < 3; ++c) {
    const Taps& t = *taps[c];
    u.rad[c] = t.r;
    for (int i = 0; i <= t.r; ++i) tab[std::size_t(c) * stride * 4 + i] = t.w[std::size_t(i)];
  }
  out = r.g.transient(hal::Format::RGBA16F, std::uint32_t(ow), std::uint32_t(oh));
  r.g.dispatch("film_dfir", p,
               {GpuGraph::R(in), GpuGraph::R(acc >= 0 ? acc : r.dummy(hal::Format::RGBA16F)), GpuGraph::W(out), GpuGraph::R(r.g.externalBuf(r.taps))},
               r.gx(ow), r.gy(oh), &u, sizeof u);
  return true;
}

// The vertical dye-cloud blur of all sub-layers and their sum in one pass (film_dye.comp MODE 2): Ts[l] = layer l after its horizontal blur.
bool dyePass3(gpu::GpuRecorder& r, const H* Ts, int nl, int ow, int oh, int trim, const Taps* const (*taps)[3], H& out) {
  const hal::PipelineH p = r.pl("film_dfir3", {});
  if (!p) return false;
  int rmax = 0;
  for (int l = 0; l < nl; ++l)
    for (int c = 0; c < 3; ++c) rmax = std::max(rmax, taps[l][c]->r);
  const int stride = rmax / 4 + 1;
  if (!r.taps.mapped || std::uint64_t(r.tapNext + 9 * stride) * 16 > r.taps.bytes) return r.unsupported = true, r.err = "film GPU: tap table buffer full", false;
  DyeU u{};
  u.dim[0] = ow;
  u.dim[1] = oh;
  u.dim[2] = nl;
  u.tr[1] = trim;
  u.tr[3] = 1;
  u.tp[0] = std::int32_t(r.tapNext);
  u.tp[1] = stride;
  float* tab = static_cast<float*>(r.taps.mapped) + std::size_t(r.tapNext) * 4;
  std::memset(tab, 0, std::size_t(9 * stride) * 16);
  r.tapNext += std::uint32_t(9 * stride);
  for (int l = 0; l < nl; ++l)
    for (int c = 0; c < 3; ++c) {
      const Taps& t = *taps[l][c];
      (l == 0 ? u.rad : l == 1 ? u.rad1 : u.rad2)[c] = t.r;
      for (int i = 0; i <= t.r; ++i) tab[std::size_t(l * 3 + c) * stride * 4 + i] = t.w[std::size_t(i)];
    }
  out = r.g.transient(hal::Format::RGBA16F, std::uint32_t(ow), std::uint32_t(oh));
  const H d = r.dummy(hal::Format::RGBA16F);
  r.g.dispatch("film_dfir3", p, {GpuGraph::R(Ts[0]), GpuGraph::R(nl > 1 ? Ts[1] : d), GpuGraph::R(nl > 2 ? Ts[2] : d), GpuGraph::W(out), GpuGraph::R(r.g.externalBuf(r.taps))},
               r.gx(ow), r.gy(oh), &u, sizeof u);
  return true;
}

}  // namespace

namespace {
// Interactive tier, GPU only (the CPU nodes stay bit-identical to the FilmSimulator oracle; the difference is far inside the parity budget): (camera diffusion / lens blur, scatter +
// halation) carry a handful of Gaussians with a combined weight of 1-2 % and nearby widths (sigma 1.5-4 px at preview scale). Each one costs a
// horizontal and a vertical pass, and a group of five or more components costs a second chunk of passes. Variance-matched merging of
// neighbours in sigma (total group weight <= 2 %, widest / narrowest <= 3) is invisible at preview scale (measured, pipeline-architecture.md 24)
// and saves 2-4 full-frame passes. The final tier is never touched. DAPPLE_FILM_MERGE=0 turns it off.
std::atomic<int> g_mergeOverride{-1};
bool mergeEnabled() {
  const int o = g_mergeOverride.load();
  if (o >= 0) return o != 0;
  static const bool on = [] { const char* e = std::getenv("DAPPLE_FILM_MERGE"); return !(e && e[0] == '0'); }();
  return on;
}
// Combined-weight limit of a merged group of small components (DAPPLE_FILM_MERGE_W overrides, for the exactness sweep in dapple_film_gpu_tests merge)
double mergeWeightLimit() {
  static const double w = [] { const char* e = std::getenv("DAPPLE_FILM_MERGE_W"); return e && e[0] ? std::atof(e) : 0.02; }();
  return w;
}
void mergeSmallComps(fd::Mixture& m) {
  const double wLimit = mergeWeightLimit();
  if (m.comps.size() < 3) return;
  std::vector<fd::GaussComp> v = m.comps;
  std::sort(v.begin(), v.end(), [](const fd::GaussComp& a, const fd::GaussComp& b) { return a.sigma < b.sigma; });
  std::vector<fd::GaussComp> out;
  std::size_t i = 0;
  while (i < v.size()) {
    double wsum = v[i].w, vsum = v[i].w * v[i].sigma * v[i].sigma;
    std::size_t j = i + 1;
    if (v[i].w <= wLimit)
      while (j < v.size() && wsum + v[j].w <= wLimit && v[j].sigma <= 3.0 * v[i].sigma) {
        wsum += v[j].w;
        vsum += v[j].w * v[j].sigma * v[j].sigma;
        ++j;
      }
    if (j == i + 1 || wsum <= 0) {
      for (std::size_t k = i; k < j; ++k) out.push_back(v[k]);
    } else {
      out.push_back({std::sqrt(vsum / wsum), wsum});
    }
    i = j;
  }
  m.comps = std::move(out);
}
}  // namespace

void setFilmMergeForTest(int mode) { g_mergeOverride = mode; }
void setFilmV3Override(int direct) { g_v3Override = direct; }
void setFilmV3Verdict(int direct) { g_v3Verdict = direct; }
static std::atomic<float> g_interactiveMsPerMpx{0.f};
void setFilmInteractiveMsPerMpx(float v) { g_interactiveMsPerMpx = v; }
float filmInteractiveMsPerMpx() { return g_interactiveMsPerMpx.load(); }

// ---- the mixtures of a film frame: plans, reach, windows ----------------------------------------------------------------------------------
namespace {
bool filmFastLow(const FilmResolved& res) {
  static const bool fl = [] { const char* e = std::getenv("DAPPLE_FILM_FASTLOW"); return !(e && e[0] == '0'); }();
  return fl && res.quality == 1;
}
// The camera diffusion (pre), the halation / scatter (halo) and the DIR inhibitor mixtures of a w x h frame, as the passes run them.
struct MixPlans {
  Mix3::Plan pre, halo, dir;
  bool hasPre = false, hasHalo = false, hasDir = false;
};
MixPlans mixPlansOf(const FilmResolved& res, const FilmPlanData& pd, int w, int h) {
  const fd::SpatialPlan& pl = pd.plan;
  fd::Mixture preM[3] = {pl.pre[0], pl.pre[1], pl.pre[2]}, haloM[3] = {pl.halo[0], pl.halo[1], pl.halo[2]};
  if (res.quality == 1 && mergeEnabled())
    for (int c = 0; c < 3; ++c) {
      if (pl.preMix) mergeSmallComps(preM[c]);
      if (pl.haloMix) mergeSmallComps(haloM[c]);
    }
  const bool fl = filmFastLow(res);
  MixPlans mp;
  mp.hasPre = pl.preMix;
  mp.hasHalo = pl.haloMix;
  mp.hasDir = pl.dirDiffuse;
  if (mp.hasPre) mp.pre = Mix3::plan(w, h, preM, false, fl);
  if (mp.hasHalo) mp.halo = Mix3::plan(w, h, haloM, false, fl);
  if (mp.hasDir) mp.dir = Mix3::plan(w, h, pl.dir, pd.dirHalf, fl);
  return mp;
}
// A window of the frame grown by `grow`, aligned outwards to multiples of 4 (the box phases and the Catmull-Rom parities of the pyramid are the picture's),
// clipped to the frame.
FilmWin alignedWindow(const FilmWin& w, int grow, int fw, int fh) {
  FilmWin o;
  o.x0 = std::max(0, (w.x0 - grow) & ~3);
  o.y0 = std::max(0, (w.y0 - grow) & ~3);
  const int x1 = std::min(fw, (w.x0 + w.w + grow + 3) & ~3), y1 = std::min(fh, (w.y0 + w.h + grow + 3) & ~3);
  o.w = x1 - o.x0;
  o.h = y1 - o.y0;
  return o;
}
bool coversFrame(const FilmWin& w, int fw, int fh) { return w.x0 == 0 && w.y0 == 0 && w.w == fw && w.h == fh; }
// One mixture over the window `ow` of the input `in` (the window's size): the whole frame builds its levels itself, a window reads the low plane `L2`.
H mixOver(Mix3& m, const Mix3::Plan& pn, H in, const FilmWin& ow, int fw, int fh, H L2, H p1Given = -1) {  // p1Given: the 2 x 2 box of `in` when the producer already wrote it
  if (pn.maxLevel == 0) return m.combineWindow(pn, in, -1, ow.w, ow.h, -1, 0, 0, ow.x0, ow.y0);
  const H p1 = p1Given >= 0 && !pn.half ? p1Given : m.level1(in, ow.w, ow.h, pn.half);
  int l2w, l2h;
  Mix3::levelSize(fw, fh, 2, l2w, l2h);
  return m.combineWindow(pn, in, p1, ow.w, ow.h, pn.maxLevel >= 2 ? L2 : H(-1), l2w, l2h, ow.x0, ow.y0);
}
}  // namespace

void filmLowSize(int w, int h, int& lw, int& lh) { Mix3::levelSize(w, h, 2, lw, lh); }

int filmMixHalo(const FilmResolved& res, int which) {
  const auto pd = planOf(res);
  if (!pd->error.empty() || !pd->plan.any()) return 0;
  const MixPlans mp = mixPlansOf(res, *pd, 1 << 16, 1 << 16);  // the reach does not depend on the size (only 1/2^k of a picture < 2 px has fewer levels)
  int h = 0;
  if (which != 1) h += (mp.hasPre ? Mix3::planReach(mp.pre) : 0) + (mp.hasHalo ? Mix3::planReach(mp.halo) : 0);
  if (which != 0) h += mp.hasDir ? Mix3::planReach(mp.dir) : 0;
  return h;
}

namespace {
bool filmPreflight(gpu::GpuRecorder& r, const FilmResolved& res, const GpuFilmTables& tb, const FilmPlanData& pd) {
  if (!pd.error.empty()) {
    r.unsupported = true, r.err = "film GPU: unsupported effect";
    return false;
  }
  if (pd.split && !tb.split) {
    r.unsupported = true, r.err = "film GPU: the enlarger diffusion tables are not uploaded";
    return false;
  }
  (void)res;
  return true;
}
// The DIR inhibitor mixture's input from E2 over a window (point pass of the half-resolution box, or of the full resolution).
H dirInput(FilmCtx& c, const FilmPlanData& pd, H E2, const FilmWin& ow) {
  if (pd.dirHalf) return c.point(4, false, E2, c.rawH, (ow.w + 1) / 2, (ow.h + 1) / 2, 0, nullptr, ow.w, ow.h);
  return c.point(5, false, E2, c.rawH, ow.w, ow.h);
}
}  // namespace

namespace {
bool filmLowPlanImpl(const FilmResolved& res, int w, int h, FilmLowPlan& out, bool allowBoost) {
  out = FilmLowPlan{};
  const auto pd = planOf(res);
  if (!pd->error.empty()) return false;
  const fd::SpatialPlan& pl = pd->plan;
  if (!pl.any()) return true;
  out.any = true;
  if (pl.boost && !allowBoost) return false;  // the maximum of the frame is a whole-frame reduction: no window form
  const MixPlans mp = mixPlansOf(res, *pd, w, h);
  out.need[0] = mp.hasPre && mp.pre.maxLevel >= 2;
  out.need[1] = mp.hasHalo && mp.halo.maxLevel >= 2;
  out.need[2] = mp.hasDir && mp.dir.maxLevel >= 2;
  filmLowSize(w, h, out.l2w, out.l2h);
  return true;
}
}  // namespace
bool filmLowPlan(const FilmResolved& res, int w, int h, FilmLowPlan& out) { return filmLowPlanImpl(res, w, h, out, false); }

// The three low planes (level-2 accumulators of the camera, halation and DIR mixtures) from the film input at a quarter of the picture's scale (section 59):
// E_q = the exposure point pass on it; L2_pre = buildLow(E_q); the halation mixture's input is the camera mixture's output at level 2 (quarterApply),
// the DIR input the DIR point pass on the halation mixture's output at that scale. 1/16 of the pixels in every step.
bool recordFilmLowQuarter(gpu::GpuRecorder& r, const FilmResolved& res, const GpuFilmTables& tb, const FilmSrc& qs, int w, int h, FilmPre& out, bool boosted) {
  const auto pd = planOf(res);
  if (!filmPreflight(r, res, tb, *pd)) return false;
  FilmLowPlan lp;
  if (!filmLowPlanImpl(res, w, h, lp, boosted)) {
    r.unsupported = true, r.err = "film GPU: highlight boost needs the whole frame";
    return false;
  }
  out.any = lp.any;
  if (!lp.any || !(lp.need[0] || lp.need[1] || lp.need[2])) return true;
  if (qs.img < 0) return r.err = "film GPU: no quarter-scale film input", false;
  FilmCtx c(r, res, tb);
  Mix3 m{r};
  m.fastLow = filmFastLow(res);
  const MixPlans mp = mixPlansOf(res, *pd, w, h);
  c.fit = qs.fit;
  H E = c.point(0, false, qs.img, c.rawH, lp.l2w, lp.l2h, 0, nullptr, 0, 0, qs.ox, qs.oy);
  if (E < 0) return false;
  if (pd->plan.boost) {  // the frame's highlight boost (its constants come from the full-resolution exposure, recorded before this)
    E = applyBoost(r, E, lp.l2w, lp.l2h, pd->plan);
    if (E < 0) return false;
  }
  if (lp.need[0]) out.lowPre = m.buildLow(mp.pre, E, w, h);
  if (lp.need[1] || lp.need[2]) {
    if (mp.hasPre) E = m.quarterApply(mp.pre, E, lp.l2w, lp.l2h, lp.need[0] ? out.lowPre : H(-1));
    if (lp.need[1]) out.lowHalo = m.buildLow(mp.halo, E, w, h);
  }
  if (lp.need[2]) {
    if (mp.hasHalo) E = m.quarterApply(mp.halo, E, lp.l2w, lp.l2h, lp.need[1] ? out.lowHalo : H(-1));
    const H q = c.point(5, false, E, c.rawH, lp.l2w, lp.l2h);
    if (q < 0) return false;
    out.lowDir = m.buildLow(mp.dir, q, w, h);
  }
  return m.ok && (!lp.need[0] || out.lowPre >= 0) && (!lp.need[1] || out.lowHalo >= 0) && (!lp.need[2] || out.lowDir >= 0);
}

bool filmEndsClamped(const FilmResolved& res) {
  if (!res.clampOut) return false;
  const auto pd = planOf(res);
  if (!pd->error.empty() || !pd->plan.any()) return false;
  const fd::SpatialPlan& pl = pd->plan;
  const bool fuseDev = !pl.grain.active && !pd->split;
  const bool us = !pd->unsharp.w.empty() && pl.unsharpAmount > 0 && pl.unsharpSigma > 0 && pd->unsharp.r > 0;
  return fuseDev && pd->scanStage && pd->scan.r <= 0 && !us;  // = encodeHere of recordFilmWindow
}

FilmImg recordFilmWindow(gpu::GpuRecorder& r, const FilmResolved& res, const GpuFilmTables& tb, const GpuFilmPlanRes& pres, const FilmPre& pre, const FilmSrcFn& srcFn,
                         int fw, int fh, const FilmWin& win) {
  const FilmImg none{};
  const auto pd = planOf(res);
  if (!filmPreflight(r, res, tb, *pd)) return none;
  const fd::SpatialPlan& pl = pd->plan;
  const PointU u0 = pointUniforms(res, tb, win.w, win.h);
  FilmCtx c(r, res, tb);
  const int w = win.w, h = win.h, x0 = win.x0, y0 = win.y0;
  if (!pl.any()) {  // the fused point chain over the window
    const FilmSrc s = srcFn(win);
    if (s.img < 0) return none;
    c.fit = s.fit;
    const H o = c.point(3, false, s.img, c.rawH, w, h, 0, nullptr, 0, 0, s.ox, s.oy);
    return o >= 0 ? FilmImg{o, x0, y0} : none;
  }
  // ---- exposure and the mixtures, recomputed over the window grown by their reach (aligned): E -> pre -> halo -> E2, and the DIR field Q ----
  H E2 = -1, Q = -1;
  H lowPre = -1, lowHalo = -1, lowDir = -1;
  int ex = 0, ey = 0;  // origin of the window in the E2 / Q images
  {
    const MixPlans mp = mixPlansOf(res, *pd, fw, fh);
    const FilmWin ow = alignedWindow(win, filmMixHalo(res), fw, fh);
    const bool whole = coversFrame(ow, fw, fh);
    if (pl.boost && !whole) {
      r.unsupported = true, r.err = "film GPU: highlight boost needs the whole frame";
      return none;
    }
    lowPre = pre.lowPre, lowHalo = pre.lowHalo, lowDir = pre.lowDir;
    const bool needPre = mp.hasPre && mp.pre.maxLevel >= 2, needHalo = mp.hasHalo && mp.halo.maxLevel >= 2, needDir = mp.hasDir && mp.dir.maxLevel >= 2;
    const bool needLow = (needPre && lowPre < 0) || (needHalo && lowHalo < 0) || (needDir && lowDir < 0);
    if (needLow && !pre.quarter) {
      r.err = "film GPU: a film window needs the low planes of the picture";
      return none;
    }
    const FilmSrc s = srcFn(ow);
    if (s.img < 0) return none;
    c.fit = s.fit;
    // the exposure pass also writes the first pyramid level of the camera mixture (one full-resolution re-read less) when nothing changes E in between
    H Ed = -1;
    const Mix3::Plan* firstMix = mp.hasPre ? &mp.pre : mp.hasHalo ? &mp.halo : nullptr;  // the mixture that reads E
    const bool wantDown = firstMix && firstMix->maxLevel >= 1 && !firstMix->half && !pl.boost;
    H E = c.point(0, false, s.img, c.rawH, ow.w, ow.h, 0, nullptr, 0, 0, s.ox, s.oy, wantDown ? &Ed : nullptr);
    if (E < 0) return none;
    if (pl.boost) {  // highlight boost: the maximum of the frame (reduction), the constants, then the curve; all on the device
      E = recordBoost(r, E, ow.w, ow.h, pl);
      if (E < 0) return none;
    }
    if (needLow) {  // the low planes of the picture were not built before (a frame that is one window, interactive frames, whole-frame exports): from the quarter-scale input
      FilmPre made;
      if (!recordFilmLowQuarter(r, res, tb, pre.quarter(), fw, fh, made, pl.boost)) return none;
      lowPre = made.lowPre, lowHalo = made.lowHalo, lowDir = made.lowDir;
    }
    Mix3 mix3{r};  // three channels at once
    mix3.fastLow = filmFastLow(res);
    E2 = E;
    if (mp.hasPre) E2 = mixOver(mix3, mp.pre, E2, ow, fw, fh, lowPre, Ed);
    Ed = mp.hasPre ? -1 : Ed;  // consumed by the pre mixture, if there is one
    if (mp.hasHalo) E2 = mixOver(mix3, mp.halo, E2, ow, fw, fh, lowHalo, Ed);
    if (mp.hasDir) {
      const H qi = dirInput(c, *pd, E2, ow);
      if (qi < 0) return none;
      Q = mixOver(mix3, mp.dir, qi, ow, fw, fh, lowDir);
    }
    if (!mix3.ok || E2 < 0) return none;
    ex = x0 - ow.x0;
    ey = y0 - ow.y0;
  }
  Mix mix{r};  // single plane mixtures (glare field)
  const bool hasQ = Q >= 0;
  // Without grain (and without the enlarger diffusion detour) nothing sits between the develop and the print step: they run as one pass
  // (film_point / film_pd MODE 8), which saves a full-frame RGBA16F write and read. The grain drag and the final tier keep the two passes.
  const bool fuseDev = !pd->plan.grain.active && !pd->split;
  H D = -1;
  if (!fuseDev) {
    D = c.point(1, hasQ, E2, hasQ ? Q : c.rawH, w, h, 0, nullptr, 0, 0, ex, ey);
    if (D < 0) return none;
  }

  // ---- grain: sampled on the window grown by the blur margins (hash on absolute coordinates), blurred, minimum density removed -----------
  int off = 0;
  float dsub[4] = {0, 0, 0, 0};
  if (pl.grain.active) {
    const fd::GrainPlan& gp = pl.grain;
    if (!pres.grainTab) {
      r.unsupported = true, r.err = "film GPU: grain tables not available";
      return none;
    }
    const int Hg = pd->grain.r, layers = gp.ch[0].layers;
    int dyeR = 0;
    unsigned mask = 0;  // channels whose sub-layers are blurred separately (a dye-cloud blur of any layer)
    for (int ch = 0; ch < 3; ++ch)
      for (int l = 0; l < gp.ch[ch].layers; ++l)
        if (pd->dye[ch][l].r > 0) {
          mask |= 1u << ch;
          dyeR = std::max(dyeR, pd->dye[ch][l].r);
        }
    if (std::max(dyeR, pd->micro.r) > kDyeTaps || Hg > kMaxTaps) {
      r.unsupported = true, r.err = "film GPU: blur kernel too wide";
      return none;
    }
    GrainU gb{};
    gb.dim[2] = w;
    gb.dim[3] = h;
    gb.org[2] = layers;
    gb.org[3] = pres.grainTableN;
    for (int ch = 0; ch < 3; ++ch) {
      const fd::GrainChannelPlan& gc = gp.ch[ch];
      gb.stream[ch] = pd->streamGrain[ch];
      for (int l = 0; l < 3; ++l) {
        gb.pa[ch][l] = gc.dminL[l];
        gb.pb[ch][l] = gc.invDmaxL[l];
        gb.pc[ch][l] = gc.nL[l];
        gb.pd[ch][l] = gc.scaleL[l];
      }
      gb.pa[ch][3] = gc.invScale;
      gb.pb[ch][3] = gc.u;
      gb.pc[ch][3] = gc.lambdaSwitch;
      dsub[ch] = gc.dminCh;
    }
    const hal::PipelineH pg = r.pl("film_grain", {});
    if (!pg) return none;
    const H tabH = r.g.externalBuf(pres.grainTab);
    auto sample = [&](int ring, int layer) -> H {  // the grain of one sub-layer (or of their sum) over the window grown by `ring`
      GrainU gu = gb;
      const int gw = w + 2 * ring, gh = h + 2 * ring;
      gu.dim[0] = gw;
      gu.dim[1] = gh;
      gu.org[0] = x0 - ring;
      gu.org[1] = y0 - ring;
      packGrainWindow(gu, layer, mask, fw, fh, x0, y0);
      const H G = r.g.transient(hal::Format::RGBA16F, std::uint32_t(gw), std::uint32_t(gh));
      r.g.dispatch("film_grain", pg, {GpuGraph::R(D), GpuGraph::R(tabH), GpuGraph::W(G)}, r.gx(gw), r.gy(gh), &gu, sizeof gu);
      return G;
    };
    const int gw0 = w + 2 * Hg, gh0 = h + 2 * Hg;  // the extent the grain blur needs
    H S;                                           // grain of the extent, before the grain blur
    if (mask == 0) {
      S = sample(Hg, -1);
    } else {
      // dye-cloud blur: each sub-layer is blurred on its own (per channel and layer kernel), then they are summed
      Taps unit;
      unit.set(0);
      const int ringL = Hg + dyeR;
      S = -1;
      H Gm[3] = {-1, -1, -1};
      if (layers == 3) {  // the three sub-layers of the grain in one pass (film_grain.comp MULTI)
        const hal::PipelineH pg3 = r.pl("film_grain3", {});
        if (!pg3) return none;
        GrainU gu = gb;
        const int gw = w + 2 * ringL, gh = h + 2 * ringL;
        gu.dim[0] = gw;
        gu.dim[1] = gh;
        gu.org[0] = x0 - ringL;
        gu.org[1] = y0 - ringL;
        packGrainWindow(gu, 0, mask, fw, fh, x0, y0);
        for (int i = 0; i < 3; ++i) Gm[i] = r.g.transient(hal::Format::RGBA16F, std::uint32_t(gw), std::uint32_t(gh));
        r.g.dispatch("film_grain3", pg3, {GpuGraph::R(D), GpuGraph::R(tabH), GpuGraph::W(Gm[0]), GpuGraph::W(Gm[1]), GpuGraph::W(Gm[2])}, r.gx(gw), r.gy(gh), &gu,
                     sizeof gu);
      }
      H Ts[3] = {-1, -1, -1};
      const Taps* tps[3][3];
      for (int l = 0; l < layers; ++l) {
        const H Gl = layers == 3 ? Gm[l] : sample(ringL, l);
        for (int ch = 0; ch < 3; ++ch) tps[l][ch] = ((mask >> ch) & 1u) && l < gp.ch[ch].layers ? &pd->dye[ch][l] : &unit;
        const Taps* tp[3] = {tps[l][0], tps[l][1], tps[l][2]};
        if (!dyePass(r, Gl, gw0, h + 2 * ringL, true, dyeR, tp, 0, -1, Ts[l])) return none;
      }
      if (!dyePass3(r, Ts, layers, gw0, gh0, dyeR, tps, S)) return none;  // the vertical blurs and the sum of the sub-layers in one pass
    }
    if (gp.microActive) {
      // multiplicative clumping: a log-normal hash field (blurred) multiplies the density of the grain
      const float sg2 = float(std::log(1.0 + gp.microStd * gp.microStd));
      const int Hm = pd->micro.r, ringM = Hg + Hm;
      const hal::PipelineH pm = r.pl("film_mnoise", {});
      if (!pm) return none;
      DyeU nu{};
      const int nw = w + 2 * ringM, nh = h + 2 * ringM;
      nu.dim[0] = nw;
      nu.dim[1] = nh;
      nu.rad[0] = x0 - ringM;
      nu.rad[1] = y0 - ringM;
      nu.ln[0] = -0.5f * sg2;
      nu.ln[1] = std::sqrt(sg2);
      for (int ch = 0; ch < 3; ++ch) nu.stream[ch] = pd->streamMicro[ch];
      const H N = r.g.transient(hal::Format::RGBA16F, std::uint32_t(nw), std::uint32_t(nh));
      r.g.dispatch("film_mnoise", pm, {GpuGraph::W(N)}, r.gx(nw), r.gy(nh), &nu, sizeof nu);
      const Taps* tp[3] = {&pd->micro, &pd->micro, &pd->micro};
      H T;
      if (!dyePass(r, N, gw0, nh, true, Hm, tp, 0, -1, T) || !dyePass(r, T, gw0, gh0, false, Hm, tp, 2, S, S)) return none;
    }
    H G = S;
    if (Hg > 0) {
      G = fir4(r, G, gw0, gh0, pd->grain);
      if (G < 0) return none;
    }
    D = G;
    off = Hg;
  }
  // ---- enlarger diffusion filter: density -> linear paper exposure (FilmPrintExposure), filter mixtures (FilmEnlargerBlur); the print step
  // below then reads the filtered exposure (MODE 7) instead of the density (MODE 2). Whole frames only: the mixtures have no window form ----
  const bool split = pd->split;
  if (split) {
    if (!tb.split || w != fw || h != fh) {
      r.unsupported = true, r.err = "film GPU: the enlarger diffusion filter runs on whole frames";
      return none;
    }
    Mix3 mix3{r};
    const H Ep = c.point(6, false, D, c.rawH, w, h, off, dsub);
    if (Ep < 0) return none;
    D = mix3.mixture(Ep, w, h, pl.enl, false);
    if (!mix3.ok || D < 0) return none;
    off = 0;
  }
  if (fuseDev && !pd->scanStage) {
    const H o = c.point(8, hasQ, E2, hasQ ? Q : c.rawH, w, h, 0, nullptr, 0, 0, ex, ey);
    return o >= 0 ? FilmImg{o, x0, y0} : none;
  }
  if (!pd->scanStage) {
    const H o = split ? c.point(7, false, D, c.rawH, w, h) : c.point(2, false, D, c.rawH, w, h, off, dsub);
    return o >= 0 ? FilmImg{o, x0, y0} : none;
  }

  // ---- FilmGlare + FilmScan --------------------------------------------------------------------------------------------------------
  const std::uint32_t gxw = r.gx(w), gyh = r.gy(h);
  PostU pu{};
  pu.dim[0] = w;
  pu.dim[1] = h;
  // the glare field first (it does not depend on the picture): blurred log-normal hash noise over the window grown by the blur radius
  H field = -1;
  int rgl = 0;
  // the interactive tier leaves out the zero-mean glare noise (std dev ~3e-4 of the display range, wave 8: film_gnoise + its blur were 1.1 ms of a 7 ms frame on the
  // Adreno 710); the settled frame has it. DAPPLE_FILM_GLARE_NOISE_INTERACTIVE=1 keeps it.
  static const bool keepGlare = [] { const char* e = std::getenv("DAPPLE_FILM_GLARE_NOISE_INTERACTIVE"); return e && e[0] == '1'; }();
  if (pl.glare && (res.quality != 1 || keepGlare)) {
    rgl = pd->rgl;
    if (rgl > kMaxTaps) {
      r.unsupported = true, r.err = "film GPU: glare blur too wide";
      return none;
    }
    PostU gu = pu;
    const int fwd = w + 2 * rgl, fht = h + 2 * rgl;
    gu.dim[0] = fwd;
    gu.dim[1] = fht;
    gu.org[0] = x0 - rgl;
    gu.org[1] = y0 - rgl;
    gu.glare[0] = float(pl.glareMu);
    gu.glare[1] = float(pl.glareSigma);
    gu.stream[0] = pd->streamGlare;
    const hal::PipelineH p = r.pl("film_gnoise", {});
    if (!p) return none;
    field = r.g.transient(hal::Format::R32F, std::uint32_t(fwd), std::uint32_t(fht));
    r.g.dispatch("film_gnoise", p, {GpuGraph::W(field)}, r.gx(fwd), r.gy(fht), &gu, sizeof gu);
    if (rgl > 0) {
      std::vector<LevelComp> comps(1);
      comps[0].r = rgl;
      comps[0].w = pd->glare.w;
      comps[0].weight = 1.f;
      field = mix.levelCombine(field, fwd, fht, 0.0, comps, -1);
    }
  }
  const bool us = !pd->unsharp.w.empty() && pl.unsharpAmount > 0 && pl.unsharpSigma > 0 && pd->unsharp.r > 0;
  // develop fused in, and no scan blur / unsharp after it: the same pass also encodes (film_enc would only re-read and re-write it)
  const bool encodeHere = fuseDev && pd->scan.r <= 0 && !us;
  // FilmPrintScan + the sRGB decode + the glare add in one pass: linear light
  H L;
  {
    const hal::PipelineH p = r.pl("film_pd", {{0, fuseDev ? 8 : split ? 7 : 2}, {1, fuseDev && hasQ ? 1 : 0}, {2, encodeHere ? 1 : 0}, {3, encodeHere && res.clampOut ? 1 : 0}});
    if (!p) return none;
    PointU u = split ? c.paperU(u0) : u0;
    u.dim[0] = w;
    u.dim[1] = h;
    u.lutN[1] = u.lutN[2] = off;
    u.org[0] = fuseDev ? ex : 0;
    u.org[1] = fuseDev ? ey : 0;
    for (int ch = 0; ch < 3; ++ch) u.dsub[ch] = dsub[ch];
    u.dmin[3] = tb.glareRgb[0];  // linear display white (film_point.comp FUSED_POST)
    u.dscale[3] = tb.glareRgb[1];
    u.dsub[3] = tb.glareRgb[2];
    u.misc[3] = tb.glareRgb[3];  // glare mean
    u.src[0] = u.src[1] = rgl;
    u.src[2] = field >= 0 ? 1 : 0;
    L = r.g.transient(hal::Format::RGBA16F, std::uint32_t(w), std::uint32_t(h));
    r.g.dispatch("film_pd", p,
                 {GpuGraph::R(fuseDev ? E2 : D), GpuGraph::R(fuseDev && hasQ ? Q : c.rawH), GpuGraph::R(split ? c.lut3H : c.lutH), GpuGraph::R(split ? c.paperH : c.curH), GpuGraph::W(L), GpuGraph::R(r.dummy(hal::Format::R32F)),
                  GpuGraph::R(field >= 0 ? field : r.dummy(hal::Format::R32F)), GpuGraph::R(r.g.externalBuf(tb.decode))},
                 r.gx(w), r.gy(h), &u, sizeof u);
  }
  if (encodeHere) return FilmImg{L, x0, y0};
  if (pd->scan.r > 0) {
    L = fir4(r, L, w, h, pd->scan);
    if (L < 0) return none;
  }
  const H out = r.g.transient(hal::Format::RGBA16F, std::uint32_t(w), std::uint32_t(h));
  if (us) {  // unsharp: horizontal blur, then (vertical blur + unsharp + encode) in one pass
    const Taps& t = pd->unsharp;
    if (t.r > kMaxTaps) return r.unsupported = true, r.err = "film GPU: blur kernel too wide", none;
    const hal::PipelineH ph = r.pl("film_f4h", {}), pe = r.pl("film_f4ve", {});
    if (!ph || !pe) return none;
    PostU eu = pu;
    eu.dim[2] = t.r;
    for (int i = 0; i <= t.r; ++i) eu.taps[i] = t.w[std::size_t(i)];
    eu.glare[3] = float(pl.unsharpAmount);
      const H tmp = r.g.transient(hal::Format::RGBA16F, std::uint32_t(w), std::uint32_t(h));
      r.g.dispatch("film_f4h", ph, {GpuGraph::R(L), GpuGraph::W(tmp)}, r.gx((w + 3) / 4), gyh, &eu, sizeof eu);
      r.g.dispatch("film_f4ve", pe, {GpuGraph::R(tmp), GpuGraph::R(L), GpuGraph::W(out)}, gxw, r.gy((h + 3) / 4), &eu, sizeof eu);
  } else {
    const hal::PipelineH pe = r.pl("film_enc", {});
    if (!pe) return none;
    PostU eu = pu;
    r.g.dispatch("film_enc", pe, {GpuGraph::R(L), GpuGraph::R(L), GpuGraph::W(out)}, gxw, gyh, &eu, sizeof eu);
  }
  return mix.ok ? FilmImg{out, x0, y0} : none;
}

H recordFilmFrame(gpu::GpuRecorder& r, const FilmResolved& res, const GpuFilmTables& tb, const GpuFilmPlanRes& pres, H src, int w, int h,
                  const FilmQuarterFn* quarter, H fit) {
  FilmPre pre;  // one window = the frame: its low planes come from the quarter-scale input
  if (quarter) {
    pre.quarter = *quarter;
  } else {  // no reduced source: the 4 x 4 box of the film input itself
    pre.quarter = [&r, src, w, h]() {
      Mix3 m{r};
      const H p1 = m.down(src, w, h);
      return FilmSrc{m.down(p1, (w + 1) / 2, (h + 1) / 2), 0, 0};
    };
  }
  const FilmSrcFn whole = [src, fit](const FilmWin&) { return FilmSrc{src, 0, 0, fit}; };
  return recordFilmWindow(r, res, tb, pres, pre, whole, w, h, FilmWin{0, 0, w, h}).img;
}

bool gpuMixtureForTest(gpu::Core& core, const float* plane, int w, int h, const void* mixture, bool half, std::vector<float>& out,
                       std::string& err) {
  // the plane goes through all three channels (scaled 1, 2, 0.5): channel 0 is returned, channels 1 and 2 must be 2x and 0.5x of it
  hal::Device& dev = core.dev();
  const int iw = half ? (w + 1) / 2 : w, ih = half ? (h + 1) / 2 : h;
  hal::ImageH in;
  if (dev.createImage({hal::Format::RGBA32F, std::uint32_t(iw), std::uint32_t(ih), 1}, &in) != hal::Status::Ok) return err = dev.lastError(), false;
  {
    auto cl = dev.begin();
    if (!cl || !core.ensureStaging(cl->slot(), std::size_t(iw) * ih * 16, err)) return false;
    auto* st = static_cast<float*>(core.slot(cl->slot()).staging.mapped);
    for (std::size_t i = 0; i < std::size_t(iw) * ih; ++i) {
      st[4 * i] = plane[i];
      st[4 * i + 1] = 2.f * plane[i];
      st[4 * i + 2] = 0.5f * plane[i];
      st[4 * i + 3] = 1.f;
    }
    GpuGraph g(dev, core.pool());
    g.copyBufferToImage(core.slot(cl->slot()).staging, g.external(in), std::uint32_t(iw), std::uint32_t(ih), 1, 0);
    if (gpu::runGraph(dev, g, *cl, nullptr, err) != hal::Status::Ok || dev.waitAll() != hal::Status::Ok) return false;
  }
  auto cl = dev.begin();
  if (!cl || !core.ensureReadback(cl->slot(), std::size_t(w) * h * 16, err)) return false;
  GpuGraph g(dev, core.pool());
  gpu::GpuRecorder rec(dev, g, err);
  rec.taps = core.slot(cl->slot()).taps;
  Mix3 mix{rec};
  const fd::Mixture m3[3] = {*static_cast<const fd::Mixture*>(mixture), *static_cast<const fd::Mixture*>(mixture), *static_cast<const fd::Mixture*>(mixture)};
  const H o = mix.mixture(g.external(in), w, h, m3, half);
  if (!mix.ok || o < 0) return false;
  g.copyImageToBuffer(o, core.slot(cl->slot()).readback, 0, 0, std::uint32_t(w), std::uint32_t(h));
  hal::FenceH f;
  if (gpu::runGraph(dev, g, *cl, &f, err) != hal::Status::Ok || dev.wait(f, 30ull * 1000 * 1000 * 1000) != hal::Status::Ok) return err = dev.lastError(), false;
  dev.invalidate(core.slot(cl->slot()).readback, 0, std::size_t(w) * h * 8);
  const std::uint16_t* rb = static_cast<const std::uint16_t*>(core.slot(cl->slot()).readback.mapped);  // RGBA16F
  out.resize(std::size_t(w) * h);
  double worst = 0;
  for (std::size_t i = 0; i < std::size_t(w) * h; ++i) {
    const float a = halfToFloat(rb[4 * i]), b = halfToFloat(rb[4 * i + 1]), c = halfToFloat(rb[4 * i + 2]);
    out[i] = a;
    worst = std::max(worst, (std::fabs(double(b) - 2.0 * a) + std::fabs(double(c) - 0.5 * a)) / std::max(1.0, std::fabs(double(a))));
  }
  dev.waitAll();
  dev.destroy(in);
  if (worst > 1e-3) return err = "channels of the mixture disagree", false;
  return true;
}

}  // namespace dapple::engine::filmnode

namespace dapple::engine::gpu {
// The film nodes' GpuImpl (engine/nodes/node_list.inc): the FilmFrame stage records them as a whole (filmnode::recordFilmFrame, or
// recordFilmPre + recordFilmWindow per tile of a tiled export).
const GpuImpl* filmGpu() {
  static const bool hooked = (filmnode::setMixHaloHook(filmnode::filmMixHalo), true);
  (void)hooked;
  static const GpuImpl impl{{}, nullptr, nullptr, nullptr, false, 0, false, true};
  return &impl;
}
}  // namespace dapple::engine::gpu
