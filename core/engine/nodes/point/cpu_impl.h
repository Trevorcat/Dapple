#pragma once
// The CPU binding of one frame (CpuFrame::Impl), shared by the point family's CPU nodes (cpu.cpp) and the film stage's glue
// (nodes/film/film_glue.cpp). Internal header.
#include <limits>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>

#include "engine/nodes/film/film_nodes.h"
#include "engine/nodes/local/local.h"
#include "engine/nodes/point/cpu.h"
#include "engine/nodes/point/kernels.h"
#include "src/adjustments/tone/hdr_field.h"
#include "src/adjustments/local/local_eval.h"
#include "src/adjustments/warp/warp_field.h"

namespace dapple::engine::point {

std::uint64_t nextFrameId();  // cpu.cpp: identity of a binding (the thread's row memo)

struct CpuFrame::Impl {
  const std::uint64_t id = nextFrameId();
  const Params& r;
  const SourceImage& source;
  const ImageF& in;
  const BakedLut* lutp;
  const bool exact;
  FastOptions opt;
  engine::point::Blocks b;      // geometry, warp, gain, HDR, look grain, radii scale of this frame (point::resolveFrame + hdrBind)
  FilmRun fr;
  HdrParams hdrP;
  HdrParams filmFitP;  // v8: the scene range fit in front of the film (b.filmFit)
  hdr::HdrRowConsts hdrK, filmFitK;  // per-frame constants of hdr::applyRow
  std::optional<LutSampler> sample;
  mutable std::once_flag opOnce;
  mutable std::optional<PointOp> overflowOp;
  std::optional<PointOp> exactOp;
  bool filmRan = false, filmOkV = false, valid = false;
  std::shared_ptr<const local::Frame> local;  // local adjustments (docs/engine/pipeline-architecture.md section 40); null for film frames in v1
  const ImageF* win = nullptr;  // streaming export (section 42): the source pixels of the rect in flight; `in` then carries the size only
  int winX = 0, winY = 0;
  std::function<bool(int, int, int, int)> sourceFn;              // streaming export: asks for the source window of a rect (setSourceProvider)
  std::unique_ptr<engine::filmnode::FilmBands> filmBands;       // streaming export: the film in bands (filmStreamBegin)
  const warp::Field* wf = nullptr;  // portrait reshaping (section 45): the backward field of b.warp, null = none
  warp::Map wm;

  Impl(const Params& rr, const SourceImage& src, const BakedLut* lut, const FastOptions& o,
       const CpuFrame::Resolved* resolved = nullptr)
      : r(rr), source(src), in(src.linear), lutp(lut), exact(lut == nullptr), opt(o) {
    if (in.empty() || (lut && lut->n < 2)) return;
    fr = resolveFilm(r.p);
    if (resolved) {
      // The engine resolved these blocks for the same working source before dispatch; keep every field it already filled
      // (resizeSharpen, geometry, warp, gain, film, radii) instead of resolving them a second time.
      if (resolved->blocks.geo.srcW != in.width || resolved->blocks.geo.srcH != in.height) return;
      b = resolved->blocks;
    } else {
      b = resolveFrame(r, in.width, in.height, source.sceneReferred, opt, &source, exact);
    }
    if (!exact) {
      sample.emplace(*lut);
    } else {
      exactOp.emplace(makePointOp(r, source, nullptr));
    }
    wf = b.warp.field.get();
    if (wf) wm.ax = b.warp.ax, wm.bx = b.warp.bx, wm.ay = b.warp.ay, wm.by = b.warp.by, wm.lpx = b.warp.lpx;
    if (effectiveHdr(r.p) > 0.f) {
      // HDR is bound after the tone table exists; the draft cannot carry this part. Reuse the resolved geometry/warp/gain/film
      // fields above and bind only the HDR block against the same source and the variant's tone table.
      std::vector<float> exactTone;
      if (exact) fillToneTable(exactTone, *exactOp);
      hdrBind(r, source, b.hdr, exact ? &exactTone : &lut->tone);
    }
    if (b.hdr.active()) {
      const engine::point::Hdr& hdr = b.hdr;
      hdrP.s = hdr.s, hdrP.ev = hdr.ev, hdrP.key = hdr.key, hdrP.yn = hdr.yn, hdrP.yclip = hdr.yclip;
      hdrP.lo = hdr.lo, hdrP.hi = hdr.hi, hdrP.ls = hdr.ls, hdrP.hp = hdr.hp;
      hdrK = hdr::HdrRowConsts::make(*hdr.field, hdrP);
    }
    if (fr.stock) {
      filmFitBind(r, r.p, source, b.filmFit);
      if (b.filmFit.active()) {
        const engine::point::Hdr& h = b.filmFit;
        filmFitP.s = h.s, filmFitP.ev = h.ev, filmFitP.key = h.key, filmFitP.yn = h.yn, filmFitP.yclip = h.yclip;
        filmFitP.lo = h.lo, filmFitP.hi = h.hi, filmFitP.ls = h.ls, filmFitP.hp = h.hp;
        filmFitK = hdr::HdrRowConsts::make(*h.field, filmFitP, true);  // the film-fused fit: the table of {log2 g, chroma term}
      }
    }
    local = resolved ? resolved->local
                     : engine::localadj::bind(r.p, source, opt.spatial == SpatialQuality::Interactive);
    valid = true;
  }

