// Planner / CpuExecutor tests (docs/engine/pipeline-architecture.md 10.2 steps a5 - a10, gates S and B).
//
//   dapple_exec_tests <id>      ids: whole tiles plan cancel analysis resolved
//     whole     the exact variant through Planner + CpuExecutor (Whole) is byte-identical to Renderer::render
//     tiles     tile invariance: TiledExport (several tile sizes, per node and combined) vs Whole: dE2000 mean < 0.01, max 1 code;
//               also the halo conformance of every window node (a halo that is too small shows up as an edge seam)
//     plan      Plan structure: fusion, sweeps, cached solves prune sweeps, film plans are Whole
//     cancel    latest-wins: a cancel during a render returns "cancelled" promptly; the next render is unaffected
//     analysis  the tonal analysis follows crop / straighten / vignette (the stale-analysis bug of the legacy keys)
//     resolved  the engine's resolved blocks/local binding: same pixels, and a store-backed downscale keeps job.resizeSharpen
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <psapi.h>
#endif

#include "../deterministic.h"
#include "../render_f.h"
#include "colour_metrics.h"
#include "dapple/camera.h"
#include "dapple/edit_params.h"
#include "dapple/image.h"
#include "engine/nodes/point/point.h"
#include "dapple/tone.h"
#include "engine/exec/cpu_executor.h"
#include "engine/exec/engine_session.h"
#include "engine/plan/plan.h"
#include "src/image/resize_rows.h"

