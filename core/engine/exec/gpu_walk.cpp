// The recording of one GPU job (a whole frame, or one tile of one sweep of a tiled export): the plan's groups through the nodes' GpuImpls.
// A head group is recorded once, by the impl of highest rank among its nodes (the point recipe, or the film finish when the group holds the
// display stages); a window group by its node's impl, with its block (NodeDesc::block) and its solve; epilogue nodes ride on the last pass.
#include <algorithm>

#include "engine/exec/gpu_executor_internal.h"
#include "src/adjustments/tone/hdr_field.h"
#include "src/adjustments/local/local_eval.h"

namespace dapple::engine::gpu {

Walk::Walk(GpuRecorder& rec, const GpuRun& run, bool wholeFrame) : r(rec), in(run), whole(wholeFrame) {
  view.point = &in.frame;
  view.blocks = &in.blocks;
  job.frame = &in.frame;
  job.blocks = &in.blocks;
  ep.amp = in.blocks.grain.amp;
  ep.period = in.blocks.grain.period;
  ep.grain = in.blocks.grain.active();
  job.filmRef = [this](int x0, int y0, int w, int h, H& img, int& ox, int& oy) {
    const filmnode::FilmSrc s = filmInputRect(x0, y0, w, h);
    img = s.img, ox = s.ox, oy = s.oy;
    return s.img >= 0;
  };
}

namespace {
// v8: the uniforms of film_src's scene range fit (point::filmFitBind; hdr_apply.glsl is the GLSL twin of hdr::apply). `u.h0..h3, u.fg`.
template <class U>
void fitUniforms(U& u, const point::Blocks& P) {
  const point::Hdr& h = P.filmFit;
  u.h0[0] = h.s, u.h0[1] = h.ev, u.h0[2] = h.key, u.h0[3] = h.yn;
  u.h1[0] = h.yclip, u.h1[1] = float(h.field->gw), u.h1[2] = float(h.field->gh), u.h1[3] = float(h.field->nb);
  u.h2[0] = h.field->lmin, u.h2[1] = h.field->lstep, u.h2[2] = h.lo, u.h2[3] = h.hi;
  u.h3[0] = h.ls, u.h3[1] = h.hp;
  for (int c = 0; c < 3; ++c) u.fg[c] = P.gain[c];
}
}  // namespace

SolveRes* Walk::solveOf(NodeId id) {
  for (SolveRes& s : solves)
    if (s.node == id) return &s;
  return nullptr;
}

// The film input at a quarter of the picture's scale (section 59): the level-2 reduction of the source (job.src.l2), taken through the same geometry, warp
// and local stage L as the full-resolution input with the mapping scaled by 4: quarter pixel (i, j) is the input at the centre of the 4 x 4 block of the
// picture it stands for. ceil(outW / 4) x ceil(outH / 4), RGBA16F (+ the R32F fit plane).
filmnode::FilmSrc Walk::filmInputQuarter() {
  const point::Blocks& P = in.frame;
  const int qw = (P.geo.outW + 3) / 4, qh = (P.geo.outH + 3) / 4;
  if (job.src.l2 < 0) return {};
  const H g = r.g.transient(hal::Format::RGBA16F, std::uint32_t(qw), std::uint32_t(qh));
  if (in.blocks.local.active() && job.ldesc >= 0 && job.lplanes >= 0) {
    const LocalFilmInNode ln{&P, job.src, qw, qh, 0, 0, job.ldesc, job.lplanes, -1, -1, true};
    if (!recordLocalFilmIn(r, ln, g)) return {};
    return {g, 0, 0};
  }
  struct U {
    std::int32_t a[4], b[4];
    float geoA[4], geoB[4], geoC[4];
    std::int32_t c[4];
    float q[4];
    float h0[4], h1[4], h2[4], h3[4], fg[4];
    WarpU w;
  } u{};
  u.a[0] = P.geo.srcW;
  u.a[1] = P.geo.srcH;
  u.a[2] = qw;
  u.a[3] = qh;
  if (P.geo.useGeo) {
    u.geoA[0] = P.geo.cs, u.geoA[1] = P.geo.sn, u.geoA[2] = P.geo.fw, u.geoA[3] = P.geo.fh;
    u.geoB[0] = P.geo.ox0, u.geoB[1] = P.geo.oy0, u.geoB[2] = P.geo.stepX * 4.f, u.geoB[3] = P.geo.stepY * 4.f;
    u.geoC[0] = P.geo.fullW, u.geoC[1] = P.geo.fullH;
    u.c[0] = P.geo.rot;
    u.c[1] = P.geo.flip ? 1 : 0;
  } else {  // no geometry: the identity mapping of the output onto the source grid
    u.geoA[0] = 1.f, u.geoA[2] = float(P.geo.srcW), u.geoA[3] = float(P.geo.srcH);
    u.geoB[2] = u.geoB[3] = 4.f;
    u.geoC[0] = float(P.geo.srcW), u.geoC[1] = float(P.geo.srcH);
  }
  u.q[0] = job.src.l2kx, u.q[1] = job.src.l2ky, u.q[2] = float(job.src.l2w), u.q[3] = float(job.src.l2h);
  const bool warpOn = P.warp.active() && job.src.warp >= 0;
  const bool fitOn = P.filmFit.active() && job.lut.hdr >= 0;  // v8: the scene range fit, in front of the film
  if (warpOn) warpUniform(P.warp, job.src, u.w);
  if (fitOn) fitUniforms(u, P);
  const hal::PipelineH p = r.pl("film_src", {{0, 2}, {1, fitOn ? 1 : 0}, {4, warpOn ? 1 : 0}});
  if (!p) return {};
  const H fit = r.g.transient(hal::Format::R32F, std::uint32_t(fitOn ? qw : 1), std::uint32_t(fitOn ? qh : 1));
  r.g.dispatch("film_src", p, {GpuGraph::R(job.src.l2), GpuGraph::W(g), GpuGraph::R(warpOn ? job.src.warp : (fitOn ? job.lut.hdr : r.g.externalBuf(r.gBuf))), GpuGraph::W(fit)}, r.gx(qw), r.gy(qh), &u, sizeof u);
  return {g, 0, 0, fitOn ? fit : -1};
}

filmnode::FilmSrc Walk::filmInputRect(int wx0, int wy0, int ww, int wh) {
  const point::Blocks& P = in.frame;
  H src = job.src.img;
  if (in.blocks.local.active() && job.ldesc >= 0 && job.lplanes >= 0) {  // local adjustments, stage L, on the film's scene input (40.7)
    if (needAux && job.aux0 < 0) {
      job.aux0 = r.tr(kF16, P.geo.outW, P.geo.outH);
      job.aux1 = r.tr(kF16, P.geo.outW, P.geo.outH);
    }
    const H g = r.g.transient(hal::Format::RGBA16F, std::uint32_t(ww), std::uint32_t(wh));
    const LocalFilmInNode ln{&P, job.src, ww, wh, wx0, wy0, job.ldesc, job.lplanes, needAux ? job.aux0 : -1, needAux ? job.aux1 : -1};
    if (!recordLocalFilmIn(r, ln, g)) return {};
    return {g, 0, 0};
  }
  const bool fitOn = P.filmFit.active() && job.lut.hdr >= 0;  // v8: the scene range fit, in front of the film (a frame without geometry then takes the identity mapping below)
  if (P.geo.useGeo || fitOn) {
    struct U {
      std::int32_t a[4], b[4];
      float geoA[4], geoB[4], geoC[4];
      std::int32_t c[4];
      float q[4];
      float h0[4], h1[4], h2[4], h3[4], fg[4];
      WarpU w;
    } u{};
    u.a[0] = P.geo.srcW;
    u.a[1] = P.geo.srcH;
    u.a[2] = ww;
    u.a[3] = wh;
    u.b[0] = job.src.ox;  // origin of the bound source image (0 for a resident source, the window's for a streamed one)
    u.b[1] = job.src.oy;
    u.b[2] = wx0;  // origin of this image in the picture
    u.b[3] = wy0;
    if (P.geo.useGeo) {
      u.geoA[0] = P.geo.cs;
      u.geoA[1] = P.geo.sn;
      u.geoA[2] = P.geo.fw;
      u.geoA[3] = P.geo.fh;
      u.geoB[0] = P.geo.ox0;
      u.geoB[1] = P.geo.oy0;
      u.geoB[2] = P.geo.stepX;
      u.geoB[3] = P.geo.stepY;
      u.geoC[0] = P.geo.fullW;
      u.geoC[1] = P.geo.fullH;
      u.c[0] = P.geo.rot;
      u.c[1] = P.geo.flip ? 1 : 0;
    } else {  // no geometry: the identity mapping of the output onto the source grid (exact index, as the quarter-scale input)
      u.geoA[0] = 1.f, u.geoA[1] = 0.f, u.geoA[2] = float(P.geo.srcW), u.geoA[3] = float(P.geo.srcH);
      u.geoB[0] = u.geoB[1] = 0.f, u.geoB[2] = u.geoB[3] = 1.f;
      u.geoC[0] = float(P.geo.srcW), u.geoC[1] = float(P.geo.srcH);
      u.c[0] = 0, u.c[1] = 0;
    }
    const bool warpOn = P.warp.active() && job.src.warp >= 0;
    if (warpOn) warpUniform(P.warp, job.src, u.w);
    if (fitOn) fitUniforms(u, P);
    const hal::PipelineH p = r.pl("film_src", {{0, P.geo.useGeo && !P.geo.exact ? 2 : 1}, {1, fitOn ? 1 : 0}, {4, warpOn ? 1 : 0}});
    if (!p) return {};
    const H g = r.g.transient(hal::Format::RGBA16F, std::uint32_t(ww), std::uint32_t(wh));
    const H fit = r.g.transient(hal::Format::R32F, std::uint32_t(fitOn ? ww : 1), std::uint32_t(fitOn ? wh : 1));
    r.g.dispatch("film_src", p, {GpuGraph::R(job.src.img), GpuGraph::W(g), GpuGraph::R(warpOn ? job.src.warp : (fitOn ? job.lut.hdr : r.g.externalBuf(r.gBuf))), GpuGraph::W(fit)}, r.gx(ww),
                 r.gy(wh), &u, sizeof u);
    return {g, 0, 0, fitOn ? fit : -1};
  }
  return {src, wx0 - job.src.ox, wy0 - job.src.oy};  // the bound source (resident: ox = 0; a streamed window starts at src.ox): window pixel (0, 0) is the picture's (x0, y0)
}

H Walk::filmInput() {
  const point::Blocks& P = in.frame;
  const filmnode::FilmSrc s = filmInputRect(0, 0, P.geo.outW, P.geo.outH);
  return s.img;
}

bool Walk::filmStage() {
  const filmnode::FilmSrc fs = filmInputRect(0, 0, in.frame.geo.outW, in.frame.geo.outH);
  const H src = fs.img;
  if (src < 0) return false;
  const filmnode::FilmQuarterFn quarter = [this] { return filmInputQuarter(); };
  job.film = filmnode::recordFilmFrame(r, *fres, *ftab, *fplan, src, in.frame.geo.outW, in.frame.geo.outH, job.src.l2 >= 0 ? &quarter : nullptr, fs.fit);
  job.filmClamped = job.film >= 0 && filmnode::filmEndsClamped(*fres);
  job.filmOx = job.filmOy = 0;
  return job.film >= 0;
}

filmnode::FilmSrcFn Walk::filmSrcFn() {
  return [this](const filmnode::FilmWin& w) { return filmInputRect(w.x0, w.y0, w.w, w.h); };
}

bool Walk::filmWindowStage() {
  const point::Blocks& P = in.frame;
  const int halo = filmnode::filmWindowHalo(*fres);
  filmnode::FilmWin win;
  win.x0 = std::max(0, work.x0 - halo);
  win.y0 = std::max(0, work.y0 - halo);
  win.w = std::min(P.geo.outW, work.x1 + halo) - win.x0;
  win.h = std::min(P.geo.outH, work.y1 + halo) - win.y0;
  pre.quarter = [this] { return filmInputQuarter(); };  // a window that covers the frame builds the low planes itself
  const filmnode::FilmImg fi = filmnode::recordFilmWindow(r, *fres, *ftab, *fplan, pre, filmSrcFn(), P.geo.outW, P.geo.outH, win);
  if (fi.img < 0) return false;
  job.film = fi.img;
  job.filmOx = fi.ox;
  job.filmOy = fi.oy;
  return true;
}

bool Walk::sweep(const Stage& st) {
  const auto& nodes = in.graph.nodes();
  r.W = work.w();
  r.H_ = work.h();
  const Format fmt = st.precision == Precision::F32 ? kF32 : kF16;
  if (D < 0) D = r.tr(fmt, r.W, r.H_);
  if (st.output && o8 < 0) o8 = r.tr(kU8, r.W, r.H_);
  if (needAux && job.aux0 < 0) {
    job.aux0 = r.tr(kF16, r.W, r.H_);
    job.aux1 = r.tr(kF16, r.W, r.H_);
  }
  job.W = r.W;
  job.Hh = r.H_;
  job.ox = work.x0;
  job.oy = work.y0;
  job.gridW = whole ? cdiv(work.w(), 4) : cdiv(in.frame.geo.outW, 4);
  job.gridH = whole ? cdiv(work.h(), 4) : cdiv(in.frame.geo.outH, 4);

  // the impl that records a group: the highest-ranked of its nodes
  auto lead = [&](const Group& g) {
    const GpuImpl* best = nullptr;
    for (NodeId id : g.nodes) {
      const GpuImpl* gi = gpuImplFor(nodes[id].type);
      if (gi && (!best || gi->rank > best->rank)) best = gi;
    }
    return best;
  };
  int lastPass = 0;  // the last group that ends with a real pass (an epilogue-only group rides on it)
  for (int i = 0; i < int(st.groups.size()); ++i) {
    const GpuImpl* gi = lead(st.groups[std::size_t(i)]);
    if (gi && !gi->epilogue) lastPass = i;
  }

  for (int gi = ran; gi < int(st.groups.size()); ++gi) {
    const Group& g = st.groups[std::size_t(gi)];
    if (g.nodes.empty()) continue;
    Epilogue e = ep;
    e.last = st.output && gi == lastPass;
    e.out8 = e.last ? o8 : -1;
    e.grain = ep.grain && st.output;
    const GpuImpl* impl = lead(g);
    if (!impl) return r.err = "node without a GPU implementation", false;
    if (impl->epilogue) continue;
    H nd = -1;
    if (g.kind == GroupKind::Head) {
      std::vector<NodeType> types;
      for (NodeId id : g.nodes) types.push_back(nodes[id].type);
      if (!impl->group) return r.err = "head group without a recipe", false;
      nd = impl->group(r, GroupCall{job, types, e, D});
    } else {
      const NodeType t = nodes[g.nodes.front()].type;
      if (!impl->node) return r.err = "window node without a record function", false;
      const SolveRes* s = solveOf(g.nodes.front());
      nd = impl->node(r, NodeCall{job, reg.block(t, view), e, D, s ? s->solved : -1});
    }
    if (nd < 0) return false;
    D = nd;
  }
  ran = int(st.groups.size());
  return true;
}

// the end of a sweep: the 1/4 grid of the image at the solving node's input, for the GlobalSolve that follows
bool Walk::accumulate(const Stage& st) {
  if (st.accum == Accum::None) return true;
  SolveRes* s = solveOf(st.solveNode);
  if (!s) return r.err = "accumulation without a solve", false;
  const int mode = st.accum == Accum::ColourGrid ? 0 : 1;
  if (whole) {
    s->grid = r.tr(kF32, job.gridW, job.gridH);
    return r.down(D, 4, mode, s->grid, WRect{0, 0, work.w(), work.h()}, 0, 0, job.gridW, job.gridH) >= 0;
  }
  return r.down(D, 4, mode, s->grid, interiorWin(), interior.x0 / 4, interior.y0 / 4, cdiv(interior.w(), 4), cdiv(interior.h(), 4)) >= 0;
}

bool Walk::solve(const Stage& st) {
  SolveRes* s = solveOf(st.solveNode);
  const NodeType t = in.graph.nodes()[st.solveNode].type;
  const GpuImpl* impl = gpuImplFor(t);
  if (!s || !impl || !impl->solve) return r.err = "solve without an implementation", false;
  s->solved = impl->solve(r, reg.block(t, view), s->grid, job.gridW, job.gridH);
  return s->solved >= 0;
}

}  // namespace dapple::engine::gpu