  // source position (continuous, pixel centres at +0.5) of output pixel (x, y), normalised by the source size
  void srcUV(int x, int y, float& u, float& v) const {
    if (!b.geo.useGeo) {
      u = (float(x) + 0.5f) / float(in.width);
      v = (float(y) + 0.5f) / float(in.height);
      return;
    }
    float sx, sy;
    mapPixel(b.geo, x, y, sx, sy);
    if (wf) warp::displace(*wf, wm, sx, sy);
    u = sx / float(in.width);
    v = sy / float(in.height);
  }
  void hdrPixel(int x, int y, float* v3) const {
    float u, v;
    srcUV(x, y, u, v);
    hdr::apply(*b.hdr.field, hdrP, u, v, v3);
  }

  // v8: the film's input pixel (pre-gain, linear ProPhoto: the weights of hdr::apply are the space's own) of output pixel (x, y) through the scene
  // range fit: gained, compressed, back to the pre-gain domain (the film applies its gain itself).
  void filmFitPixel(int x, int y, float* p, const float g[3]) const {
    float u, v;
    srcUV(x, y, u, v);
    float lin[3] = {std::max(0.f, p[0] * g[0]), std::max(0.f, p[1] * g[1]), std::max(0.f, p[2] * g[2])};
    hdr::apply(*b.filmFit.field, filmFitP, u, v, lin);
    for (int c = 0; c < 3; ++c) p[c] = g[c] > 0.f ? lin[c] / g[c] : 0.f;
  }
  bool filmFitOn() const { return b.filmFit.active(); }