namespace {

using namespace dapple;
using namespace dapple::engine;
using Clock = std::chrono::steady_clock;
double msSince(Clock::time_point t0) { return std::chrono::duration<double, std::milli>(Clock::now() - t0).count(); }

int g_failures = 0;
#define CHECK(cond)                                                                   \
  do {                                                                                \
    if (!(cond)) {                                                                    \
      std::printf("  CHECK FAILED %s:%d: %s\n", __FILE__, __LINE__, #cond);           \
      ++g_failures;                                                                   \
    }                                                                                 \
  } while (0)

std::uint32_t hash32(std::uint32_t x) {
  x ^= x >> 16;
  x *= 0x7feb352dU;
  x ^= x >> 15;
  x *= 0x846ca68bU;
  x ^= x >> 16;
  return x;
}

SourceImage makeScene(int w, int h, bool scene = true, std::uint32_t seed = 5) {
  SourceImage s;
  s.sceneReferred = scene;
  s.linear = ImageF(w, h);
  for (int y = 0; y < h; ++y)
    for (int x = 0; x < w; ++x) {
      const float u = float(x) / float(w - 1), v = float(y) / float(h - 1);
      float* p = s.linear.row(y) + 3 * x;
      const float n = float(hash32(seed * 7919u + std::uint32_t(x) * 73856093u ^ std::uint32_t(y) * 19349663u) >> 8) * (1.f / 16777216.f);
      const float tex = ((x / 24 + y / 24) & 1) ? 1.f : 0.85f;  // blocks: edges for the clarity / sharpen stages
      p[0] = (0.05f + 0.95f * u * (1.f - 0.4f * v)) * (0.9f + 0.2f * n) * tex;
      p[1] = (0.04f + 0.7f * (1.f - u) * v + 0.15f * u) * (0.9f + 0.2f * n) * tex;
      p[2] = (0.03f + 0.8f * (1.f - v) * (1.f - 0.5f * u)) * (0.9f + 0.2f * n) * tex;
      if ((u - 0.7f) * (u - 0.7f) + (v - 0.3f) * (v - 0.3f) < 0.01f) p[0] = 2.2f, p[1] = 1.9f, p[2] = 1.5f;
      if (!scene)
        for (int c = 0; c < 3; ++c) p[c] = std::min(p[c], 1.f);
    }
  return s;
}

const CameraProfile& cam() {
  static const CameraRegistry reg = CameraRegistry::withBuiltins();
  return reg.resolve("SONY", "ILCE-7M4");
}

struct Cmp {
  double meanDE = 0, maxDE = 0;
  int maxCode = 0;
  std::size_t differing = 0, total = 0;
};

Cmp compare(const Image8& a, const Image8& b) {
  Cmp c;
  if (a.width != b.width || a.height != b.height) {
    c.maxCode = 999;
    return c;
  }
  const std::size_t n = std::size_t(a.width) * a.height;
  c.total = n;
  double sum = 0;
  for (std::size_t i = 0; i < n; ++i) {
    bool diff = false;
    for (int k = 0; k < 3; ++k) {
      const int d = std::abs(int(a.data[3 * i + k]) - int(b.data[3 * i + k]));
      c.maxCode = std::max(c.maxCode, d);
      diff |= d != 0;
    }
    if (!diff) continue;
    ++c.differing;
    const float fa[3] = {a.data[3 * i] / 255.f, a.data[3 * i + 1] / 255.f, a.data[3 * i + 2] / 255.f};
    const float fb[3] = {b.data[3 * i] / 255.f, b.data[3 * i + 1] / 255.f, b.data[3 * i + 2] / 255.f};
    const double de = metrics::deltaE2000(metrics::srgbToLab(fa), metrics::srgbToLab(fb));
    sum += de;
    c.maxDE = std::max(c.maxDE, de);
  }
  c.meanDE = sum / double(n);
  return c;
}

bool exactRender(EngineSession& es, const EditParams& p, const SourceImage& src, ExecMode mode, int tile, Image8& out,
                 ExecStats* st = nullptr) {
  const engine::point::Params r = engine::point::resolve(p, cam(), nullptr);
  EngineSession::ExactOptions o;
  o.mode = mode;
  o.tile = tile;
  o.sessionCache = true;
  std::string err;
  const bool ok = es.renderExact(p, r, src, o, out, &err, st);
  if (!ok) std::printf("  renderExact failed: %s\n", err.c_str());
  return ok;
}

// one named parameter set; a node alone or all together
struct Case {
  const char* name;
  EditParams p;
};

EditParams withBase() {
  EditParams p;
  p.exposure = 0.2f;
  p.contrast = 8.f;
  p.sharpen = 0.f;  // default sharpen/nrColor are non-zero: each case sets what it tests
  p.nrColor = 0.f;
  return p;
}

std::vector<Case> cases() {
  std::vector<Case> v;
  EditParams p = withBase();
  p.nrLuma = 50.f;
  v.push_back({"nr_luma", p});
  p = withBase();
  p.nrColor = 60.f;
  v.push_back({"nr_chroma", p});
  p = withBase();
  p.dehaze = 45.f;
  v.push_back({"dehaze", p});
  p = withBase();
  p.dehaze = -40.f;
  v.push_back({"dehaze_veil", p});
  p = withBase();
  p.clarity = 40.f;
  v.push_back({"clarity", p});
  p = withBase();
  p.texture = 50.f;
  v.push_back({"texture", p});
  p = withBase();
  p.sharpen = 80.f;
  p.sharpRadius = 1.5f;
  v.push_back({"sharpen", p});
  p = withBase();
  p.grain = 30.f;
  v.push_back({"grain", p});
  p = withBase();
  p.vignette = -35.f;
  p.crop = "4:5";
  p.straighten = 3.f;
  v.push_back({"geometry_vignette", p});
  p = withBase();
  p.nrLuma = 35.f;
  p.nrColor = 40.f;
  p.dehaze = 30.f;
  p.clarity = 35.f;
  p.texture = 20.f;
  p.sharpen = 60.f;
  p.grain = 20.f;
  p.vignette = -25.f;
  p.rotate = 90;
  v.push_back({"all", p});
  return v;
}

// ---- whole: the session render equals the one-shot render ------------------------------------------------------------------------
void testWhole() {
  struct WindowFixture final : SourceStore {
    const SourceImage& source;int reads=0;
    explicit WindowFixture(const SourceImage& image):source(image){}
    int width()const override{return source.linear.width;}
    int height()const override{return source.linear.height;}
    bool sceneReferred()const override{return source.sceneReferred;}
    std::uint64_t identity()const override{return 19;}
    const float* window(int x,int y,int,int,std::size_t& pitch)override{
      ++reads;pitch=std::size_t(width())*3;return source.linear.row(y)+std::size_t(x)*3;
    }
  };
  const auto windowPixels=makeScene(13,9);
  WindowFixture windows(windowPixels);
  auto backing=std::make_shared<SourceImage>();backing->meta=windowPixels.meta;backing->sceneReferred=windowPixels.sceneReferred;
  CHECK(windows.attachHostBacking(backing));
  CHECK(!windows.hostBacking()&&!windows.image()&&windows.reads==0);
  auto ready=windows.materializeHost();
  CHECK(ready&&(*ready).get()==backing.get()&&windows.hostBacking().get()==backing.get());
  CHECK(backing->linear.data==windowPixels.linear.data&&windows.image()==backing.get());
  const int reads=windows.reads;
  CHECK(windows.materializeHost()&&windows.reads==reads);
  const SourceImage src = makeScene(613, 421);
  EngineSession es;
  for (const Case& c : cases()) {
    Image8 ref, got;
    ref = render8(c.p, cam(), nullptr, src);  // the one-shot engine render (a private session); the golden corpus pins the pixels themselves
    CHECK(exactRender(es, c.p, src, ExecMode::Whole, 0, got));
    const bool same = ref.width == got.width && ref.height == got.height && ref.data == got.data;
    std::printf("  %-18s whole (session) vs one-shot render: %s\n", c.name, same ? "byte-identical" : "DIFFERENT");
    CHECK(same);
  }
}

// ---- tiles: tile invariance + halo conformance -----------------------------------------------------------------------------
void tilesImpl(bool smallRun) {
  const SourceImage small = smallRun ? makeScene(211, 157) : makeScene(701, 523);  // sizes that are not multiples of the tile or of 4
  EngineSession es;
  for (const Case& c : cases()) {
    Image8 whole;
    CHECK(exactRender(es, c.p, small, ExecMode::Whole, 0, whole));
    for (int tile : smallRun ? std::vector<int>{48, 80} : std::vector<int>{64, 128, 192}) {
      Image8 t;
      ExecStats st;
      EngineSession esT;  // fresh cache: the frame-global solves are accumulated tile by tile (a shared cache would hold the Whole run's)
      CHECK(exactRender(esT, c.p, small, ExecMode::TiledExport, tile, t, &st));
      ExecStats st2;
      Image8 t2;
      CHECK(exactRender(esT, c.p, small, ExecMode::TiledExport, tile, t2, &st2));  // second run: solves come from the cache
      CHECK(t2.data == t.data);
      if (st2.sweeps >= st.sweeps && st.sweeps > 1) {
        std::printf("  cached solves did not remove sweeps (%d -> %d)\n", st.sweeps, st2.sweeps);
        ++g_failures;
      }
      const Cmp m = compare(whole, t);
      std::printf("  %-18s tile %3d: %2d tiles %d sweeps  dE mean %.5f max %.3f  max code %d  differing %.4f%%\n", c.name, tile,
                  st.tiles, st.sweeps, m.meanDE, m.maxDE, m.maxCode, m.total ? 100.0 * double(m.differing) / double(m.total) : 0.0);
      CHECK(m.meanDE < 0.01);
      CHECK(m.maxCode <= 1);
    }
  }
  // a larger radii scale (a 3.4 MP frame: scale 1.1 -> halos of tens of pixels), all stages together; the small run uses a 0.9 MP frame
  const SourceImage big = smallRun ? makeScene(1101, 799, true, 9) : makeScene(2301, 1499, true, 9);
  EditParams p = cases().back().p;
  p.rotate = 0;
  Image8 whole, t;
  CHECK(exactRender(es, p, big, ExecMode::Whole, 0, whole));
  ExecStats st;
  EngineSession esT;
  CHECK(exactRender(esT, p, big, ExecMode::TiledExport, 512, t, &st));
  const Cmp m = compare(whole, t);
  std::printf("  big all-stages     tile 512: %d tiles %d sweeps  dE mean %.5f max %.3f  max code %d\n", st.tiles, st.sweeps,
              m.meanDE, m.maxDE, m.maxCode);
  CHECK(m.meanDE < 0.01);
  CHECK(m.maxCode <= 1);
  // no stage at all: tile boundaries are invisible by construction
  EditParams q = withBase();
  Image8 w2, t2;
  CHECK(exactRender(es, q, big, ExecMode::Whole, 0, w2));
  CHECK(exactRender(es, q, big, ExecMode::TiledExport, 256, t2));
  CHECK(w2.data == t2.data);
}
void testTiles() { tilesImpl(false); }
// tile invariance and halo conformance of every stage on a small frame (several tiles each side, sizes off the tile grid): in the default run
void testTilesSmall() { tilesImpl(true); }

// ---- plan ----------------------------------------------------------------------------------------------------------------------
Graph graphFor(const EditParams& p, const SourceImage& src, bool exact, engine::point::CpuFrame** fkOut, std::unique_ptr<engine::point::CpuFrame>& hold,
               std::unique_ptr<engine::point::Params>& rh, PlanRequest& rq, std::unique_ptr<FrameBlocks>& fbh) {
  rh = std::make_unique<engine::point::Params>(engine::point::resolve(p, cam(), nullptr));
  FastOptions fo;
  hold = std::make_unique<engine::point::CpuFrame>(*rh, src, nullptr, fo);
  ParamInputs in;
  in.edit = p;
  in.frame.exact = exact;
  in.ctx.srcW = src.linear.width;
  in.ctx.srcH = src.linear.height;
  const ParamSet ps = ParamSet::make(std::move(in));
  fbh = std::make_unique<FrameBlocks>(hold->frameBlocks());
  const FrameView view{&hold->blocks(), fbh.get()};
  Graph g = GraphBuilder::build(ps, view);
  g.computeKeys(ps);
  rq = PlanRequest{};
  rq.frameW = hold->width();
  rq.frameH = hold->height();
  rq.view = view;
  if (fkOut) *fkOut = hold.get();
  return g;
}

void testPlan() {
  const SourceImage src = makeScene(640, 480);
  std::unique_ptr<engine::point::CpuFrame> fk;
  std::unique_ptr<engine::point::Params> rh;
  std::unique_ptr<FrameBlocks> fbh;
  PlanRequest rq;
  const NodeRegistry& reg = NodeRegistry::instance();

  EditParams plain = withBase();
  Graph g = graphFor(plain, src, true, nullptr, fk, rh, rq, fbh);
  Plan p = Planner::plan(g, rq, nullptr);
  CHECK(!p.unsupported);
  CHECK(p.sweeps() == 1);
  CHECK(p.stages.back().groups.size() == 1);  // nothing between the head chain and the 8-bit sink
  CHECK(reg.desc(g.nodes()[p.sink].type).footprint == Footprint::Sink);
  CHECK(p.stages.back().tiles.size() == 1 && p.stages.back().halo.x == 0);
  for (NodeId id : p.stages.back().groups[0].nodes) CHECK(reg.desc(g.nodes()[id].type).fusion == Fusion::Head);
  std::printf("  plain: %d sweep(s), head nodes %zu\n", p.sweeps(), p.stages.back().groups[0].nodes.size());

  EditParams all = cases().back().p;
  g = graphFor(all, src, true, nullptr, fk, rh, rq, fbh);
  p = Planner::plan(g, rq, nullptr);
  // dehaze (airlight) and clarity (guided filter) are frame-global: grid sweep, solve, grid sweep, solve, final sweep
  CHECK(p.sweeps() == 3);
  int solves = 0;
  for (const Stage& s : p.stages) solves += s.kind == StageKind::GlobalSolve;
  CHECK(solves == 2);
  CHECK(p.stages.back().output);
  CHECK(p.stages.back().groups.size() == 1 + 5);  // head + NRLuma, NRChroma, Dehaze, Detail, Grain
  {  // the sweep halo is derived from the window nodes' declared halos (NodeBehaviour::halo over their blocks) + slack, on the 1/4 grid
    int sum = 0;
    for (std::size_t i = 1; i < p.stages.back().groups.size(); ++i) {
      const NodeInstance& n = g.nodes()[p.stages.back().groups[i].nodes[0]];
      const NodeDesc& d = reg.desc(n.type);
      const Halo h = d.behaviour->halo(reg.block(n.type, rq.view));
      CHECK(h.x == p.stages.back().groups[i].halo.x);
      sum += h.x;
    }
    CHECK(p.stages.back().halo.x == (sum + 8 + 3) / 4 * 4);
    // every solve stage names a node that declares one; its accumulation sweep names it too
    for (std::size_t i = 0; i + 1 < p.stages.size(); ++i)
      if (p.stages[i + 1].kind == StageKind::GlobalSolve) {
        CHECK(p.stages[i].accum != Accum::None && p.stages[i].solveNode == p.stages[i + 1].solveNode);
        CHECK(reg.desc(g.nodes()[p.stages[i + 1].solveNode].type).solve != nullptr);
      }
  }
  std::printf("  all stages: %d sweeps, %d solves, final halo %d px, peak %.1f MB (Whole)\n", p.sweeps(), solves,
              p.stages.back().halo.x, double(p.peakCpuBytes) / 1048576.0);

  // a solve that is in the cache disappears from the plan, and so does the sweep that would have produced its grid
  ResultCache cache;
  for (const NodeInstance& n : g.nodes())
    if (n.type == NodeType::Dehaze || n.type == NodeType::Detail) {
      ResultCache::Entry e;
      e.slot = slotOf(n.type);
      e.key = e.family = n.key;
      cache.put(std::move(e));
    }
  p = Planner::plan(g, rq, &cache);
  CHECK(p.sweeps() == 1);
  std::printf("  all stages with cached solves: %d sweep(s)\n", p.sweeps());

  // tiling: the planner picks a tile from the memory budget and the stage halos
  rq.frameW = 9504;
  rq.frameH = 6336;  // 60 MP
  rq.mode = ExecMode::TiledExport;
  rq.memBudget = 500u << 20;
  p = Planner::plan(g, rq, nullptr);
  CHECK(p.grid.tile >= 256 && p.grid.tile % 4 == 0);
  CHECK(p.peakCpuBytes <= (std::size_t(500) << 20) + (std::size_t(100) << 20));  // + the 1/4 grids
  {  // the tiles cover the frame; each work rect is its interior grown by the sweep halo (clipped), each source window is the geometry's input rect
    long covered = 0;
    for (const TileWin& t : p.stages.back().tiles) {
      covered += long(t.interior.x1 - t.interior.x0) * (t.interior.y1 - t.interior.y0);
      CHECK(t.work.x0 == std::max(0, t.interior.x0 - p.stages.back().halo.x) && t.work.x1 == std::min(rq.frameW, t.interior.x1 + p.stages.back().halo.x));
    }
    CHECK(covered == long(rq.frameW) * rq.frameH);
    CHECK(int(p.stages.back().tiles.size()) == p.grid.nx * p.grid.ny);
  }
  std::printf("  60 MP export under 500 MB: tile %d, %dx%d tiles, halo %d px, peak %.0f MB\n", p.grid.tile, p.grid.nx, p.grid.ny,
              p.stages.back().halo.x, double(p.peakCpuBytes) / 1048576.0);
}

// ---- cancel --------------------------------------------------------------------------------------------------------------------
void testCancel() {
  const SourceImage src = makeScene(3000, 2000, true, 3);
  EditParams p = cases().back().p;
  p.rotate = 0;
  EngineSession es;
  Image8 out;
  // Deterministic: the cancel lands after the request took its ticket and before the first tile (no wall-clock involved).
  {
    const engine::point::Params r = engine::point::resolve(p, cam(), nullptr);
    EngineSession::ExactOptions o;
    o.mode = ExecMode::TiledExport;
    o.tile = 512;
    o.beforeExec = [&] { es.cancel(); };
    std::string err;
    CHECK(!es.renderExact(p, r, src, o, out, &err));
    CHECK(err == "cancelled");
    CHECK(es.stats().cancelled == 1);
  }
  // a request submitted after the cancel is unaffected (latest wins)
  // the session still renders, and the result equals a render that was never cancelled
  Image8 a, b;
  CHECK(exactRender(es, p, src, ExecMode::TiledExport, 512, a));
  EngineSession es2;
  CHECK(exactRender(es2, p, src, ExecMode::TiledExport, 512, b));
  CHECK(a.data == b.data);
}

// ---- analysis --------------------------------------------------------------------------------------------------------------
void testAnalysis() {
  const SourceImage src = makeScene(400, 300);
  EditParams a = withBase(), b = a;
  b.crop = "1:1";
  const ToneAnalysis ta = analyzeTone(src, cam(), a), tb = analyzeTone(src, cam(), b);
  CHECK(ta.histogram != tb.histogram);  // the analysis really depends on the crop ...
  EditParams c = a;
  c.vignette = -60.f;
  CHECK(analyzeTone(src, cam(), c).histogram != ta.histogram);  // ... and on the vignette
  // ... so the keys that identify a bake must tell them apart
  const engine::point::Params ra = engine::point::resolve(a, cam(), nullptr);
  const engine::point::Params rb = engine::point::resolve(b, cam(), nullptr);
  const engine::point::Params rc = engine::point::resolve(c, cam(), nullptr);
  CHECK(engine::point::pointKey(ra) != engine::point::pointKey(rb));
  CHECK(engine::point::pointKey(ra) != engine::point::pointKey(rc));
  CHECK(engine::point::colourKey(ra) == engine::point::colourKey(rb));  // the colour lattice does not care
  CHECK(engine::point::colourKey(ra) == engine::point::colourKey(rc));
  // and the graph: the Analysis node declares the keys
  for (int variant : {0, 1}) {
    ParamInputs in;
    in.edit = a;
    in.frame.wantAnalysis = true;
    ParamInputs in2 = in;
    if (variant == 0) in2.edit.crop = "1:1";
    else in2.edit.vignette = -60.f;
    const ParamSet p1 = ParamSet::make(in), p2 = ParamSet::make(in2);
    Graph g1 = GraphBuilder::build(p1, FrameView{}), g2 = GraphBuilder::build(p2, FrameView{});
    g1.computeKeys(p1);
    g2.computeKeys(p2);
    CHECK(g1.find(NodeType::Analysis)->key != g2.find(NodeType::Analysis)->key);
    CHECK(g1.find(NodeType::ColourLattice)->family == g2.find(NodeType::ColourLattice)->family);
  }
}

// ---- the engine's resolved draft consumed by CpuFrame: same pixels, no second resolve --------------------------------
void testResolvedDraft() {
  const SourceImage src = makeScene(256, 192, true, 17);
  EditParams p = withBase();
  const engine::point::Params r = engine::point::resolve(p, cam(), nullptr);
  const std::shared_ptr<const BakedLut> bake = engine::point::bake(r, src, 33);
  FastOptions fo;
  fo.spatial = SpatialQuality::Off;
  const engine::point::Blocks blocks =
      engine::point::resolveFrame(r, src.linear.width, src.linear.height, src.sceneReferred, fo, &src, false);
  engine::point::Blocks sentinel = blocks;
  sentinel.resizeSharpen = 0.37f;  // EngineSession::draftFrame fills this before dispatch; the CPU binding must keep it
  sentinel.spatialScale = 1.234f;

  auto resolved = [](const engine::point::Blocks& b) {
    return engine::point::CpuFrame::Resolved{b, std::shared_ptr<const local::Frame>{}};
  };
  engine::point::CpuFrame consumed(r, src, bake.get(), fo, resolved(sentinel));
  CHECK(consumed.valid());
  CHECK(consumed.blocks().resizeSharpen == 0.37f);
  CHECK(consumed.blocks().spatialScale == 1.234f);

  engine::point::CpuFrame fkResolved(r, src, bake.get(), fo, resolved(blocks));
  engine::point::CpuFrame fkPlain(r, src, bake.get(), fo);
  CHECK(fkResolved.valid() && fkPlain.valid());
  CHECK(fkResolved.width() == fkPlain.width() && fkResolved.height() == fkPlain.height());

  auto render = [&](engine::point::CpuFrame& fk) {
    const FrameBlocks fb = fk.frameBlocks();
    const FrameView view{&fk.blocks(), &fb};
    ParamInputs in;
    in.edit = p;
    in.ctx.srcW = src.linear.width;
    in.ctx.srcH = src.linear.height;
    const ParamSet ps = ParamSet::make(in);
    Graph g = GraphBuilder::build(ps, view);
    g.computeKeys(ps);
    PlanRequest rq;
    rq.frameW = fk.width();
    rq.frameH = fk.height();
    rq.view = view;
    EngineSession es;
    const Plan plan = Planner::plan(g, rq, &es.cache());
    std::vector<std::uint8_t> out(std::size_t(fk.width()) * fk.height() * 4);
    ExecEnv env{fk, g, es.cache(), CancelToken{}, out.data(), 4};
    CHECK(CpuExecutor::run(plan, env) == Status::Ok);
    return out;
  };
  CHECK(render(fkResolved) == render(fkPlain));

  // Production wiring: a 128x96 host image that does not match the 64x48 working source is replaced from the same
  // SourceStore inside renderFull. The graph is built with the frame's resizeSharpen; the CPU binding must keep that
  // specification through the narrow rebind, and produce the same pixels as the correctly pre-shrunk working source.
  const SourceImage full = makeScene(128, 96, true, 29);
  MemorySourceStore store(full);
  const auto geom = ::dapple::resize::geom(full.linear.width, full.linear.height, 64);
  CHECK(geom.dw == 64 && geom.dh == 48);
  SourceImage preShrunk;
  preShrunk.meta = full.meta;
  preShrunk.sceneReferred = full.sceneReferred;
  preShrunk.linear = ImageF(64, 48);
  ImageF band;
  int bandFirst = 0, bandLast = 0;
  for (int y = 0; y < 48; ++y) {
    int first, last;
    ::dapple::resize::rowSpan(geom, y, first, last);
    if (first < bandFirst || last > bandLast) {
      bandFirst = first;
      bandLast = std::min(full.linear.height, std::max(last, first + 64));
      auto rows = store.readRows(bandFirst, bandLast - bandFirst);
      if (!rows) {
        CHECK(false);
        return;
      }
      band = std::move(*rows);
    }
    if (geom.copy)
      std::copy_n(band.row(y - bandFirst), std::size_t(64) * 3, preShrunk.linear.row(y));
    else
      ::dapple::resize::row(geom, y, [&](int row) { return band.row(row - bandFirst); }, preShrunk.linear.row(y));
  }

  struct Output {
    bool ok = false;
    int w = 0, h = 0;
    std::vector<std::uint8_t> rgba;
    Hash128 graph;
    std::string error;
  };
  auto run = [&](const SourceImage* host, float resizeSharpen) {
    EditParams params = withBase();
    params.sharpen = 0.f;
    params.clarity = 0.f;
    params.texture = 0.f;
    engine::point::Params point = engine::point::resolve(params, cam(), nullptr);
    FrameJob job(params, point, cam(), nullptr);
    job.store = &store;
    job.hostWorking = host;
    job.tableGuide = &preShrunk;
    job.source = frameSourceSpec(store, 64, 48, {}, false, 64);
    job.resizeSharpen = resizeSharpen;
    job.cpuOnly = true;
    job.request.bakeSize = 33;
    job.fastOptions.spatial = SpatialQuality::Full;
    EngineSession session;
    FrameResult result;
    Output out;
    out.ok = session.renderFrame(job, result);
    out.graph = session.lastGraph().structureHash();
    if (out.ok && result.rgba && result.w == 64 && result.h == 48) {
      out.w = result.w;
      out.h = result.h;
      out.rgba.assign(result.rgba, result.rgba + std::size_t(result.w) * result.h * 4);
    } else {
      out.ok = false;
      out.error = result.error.empty() ? "downscale frame returned no pixels" : result.error;
    }
    std::free(result.rgba);
    return out;
  };
  const Output mismatch = run(&full, 2.f);
  const Output correct = run(&preShrunk, 2.f);
  const Output none = run(&full, 0.f);
  CHECK(mismatch.ok && correct.ok && none.ok);
  if (!mismatch.ok || !correct.ok || !none.ok) {
    std::printf("  downscale: mismatch='%s' correct='%s' zero='%s'\n", mismatch.error.c_str(), correct.error.c_str(),
                none.error.c_str());
    return;
  }
  CHECK(mismatch.w == 64 && mismatch.h == 48);
  CHECK(correct.w == 64 && correct.h == 48);
  CHECK(mismatch.graph == correct.graph);  // same frame specification / logical graph
  CHECK(mismatch.graph != none.graph);      // the nonzero resizeSharpen adds the Detail stage
  CHECK(mismatch.rgba == correct.rgba);
  CHECK(mismatch.rgba != none.rgba);
}

// ---- bench: the pixel pipeline of the executor (setup + run), medians ---------------
void testBench() {
  struct V {
    const char* name;
    EditParams p;
    SpatialQuality q;
  };
  std::vector<V> vs;
  EditParams a = withBase();
  vs.push_back({"point only (1600x1067)", a, SpatialQuality::Off});
  EditParams b = a;
  b.sharpen = 40.f;
  b.nrColor = 25.f;
  vs.push_back({"default spatial, interactive", b, SpatialQuality::Interactive});
  vs.push_back({"default spatial, final", b, SpatialQuality::Full});
  EditParams c = cases().back().p;
  c.rotate = 0;
  vs.push_back({"all stages, final", c, SpatialQuality::Full});
  EditParams d = a;
  d.crop = "4:5";
  d.straighten = 2.f;
  d.vignette = -30.f;
  vs.push_back({"geometry + vignette", d, SpatialQuality::Off});
  const SourceImage src = makeScene(1600, 1067);
  for (const V& v : vs) {
    const engine::point::Params r = engine::point::resolve(v.p, cam(), nullptr);
    const std::shared_ptr<const BakedLut> bake = engine::point::bake(r, src, 57);
    FastOptions fo;
    fo.spatial = v.q;
    EngineSession es;
    ParamInputs in;
    in.edit = v.p;
    in.ctx.srcW = src.linear.width;
    in.ctx.srcH = src.linear.height;
    const ParamSet ps = ParamSet::make(in);
    std::vector<double> te, ts;
    for (int i = 0; i < 31; ++i) {
      auto t0 = Clock::now();
      engine::point::CpuFrame fk(r, src, bake.get(), fo);
      const FrameBlocks fb = fk.frameBlocks();
      const FrameView view{&fk.blocks(), &fb};
      Graph g = GraphBuilder::build(ps, view);
      g.computeKeys(ps);
      PlanRequest rq;
      rq.frameW = fk.width(), rq.frameH = fk.height();
      rq.view = view;
      const Plan plan = Planner::plan(g, rq, &es.cache());
      if (i > 0) ts.push_back(msSince(t0));
      const int w = fk.width(), h = fk.height();
      std::vector<std::uint8_t> out(std::size_t(w) * h * 4);
      ExecEnv env{fk, g, es.cache(), CancelToken{}, out.data(), 4};
      const Status st = CpuExecutor::run(plan, env);
      const double e = msSince(t0);
      CHECK(st == Status::Ok);
      if (i > 0) te.push_back(e);
    }
    std::sort(ts.begin(), ts.end());
    std::printf("    (setup: engine::point::CpuFrame + graph + keys + plan: median %.3f ms)\n", ts[ts.size() / 2]);
    std::sort(te.begin(), te.end());
    std::printf("  %-32s executor median %6.2f min %6.2f\n", v.name, te[te.size() / 2], te[0]);
  }
}

// ---- export60: a 60 MP synthetic export under a memory budget (not in ctest: needs ~1.5 GB) -------------------------------------
void testExport60() {
#ifdef _WIN32
  auto workingSet = [] {
    PROCESS_MEMORY_COUNTERS pmc{};
    GetProcessMemoryInfo(GetCurrentProcess(), &pmc, sizeof pmc);
    return std::pair<double, double>(double(pmc.WorkingSetSize) / 1048576.0, double(pmc.PeakWorkingSetSize) / 1048576.0);
  };
  const int W = 9504, H = 6336;
  SourceImage src;
  src.sceneReferred = true;
  src.linear = ImageF(W, H);
  for (int y = 0; y < H; ++y)
    for (int x = 0; x < W; ++x) {
      float* p = src.linear.row(y) + 3 * x;
      const float u = float(x) / float(W), v = float(y) / float(H);
      const float n = float(hash32(std::uint32_t(x) * 73856093u ^ std::uint32_t(y) * 19349663u) >> 8) * (1.f / 16777216.f);
      p[0] = (0.05f + 0.9f * u) * (0.9f + 0.2f * n);
      p[1] = (0.04f + 0.7f * (1.f - u) * v) * (0.9f + 0.2f * n);
      p[2] = (0.03f + 0.8f * (1.f - v)) * (0.9f + 0.2f * n);
    }
  EditParams p = cases().back().p;
  p.rotate = 0;
  EngineSession es;
  const engine::point::Params r = engine::point::resolve(p, cam(), nullptr);
  EngineSession::ExactOptions o;
  o.mode = ExecMode::TiledExport;
  o.memBudget = 500u << 20;
  Image8 out;
  std::string err;
  ExecStats st;
  const auto before = workingSet();
  const auto t0 = Clock::now();
  const bool ok = es.renderExact(p, r, src, o, out, &err, &st);
  const double ms = msSince(t0);
  const auto after = workingSet();
  std::printf("  60 MP (%dx%d) all stages, TiledExport: %s in %.1f s, %d tiles %d sweeps\n", W, H, ok ? "ok" : err.c_str(), ms / 1000.0,
              st.tiles, st.sweeps);
  std::printf("  working set before %.0f MB (source 722 MB resident), peak during %.0f MB => added at peak %.0f MB (incl. the %.0f MB RGB8 output)\n",
              before.first, after.second, after.second - before.first, double(out.data.size()) / 1048576.0);
  CHECK(ok);
#else
  std::printf("  (Windows only)\n");
#endif
}

// No-host source preparation: the C layer passes only the canonical store,
// the explicit spec and a bounded guide callback. HDR reads the bounded proxy;
// reshape binds geometry without a GPU-side full download. A CPU fallback
// still reads the same store inside renderFull when execution needs pixels.
void testSourcePreparation() {
  const SourceImage full = makeScene(160, 120, true, 61);
  MemorySourceStore store(full);
  auto guide = std::make_shared<SourceImage>();
  guide->meta = full.meta;
  guide->sceneReferred = full.sceneReferred;
  guide->linear = resizeToLongEdge(full.linear, 80);
  const auto spec = frameSourceSpec(store, 160, 120, RenderRegion{}, false, 80);

  // Host adapters publish the same explicit contract as store-backed jobs.
  {
    EditParams p;
    auto point = engine::point::resolve(p, cam(), nullptr);
    FrameJob host(p, point, full, guide.get(), cam(), nullptr);
    CHECK(host.source.canonicalWidth == 160 && host.source.canonicalHeight == 120);
    CHECK(host.source.workingWidth == 160 && host.source.workingHeight == 120);
    CHECK(host.source.completeWorking && host.source.sceneReferred == full.sceneReferred);
    CHECK(host.source.analysisEdge == 160);
  }


  {
    EditParams p;
    p.hdr = 50.f;
    engine::point::Params point = engine::point::resolve(p, cam(), nullptr);
    FrameJob job(p, point, cam(), nullptr);
    job.store = &store;
    job.tableGuide = guide.get();
    job.proxy = guide.get();
    job.source = spec;
    job.guideProvider = [guide](int) -> Result<std::shared_ptr<SourceImage>> { return guide; };
    job.cpuOnly = true;
    job.request.bakeSize = 33;
    job.fastOptions.spatial = SpatialQuality::Full;
    EngineSession session;
    FrameResult result;
    CHECK(session.renderFrame(job, result));
    CHECK(job.hostWorking == nullptr);  // the bounded proxy was not promoted to the working source
    CHECK(job.ownedHdrProxy != nullptr);
    CHECK(result.rgba != nullptr && result.w == 160 && result.h == 120);
    std::free(result.rgba);
  }
  {
    // Intermediate working extent (>512, < native): exercises the strict
    // two-level area chain and its bounded working-row cache.
    const SourceImage big = makeScene(1600, 1200, true, 62);
    MemorySourceStore bigStore(big);
    auto bigGuide = std::make_shared<SourceImage>();
    bigGuide->meta = big.meta;
    bigGuide->sceneReferred = big.sceneReferred;
    bigGuide->linear = resizeToLongEdge(big.linear, 512);
    EditParams p;
    p.hdr = 30.f;
    engine::point::Params point = engine::point::resolve(p, cam(), nullptr);
    FrameJob job(p, point, cam(), nullptr);
    job.store = &bigStore;
    job.tableGuide = bigGuide.get();
    job.proxy = bigGuide.get();
    job.source = frameSourceSpec(bigStore, 800, 600, RenderRegion{}, false, 512);
    job.guideProvider = [bigGuide](int) -> Result<std::shared_ptr<SourceImage>> { return bigGuide; };
    job.cpuOnly = true;
    job.request.bakeSize = 33;
    job.fastOptions.spatial = SpatialQuality::Full;
    EngineSession session;
    FrameResult result;
    CHECK(session.renderFrame(job, result));
    CHECK(job.hostWorking == nullptr && job.ownedHdrProxy != nullptr);
    CHECK(job.ownedHdrProxy && std::max(job.ownedHdrProxy->linear.width, job.ownedHdrProxy->linear.height) <= 512);
    CHECK(result.rgba != nullptr && result.w == 800 && result.h == 600);
    std::free(result.rgba);
  }
  {
    EditParams p;
    p.reshape.push.push_back(ReshapePush{0.03f, false, {0.31f, 0.5f, 0.35f, 0.5f, 0.40f, 0.5f, 0.45f, 0.5f}});
    engine::point::Params point = engine::point::resolve(p, cam(), nullptr);
    FrameJob job(p, point, cam(), nullptr);
    job.store = &store;
    job.tableGuide = guide.get();
    job.proxy = guide.get();
    job.source = spec;
    job.guideProvider = [guide](int) -> Result<std::shared_ptr<SourceImage>> { return guide; };
    job.cpuOnly = true;
    job.request.bakeSize = 33;
    job.fastOptions.spatial = SpatialQuality::Full;
    CHECK(job.params.reshape.active());
    CHECK(point::resolveFrame(point, 160, 120, true, job.fastOptions, nullptr, false).warp.field != nullptr);
    EngineSession session;
    FrameResult result;
    CHECK(session.renderFrame(job, result));
    CHECK(job.ownedWorking == nullptr && job.hostWorking == nullptr);  // no GPU-side full download
    CHECK(result.rgba != nullptr && result.w == 160 && result.h == 120);
    EditParams plain = p;
    plain.reshape = ReshapeParams{};
    engine::point::Params plainPoint = engine::point::resolve(plain, cam(), nullptr);
    FrameJob plainJob(plain, plainPoint, cam(), nullptr);
    plainJob.store = &store; plainJob.tableGuide = guide.get(); plainJob.proxy = guide.get();
    plainJob.source = spec;
    plainJob.guideProvider = [guide](int) -> Result<std::shared_ptr<SourceImage>> { return guide; };
    plainJob.cpuOnly = true; plainJob.request.bakeSize = 33; plainJob.fastOptions.spatial = SpatialQuality::Full;
    FrameResult plainResult;
    CHECK(!plain.reshape.active());
    CHECK(session.renderFrame(plainJob, plainResult));
    std::size_t differing = 0;
    if (result.rgba && plainResult.rgba)
      for (std::size_t i = 0; i < std::size_t(160) * 120 * 4; ++i)
        differing += result.rgba[i] != plainResult.rgba[i];
    CHECK(plainResult.rgba != nullptr && result.rgba != nullptr && differing != 0);
    std::free(plainResult.rgba);
    std::free(result.rgba);
  }
}

}  // namespace

int main(int argc, char** argv) {
  struct T {
    const char* id;
    void (*fn)();
  };
  const T tests[] = {{"whole", testWhole}, {"tiles", testTiles}, {"tiles_small", testTilesSmall}, {"plan", testPlan}, {"cancel", testCancel}, {"analysis", testAnalysis}, {"resolved", testResolvedDraft}, {"sourceprep", testSourcePreparation}, {"bench", testBench}, {"export60", testExport60}};
  if (argc >= 2 && std::string(argv[1]) == "--list") {
    for (const T& t : tests) std::printf("%s\n", t.id);
    return 0;
  }
  bool ran = false;
  for (const T& t : tests) {
    if (argc >= 2 && std::string(argv[1]) != t.id) continue;
    ran = true;
    std::printf("[%s]\n", t.id);
    const int before = g_failures;
    t.fn();
    std::printf("[%s] %s\n", t.id, g_failures == before ? "ok" : "FAILED");
  }
  if (!ran) {
    std::fprintf(stderr, "unknown test id\n");
    return 2;
  }
  return g_failures ? 1 : 0;
}