  // Row forms of the two above: n pixels from output column x0 of row y, in place (hdr::applyRow, the vectorised twin of hdr::apply).
  void hdrRow(int x0, int n, int y, float* px) const { fitRow(*b.hdr.field, hdrK, nullptr, x0, n, y, px); }
  // The film-fused fit (dapple/film_fit.h): per pixel (log10 g, chroma scale - 1) of n film input pixels (pre-gain rgb, gained by `g` for the fit) from output column
  // x0 of row y. The film applies them on its log exposure; nothing is written to the input.
  void filmFitTerms(int x0, int n, int y, const float* rgb, const float g[3], float* dl, float* ds) const {
    constexpr int kBlk = 256;
    thread_local hdr::RowScratch scr;  // one row: the grid profile of its v is built once for all the blocks of the row
    float u[kBlk], v[kBlk];
    for (int i0 = 0; i0 < n; i0 += kBlk) {
      const int m = std::min(kBlk, n - i0);
      if (!b.geo.useGeo) {
        const float vv = (float(y) + 0.5f) / float(in.height), iw = 1.f / float(in.width);
        for (int i = 0; i < m; ++i) u[i] = (float(x0 + i0 + i) + 0.5f) * iw, v[i] = vv;
      } else {
        for (int i = 0; i < m; ++i) srcUV(x0 + i0 + i, y, u[i], v[i]);
      }
      hdr::fitTermsRow(*b.filmFit.field, filmFitK, u, v, rgb + 3 * std::size_t(i0), g, dl + i0, ds + i0, m, &scr);
    }
  }
  struct FitCtx {
    const void* impl = nullptr;
    float g[3] = {1, 1, 1};
    int w = 1;
  };
  mutable FitCtx filmFitCtx;
  static void filmFitThunk(const void* c, std::size_t p0, const float* rgb, int n, float* dl, float* ds) {
    const FitCtx& f = *static_cast<const FitCtx*>(c);
    const Impl& m = *static_cast<const Impl*>(f.impl);
    const std::size_t W = std::size_t(f.w);
    for (int done = 0; done < n;) {  // a run of pixels may span rows (row bands): one call per row piece
      const std::size_t p = p0 + std::size_t(done);
      const int y = int(p / W), x = int(p % W);
      const int cnt = int(std::min<std::size_t>(std::size_t(n - done), W - std::size_t(x)));
      m.filmFitTerms(x, cnt, y, rgb + 3 * std::size_t(done), f.g, dl + done, ds + done);
      done += cnt;
    }
  }
  // The hook of the film kernels for a frame `w` pixels wide whose input is gained by g (null hook: no fit).
  dapple::film::FitHook filmFitHook(const float g[3], int w) const {
    if (!filmFitOn()) return {};
    filmFitCtx.impl = this, filmFitCtx.g[0] = g[0], filmFitCtx.g[1] = g[1], filmFitCtx.g[2] = g[2], filmFitCtx.w = w;
    return {&filmFitCtx, &filmFitThunk};
  }
  void fitRow(const HdrField& fld, const hdr::HdrRowConsts& k, const float* gain, int x0, int n, int y, float* px) const {
    constexpr int kBlk = 256;
    thread_local hdr::RowScratch scr;  // one row: the grid profile of its v is built once for all blocks (per thread: no allocation per row)
    scr.v = std::numeric_limits<float>::quiet_NaN();
    float u[kBlk], v[kBlk];
    for (int i0 = 0; i0 < n; i0 += kBlk) {
      const int m = std::min(kBlk, n - i0);
      if (!b.geo.useGeo) {
        const float vv = (float(y) + 0.5f) / float(in.height), iw = 1.f / float(in.width);
        for (int i = 0; i < m; ++i) u[i] = (float(x0 + i0 + i) + 0.5f) * iw, v[i] = vv;
      } else {
        for (int i = 0; i < m; ++i) srcUV(x0 + i0 + i, y, u[i], v[i]);
      }
      hdr::applyRow(fld, k, u, v, gain, px + 3 * std::size_t(i0), m, &scr);
    }
  }

  void fetchPixel(int x, int y, float v[3]) const {
    float sx, sy;
    mapPixel(b.geo, x, y, sx, sy);
    const bool moved = wf && warp::displace(*wf, wm, sx, sy);  // reshaping: resampled where the field moves the read, exact elsewhere
    if (b.geo.exact && !moved) {
      const int iy = std::clamp(int(std::floor(sy)), 0, in.height - 1), ix = std::clamp(int(std::floor(sx)), 0, in.width - 1);
      const float* px = win ? win->row(iy - winY) + 3 * (ix - winX) : in.row(iy) + 3 * ix;
      v[0] = px[0], v[1] = px[1], v[2] = px[2];
    } else if (moved) {
      // a read moved by the reshaping field: Lanczos-3 (sharper than the geometry's Catmull-Rom, which softens a sub-pixel shift; section 45)
      if (win) sampleLanczos3(*win, winX, winY, in.width, in.height, sx, sy, v);
      else sampleLanczos3(in, 0, 0, in.width, in.height, sx, sy, v);
    } else if (win) {
      sampleCubicWin(*win, winX, winY, in.width, in.height, sx, sy, v);
    } else {
      sampleCubic(in, sx, sy, v);
    }
  }
};

}  // namespace dapple::engine::point
