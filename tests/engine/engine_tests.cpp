// Engine tests, stage (a) of docs/engine/pipeline-architecture.md section 10.2:
//   a1: hashing, registry, graph validation, graph snapshots, key-level declaration conformance
//   a3: table-node output conformance (equal key => bit-identical output), ResultCache, lattice-reuse counts on the
//       edit-bench drag sequences (engine vs the old bakes[3]), planner / graph overhead micro-benchmark
//
//   dapple_engine_tests <id>      ids: hash registry validate snapshots keys conformance cache reuse overhead
//   DAPPLE_UPDATE_SNAPSHOTS=1     rewrites tests/engine/graph_snapshots.txt
//
// The C API is compiled into the executable (like dapple_film_tests): process singletons.
#include "../deterministic.h"
#include "../../core/src/capi/session.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstring>
#include <cstdio>
#include <fstream>
#include <map>
#include <set>
#include <sstream>
#include <thread>

#include "src/params/edit_params_fields.h"
#include "engine/exec/engine_session.h"
#include "engine/graph/graph.h"
#include "engine/nodes/film/film_node_internal.h"
#include "src/support/parallel.h"

namespace {

using namespace dapple;
using namespace dapple::engine;
namespace fs = std::filesystem;
using capi::cameras;
using capi::loadLut;

int g_failures = 0;
#define CHECK(cond)                                                                   \
  do {                                                                                \
    if (!(cond)) {                                                                    \
      std::printf("  CHECK FAILED %s:%d: %s\n", __FILE__, __LINE__, #cond);           \
      ++g_failures;                                                                   \
    }                                                                                 \
  } while (0)

using Clock = std::chrono::steady_clock;
double msSince(Clock::time_point t0) { return std::chrono::duration<double, std::milli>(Clock::now() - t0).count(); }

std::shared_ptr<const film::FilmLibrary> g_lib;
bool loadFilm() {
  const fs::path pack = fs::path(DAPPLE_SOURCE_DIR) / "core" / "data" / "film" / "dapple.dfp";
  if (!fs::exists(pack)) return false;
  const std::string ps = pack.string();
  if (dapple_film_load_pack(ps.c_str()) != DAPPLE_OK) return false;
  g_lib = film::defaultLibrary();
  return g_lib != nullptr;
}

// ---- synthetic input -------------------------------------------------------------------------------------------------------
std::uint32_t hash32(std::uint32_t x) {
  x ^= x >> 16;
  x *= 0x7feb352dU;
  x ^= x >> 15;
  x *= 0x846ca68bU;
  x ^= x >> 16;
  return x;
}
SourceImage makeScene(int w, int h, bool scene, std::uint32_t seed = 5) {
  SourceImage s;
  s.sceneReferred = scene;
  s.linear = ImageF(w, h);
  for (int y = 0; y < h; ++y)
    for (int x = 0; x < w; ++x) {
      const float u = float(x) / float(w - 1), v = float(y) / float(h - 1);
      float* p = s.linear.row(y) + 3 * x;
      const float n = float(hash32(seed * 7919u + std::uint32_t(x) * 73856093u ^ std::uint32_t(y) * 19349663u) >> 8) * (1.f / 16777216.f);
      p[0] = (0.05f + 0.95f * u * (1.f - 0.4f * v)) * (0.9f + 0.2f * n);
      p[1] = (0.04f + 0.7f * (1.f - u) * v + 0.15f * u) * (0.9f + 0.2f * n);
      p[2] = (0.03f + 0.8f * (1.f - v) * (1.f - 0.5f * u)) * (0.9f + 0.2f * n);
      if ((u - 0.7f) * (u - 0.7f) + (v - 0.3f) * (v - 0.3f) < 0.01f) p[0] = 2.2f, p[1] = 1.9f, p[2] = 1.5f;
      if (!scene)
        for (int c = 0; c < 3; ++c) p[c] = std::min(p[c], 1.f);
    }
  return s;
}

const CameraProfile& camA() { return cameras().resolve("SONY", "ILCE-7M4"); }
const CameraProfile& camB() { return cameras().resolve("Canon", "EOS R5"); }

std::string writeCube() {
  // one file per process: parallel test processes (ctest -j) used to rewrite the same path while another read it (torn LUT -> a lut/interactive hash mismatch under load)
  static const fs::path p = fs::temp_directory_path() / ("dapple_engine_test_" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()) + "_" + std::to_string(reinterpret_cast<std::uintptr_t>(&p)) + ".cube");
  static const struct Cleanup {
    ~Cleanup() {
      std::error_code ec;
      fs::remove(p, ec);
    }
  } cleanup;
  std::ofstream f(p);
  f << "TITLE \"t\"\nLUT_3D_SIZE 4\n";
  for (int b = 0; b < 4; ++b)
    for (int g = 0; g < 4; ++g)
      for (int r = 0; r < 4; ++r) {
        const float rr = float(r) / 3.f, gg = float(g) / 3.f, bb = float(b) / 3.f;
        f << rr * 0.9f + 0.05f * gg << " " << gg * 0.95f + 0.04f * bb << " " << bb * 0.85f + 0.1f * rr << "\n";
      }
  return p.string();
}

EditParams edit0() {
  EditParams p;
  p.exposure = 0.3f;
  p.contrast = 10.f;
  p.highlights = -25.f;
  p.shadows = 20.f;
  p.whites = 5.f;
  p.blacks = -5.f;
  p.saturation = 6.f;
  p.vibrance = 10.f;
  return p;
}

ParamInputs inputs(const EditParams& e, bool interactive, bool analysis, bool fast = false) {
  ParamInputs in;
  in.edit = e;
  in.frame.interactive = interactive;
  in.frame.wantAnalysis = analysis;
  in.frame.fastAnalysis = fast;
  in.frame.bakeSize = interactive ? 57 : 65;
  in.frame.longEdge = 1080;
  in.ctx.sourceId = 1;
  in.ctx.sceneReferred = true;
  in.ctx.hasProxy = true;
  in.ctx.cameraId = camA().id;
  in.ctx.filmLib = g_lib.get();
  in.ctx.srcW = 640;
  in.ctx.srcH = 427;
  return in;
}

// ---- hash / registry / validation -----------------------------------------------------------------------------------------
void testHash() {
  Hasher a, b;
  a.f32(0.f);
  b.f32(-0.f);
  CHECK(a.finish() == b.finish());  // -0 -> +0
  Hasher c, d;
  c.f32(std::nanf("1"));
  d.f32(std::nanf("2"));
  CHECK(c.finish() == d.finish());  // one canonical NaN
  Hasher e;
  e.f32(1.f);
  Hasher f;
  f.f32(1.0000001f);
  CHECK(e.finish() != f.finish());
  // lanes are independent and no collisions over a structured set
  std::set<std::pair<std::uint64_t, std::uint64_t>> seen;
  std::set<std::uint64_t> laneA, laneB;
  for (int i = 0; i < 200000; ++i) {
    Hasher h;
    h.i32(i);
    h.f32(float(i) * 0.001f);
    h.str(i % 7 ? "abc" : "abd");
    const Hash128 k = h.finish();
    seen.insert({k.a, k.b});
    laneA.insert(k.a);
    laneB.insert(k.b);
  }
  CHECK(seen.size() == 200000);
  CHECK(laneA.size() == 200000 && laneB.size() == 200000);
  // order and boundaries matter
  Hasher s1, s2;
  s1.str("ab");
  s1.str("c");
  s2.str("a");
  s2.str("bc");
  CHECK(s1.finish() != s2.finish());
  std::printf("  hash ok: 200000 structured keys, no 64-bit lane collision\n");
}

void testRegistry() {
  const ParamRegistry& P = ParamRegistry::instance();
  const NodeRegistry& N = NodeRegistry::instance();
  std::set<std::string> names;
  for (std::size_t k = 0; k < P.size(); ++k) CHECK(names.insert(P.info(ParamKey(k)).name).second);
  CHECK(P.size() >= paramFields().size());
  for (const ParamField& f : paramFields()) CHECK(P.find(f.key) != kNoKey);  // every slider has a key
  // every key is declared by at least one node (otherwise it cannot influence any cache key)
  ParamMask used;
  for (int t = 0; t < kNodeTypeCount; ++t) {
    const NodeDesc& d = N.desc(NodeType(t));
    CHECK(d.name && d.name[0]);
    CHECK(d.type == NodeType(t));
    used.add(d.deps);
    for (std::size_t k = 0; k < kMaxKeys; ++k) CHECK(!d.deps.bits.test(k) || k < P.size());
    if (d.orderKey != kNoKey) used.add(d.orderKey);
  }
  std::string unused;
  for (std::size_t k = 0; k < P.size(); ++k)
    if (!used.bits.test(k) && P.info(ParamKey(k)).name != "ctx.activeParam") unused += P.info(ParamKey(k)).name + " ";
  std::printf("  %zu ParamKeys (%zu sliders), %d node types; keys no node declares: %s\n", P.size(), paramFields().size(),
              kNodeTypeCount, unused.empty() ? "(none)" : unused.c_str());
  // Keys no node declares itself, each covered elsewhere: lutPath by ctx.lutIdentity (the loaded LUT); film_shoot / film_print / film_latitude
  // by ctx.filmKeyEv / ctx.filmPrintEv (the C layer's film match resolves them); ctx.wantAnalysis / ctx.exact / ctx.wantOverflow select the
  // wiring (which nodes exist), not what a node computes. (The deleted AssembledBake super-node declared every key.)
  CHECK(unused == "film_shoot film_print film_latitude lutPath ctx.wantAnalysis ctx.exact ctx.wantOverflow ");
  // ParamSet hashing: equal inputs -> equal hashes, a change moves exactly that key
  const ParamSet a = ParamSet::make(inputs(edit0(), false, false));
  const ParamSet b = ParamSet::make(inputs(edit0(), false, false));
  for (std::size_t k = 0; k < P.size(); ++k) CHECK(a.hash(ParamKey(k)) == b.hash(ParamKey(k)));
  EditParams e = edit0();
  e.clarity = 12.f;
  const ParamSet c = ParamSet::make(inputs(e, false, false));
  int moved = 0;
  for (std::size_t k = 0; k < P.size(); ++k) moved += a.hash(ParamKey(k)) != c.hash(ParamKey(k));
  CHECK(moved == 1);
  CHECK(a.hash(ParamKey(P.mustFind("clarity"))) != c.hash(ParamKey(P.mustFind("clarity"))));
  // the palette point only counts when the palette is used
  EditParams p1 = edit0(), p2 = edit0();
  p2.paletteX = 0.2f;
  CHECK(ParamSet::make(inputs(p1, 0, 0)).hash(P.mustFind("palette")) == ParamSet::make(inputs(p2, 0, 0)).hash(P.mustFind("palette")));
}

void testValidate() {
  const NodeRegistry& N = NodeRegistry::instance();
  auto displayChain = [](Graph& g, NodeId src) {  // Source -> Resize -> Gain -> ToneColourExact: a display-referred image
    const NodeId r = g.add(NodeType::Resize, {Edge{src}});
    return g.add(NodeType::ToneColourExact, {Edge{g.add(NodeType::Gain, {Edge{r}})}});
  };
  {
    Graph g;
    const NodeId s = g.add(NodeType::Source);
    const NodeId r = g.add(NodeType::Pack8, {Edge{displayChain(g, s)}});
    g.markOutput(r, OutputRole::Frame);
    CHECK(g.validate(N).ok);
  }
  {  // dead node
    Graph g;
    const NodeId s = g.add(NodeType::Source);
    g.add(NodeType::ColourLattice);
    const NodeId r = g.add(NodeType::Pack8, {Edge{displayChain(g, s)}});
    g.markOutput(r, OutputRole::Frame);
    const auto v = g.validate(N);
    CHECK(!v.ok && v.error.find("dead node") != std::string::npos);
  }
  {  // wrong input count
    Graph g;
    const NodeId r = g.add(NodeType::Pack8);
    g.markOutput(r, OutputRole::Frame);
    CHECK(!g.validate(N).ok);
  }
  {  // domain: a Table where an Image is required
    Graph g;
    const NodeId l = g.add(NodeType::ColourLattice);
    const NodeId r = g.add(NodeType::Pack8, {Edge{l}});
    g.markOutput(r, OutputRole::Frame);
    const auto v = g.validate(N);
    CHECK(!v.ok && v.error.find("domain") != std::string::npos);
  }
  {  // colour space: scene-linear pixels where display-encoded ones are required (Gain straight into the 8-bit pack)
    Graph g;
    const NodeId s = g.add(NodeType::Source);
    const NodeId gain = g.add(NodeType::Gain, {Edge{g.add(NodeType::Resize, {Edge{s}})}});
    const NodeId r = g.add(NodeType::Pack8, {Edge{gain}});
    g.markOutput(r, OutputRole::Frame);
    const auto v = g.validate(N);
    CHECK(!v.ok && v.error.find("colour space") != std::string::npos);
  }
  {  // a pass-through node carries its input's space: Vignette after Gain is still scene-linear and the pack refuses it
    Graph g;
    const NodeId s = g.add(NodeType::Source);
    const NodeId gain = g.add(NodeType::Gain, {Edge{g.add(NodeType::Resize, {Edge{s}})}});
    const NodeId v0 = g.add(NodeType::Vignette, {Edge{gain}});
    g.markOutput(g.add(NodeType::Pack8, {Edge{v0}}), OutputRole::Frame);
    CHECK(!g.validate(N).ok);
  }
  {  // cycle / order
    Graph g;
    const NodeId s = g.add(NodeType::Source);
    const NodeId a = g.add(NodeType::Resize, {Edge{s}});
    g.add(NodeType::Resize, {Edge{a + 5}});
    g.markOutput(a, OutputRole::Frame);
    CHECK(!g.validate(N).ok);
  }
  {  // no output
    Graph g;
    g.add(NodeType::Source);
    CHECK(!g.validate(N).ok);
  }
  // structure hash: parameter values do not move it, wiring does
  const ParamSet a = ParamSet::make(inputs(edit0(), true, true, true));
  EditParams e2 = edit0();
  e2.exposure = 1.2f;
  const ParamSet b = ParamSet::make(inputs(e2, true, true, true));
  const FrameView none;
  CHECK(GraphBuilder::build(a, none).structureHash() == GraphBuilder::build(b, none).structureHash());
  EditParams e3 = edit0();
  e3.toneStrength = 50.f;
  const ParamSet c = ParamSet::make(inputs(e3, true, true, true));
  CHECK(GraphBuilder::build(a, none).structureHash() != GraphBuilder::build(c, none).structureHash());
}

// ---- graph snapshots --------------------------------------------------------------------------------------------------------
struct GScenario {
  std::string name;
  ParamInputs in;
  bool film = false;
};

std::vector<GScenario> graphScenarios() {
  std::vector<GScenario> v;
  auto add = [&](const std::string& n, ParamInputs in, bool film = false) { v.push_back({n, std::move(in), film}); };
  add("default_final", inputs(EditParams{}, false, false));
  add("final_analysis", inputs(edit0(), false, true));
  add("interactive", inputs(edit0(), true, false, true));
  add("interactive_analysis_fast", inputs(edit0(), true, true, true));
  {
    EditParams e = edit0();
    e.toneStrength = 60.f;
    e.toneTarget = "low-long";
    add("tone_move_interactive", inputs(e, true, true, true));
    add("tone_move_final", inputs(e, false, true, false));
  }
  {
    ParamInputs in = inputs(edit0(), false, true);
    in.frame.exact = true;
    add("exact", in);
  }
  {
    ParamInputs in = inputs(edit0(), false, false);
    in.frame.wantOverflow = true;
    add("overflow_gpu", in);
  }
  {
    EditParams e = edit0();
    e.crop = "4:5";
    e.straighten = 3.f;
    e.vignette = -25.f;
    add("geometry_vignette", inputs(e, false, false));
  }
  {
    ParamInputs in = inputs(edit0(), false, false);
    in.frame.region[0] = 0.2f; in.frame.region[1] = 0.1f; in.frame.region[2] = 0.7f; in.frame.region[3] = 0.6f;
    in.frame.regionLongEdge = 640;
    add("region", in);
  }
  {
    EditParams e = edit0();
    e.clarity = 30.f; e.texture = 20.f; e.dehaze = 15.f; e.nrLuma = 25.f; e.nrColor = 30.f; e.sharpen = 60.f; e.grain = 20.f;
    add("detail_all_final", inputs(e, false, false));
    add("detail_all_interactive", inputs(e, true, false, true));
    ParamInputs in = inputs(e, true, false, true);
    in.frame.noise = false;
    add("detail_interactive_no_noise", in);
    ParamInputs g = inputs(e, true, false, true);
    g.frame.activeParam = "grain";
    add("grain_dragged_interactive", g);
  }
  {
    ParamInputs in = inputs(edit0(), false, false);
    in.ctx.sceneReferred = false;
    add("jpeg_source", in);
  }
  for (float strength : {100.f, 50.f, 0.f}) {
    EditParams e = edit0();
    e.filmStock = "kodak_portra_400";
    e.filmStrength = strength;
    e.clarity = 20.f;
    add("film_strength_" + std::to_string(int(strength)), inputs(e, false, true), true);
  }
  return v;
}

// The point blocks of a scenario (what the renderer resolves: spatial after quality / region, geometry, vignette)
FastOptions optsFor(const ParamSet& ps) {
  const FrameRequest& f = ps.frame();
  FastOptions fo;
  fo.spatial = f.interactive ? SpatialQuality::Interactive : SpatialQuality::Full;
  fo.noise = f.noise;
  if (f.region[2] > f.region[0]) {
    fo.region.x0 = f.region[0]; fo.region.y0 = f.region[1]; fo.region.x1 = f.region[2]; fo.region.y1 = f.region[3];
    fo.region.outLongEdge = f.regionLongEdge;
  }
  return fo;
}
point::Blocks planFor(const ParamSet& ps) {
  engine::point::Params r = engine::point::resolve(ps.edit(), camA(), nullptr);
  return engine::point::resolveFrame(r, ps.ctx().srcW, ps.ctx().srcH, ps.ctx().sceneReferred, optsFor(ps));
}
// the resolved blocks of the migrated node families for the same frame
FrameBlocks blocksFor(const ParamSet& ps, const point::Blocks& plan) {
  return resolveFrameBlocks(ps.edit(), point::facts(plan, optsFor(ps), ps.ctx().sceneReferred), {nullptr, plan.warp.field.get()});
}

std::string snapshotText(bool haveFilm) {
  std::string out;
  for (GScenario& s : graphScenarios()) {
    if (s.film && !haveFilm) continue;
    const ParamSet ps = ParamSet::make(s.in);
    const point::Blocks plan = planFor(ps);
    const FrameBlocks fb = blocksFor(ps, plan);
    {
      Graph g = GraphBuilder::build(ps, FrameView{&plan, &fb});
      const auto v = g.validate();
      if (!v.ok) {
        std::printf("  scenario %s invalid: %s\n", s.name.c_str(), v.error.c_str());
        ++g_failures;
      }
      out += "== " + s.name + "\n" + g.dump(false);
    }
  }
  return out;
}

void testSnapshots() {
  const bool haveFilm = g_lib != nullptr;
  const std::string got = snapshotText(haveFilm);
  const fs::path file = fs::path(DAPPLE_SOURCE_DIR) / "tests" / "engine" / "graph_snapshots.txt";
  if (std::getenv("DAPPLE_UPDATE_SNAPSHOTS")) {
    std::ofstream(file, std::ios::binary) << got;
    std::printf("  snapshots written: %s (%zu bytes)\n", file.string().c_str(), got.size());
    return;
  }
  std::ifstream f(file, std::ios::binary);
  std::stringstream ss;
  ss << f.rdbuf();
  const std::string want = ss.str();
  if (want.empty()) {
    std::printf("  snapshot file missing: %s\n", file.string().c_str());
    ++g_failures;
    return;
  }
  // compare per scenario so that a mismatch names it; scenarios absent on this machine (no film pack) are skipped
  auto split = [](const std::string& t) {
    std::map<std::string, std::string> m;
    std::string cur, name;
    std::istringstream is(t);
    std::string line;
    while (std::getline(is, line)) {
      if (!line.empty() && line.back() == '\r') line.pop_back();
      if (line.rfind("== ", 0) == 0) {
        if (!name.empty()) m[name] = cur;
        name = line.substr(3);
        cur.clear();
      } else {
        cur += line + "\n";
      }
    }
    if (!name.empty()) m[name] = cur;
    return m;
  };
  const auto G = split(got), W = split(want);
  int compared = 0;
  for (const auto& [name, text] : G) {
    const auto it = W.find(name);
    if (it == W.end()) {
      std::printf("  snapshot missing for %s\n", name.c_str());
      ++g_failures;
    } else if (it->second != text) {
      std::printf("  SNAPSHOT MISMATCH %s\n--- want\n%s--- got\n%s", name.c_str(), it->second.c_str(), text.c_str());
      ++g_failures;
    } else {
      ++compared;
    }
  }
  std::printf("  %d graph snapshots match (%zu in file)\n", compared, W.size());
}

// ---- key-level declaration conformance -----------------------------------------------------------------------------------------
// For every node of every scenario graph and every ParamKey that can be varied: the node's content key changes only if
// the key is declared by the node or by one of its keyed ancestors, or the wiring of the node changed; and a key the node
// declares itself does change it.
void collectEffective(const Graph& g, const NodeRegistry& N, NodeId id, ParamMask& m) {
  const NodeInstance& n = g.nodes()[id];
  const NodeDesc& d = N.desc(n.type);
  m.add(d.deps);
  if (d.orderKey != kNoKey) m.add(d.orderKey);
  for (const Edge& e : n.in)
    if (e.keyed) collectEffective(g, N, e.from, m);
}

// shape of the keyed ancestor closure (types and wiring): equal shapes mean a key can only move through parameters
std::string wiring(const Graph& g, const NodeInstance& n) {
  std::string s = std::string("(") + NodeRegistry::name(n.type) + ":";
  for (const Edge& e : n.in) s += (e.keyed ? "+" : "~") + (e.keyed ? wiring(g, g.nodes()[e.from]) : std::string(NodeRegistry::name(g.nodes()[e.from].type))) + ",";
  return s + ")";
}

void testKeys() {
  const ParamRegistry& P = ParamRegistry::instance();
  const NodeRegistry& N = NodeRegistry::instance();
  long checked = 0, declaredChecked = 0;
  for (GScenario& s : graphScenarios()) {
    const ParamSet base = ParamSet::make(s.in);
    const point::Blocks plan = planFor(base);
    const FrameBlocks fb = blocksFor(base, plan);
    {
      Graph g0 = GraphBuilder::build(base, FrameView{&plan, &fb});
      g0.computeKeys(base);
      for (std::size_t k = 0; k < P.size(); ++k)
        for (int variant = 0; variant < 2; ++variant) {
          ParamInputs in2 = s.in;
          if (!P.perturb(ParamKey(k), in2, variant)) continue;
          const ParamSet ps2 = ParamSet::make(in2);
          Graph g1 = GraphBuilder::build(ps2, FrameView{&plan, &fb});
          g1.computeKeys(ps2);
          if (ps2.hash(ParamKey(k)) == base.hash(ParamKey(k))) continue;  // value did not actually change
          ParamMask moved;  // the key itself and every derived key that moved with it (film flags, quality)
          for (std::size_t q = 0; q < P.size(); ++q)
            if (ps2.hash(ParamKey(q)) != base.hash(ParamKey(q))) moved.add(ParamKey(q));
          for (const NodeInstance& n : g0.nodes()) {
            const NodeInstance* m = g1.find(n.type);
            if (!m) continue;
            ParamMask eff;
            collectEffective(g0, N, n.id, eff);
            const bool same = wiring(g0, n) == wiring(g1, *m);
            const bool changed = n.key != m->key;
            ++checked;
            if (changed && same && (eff.bits & moved.bits).none()) {
              std::printf("  UNDECLARED INFLUENCE %s: %s moved the key of %s\n", s.name.c_str(), P.info(ParamKey(k)).name.c_str(), NodeRegistry::name(n.type));
              ++g_failures;
            }
            const NodeDesc& dn = N.desc(n.type);
            if (same && (dn.deps.has(ParamKey(k)) || dn.orderKey == ParamKey(k)) && !changed) {
              std::printf("  DECLARED BUT INERT %s: %s did not move the key of %s\n", s.name.c_str(), P.info(ParamKey(k)).name.c_str(), NodeRegistry::name(n.type));
              ++g_failures;
            }
            declaredChecked += (dn.deps.has(ParamKey(k)) && same);
          }
        }
    }
  }
  std::printf("  key-level conformance: %ld (node, key, variant) checks, %ld on declared keys\n", checked, declaredChecked);
}

// ---- table-node output conformance ----------------------------------------------------------------------------------------------
std::vector<float> flat(const ToneAnalysis& a) {
  std::vector<float> v = a.histogram;
  v.push_back(a.p5);
  v.push_back(a.p50);
  v.push_back(a.p95);
  v.push_back(a.distance);
  v.push_back(a.margin);
  for (char c : a.key + "|" + a.range + "|" + a.nearest) v.push_back(float(c));
  return v;
}
std::vector<float> flat(const engine::point::TonePre& p) {
  std::vector<float> v = flat(p.analysis);
  v.push_back(p.has ? 1.f : 0.f);
  v.push_back(float(p.toneMove.size()));
  v.insert(v.end(), p.toneMove.begin(), p.toneMove.end());
  return v;
}
std::vector<float> flat(const ToneTableOut& t) {
  std::vector<float> v = t.tone;
  v.push_back(float(t.toneMove.size()));
  v.insert(v.end(), t.toneMove.begin(), t.toneMove.end());
  return v;
}

struct Baseline {
  std::string name;
  ParamInputs in;
  bool useLut = false;
  bool scene = true;
};

struct TableRun {
  std::map<NodeType, std::pair<Hash128, std::vector<float>>> nodes;
};

TableRun runTables(const ParamInputs& in0, const NodeRegistry& reg, const SourceImage& srcScene, const SourceImage& srcJpeg,
                   const Lut3D* lut, const CameraProfile& cam) {
  ParamInputs in = in0;
  in.ctx.lutIdentity = lut ? std::uintptr_t(lut->contentId()) : 0;
  in.ctx.cameraId = cam.id;
  const ParamSet ps = ParamSet::make(in);
  Graph g = GraphBuilder::build(ps, FrameView{});  // the table nodes do not depend on the frame's blocks
  g.computeKeys(ps, reg);
  const int n = std::clamp(ps.frame().bakeSize, 17, 65);
  const TableKeys tk = effectiveTableKeys(g, ps, n);
  const SourceImage& src = ps.ctx().sceneReferred ? srcScene : srcJpeg;
  SourceImage proxy;
  proxy.sceneReferred = src.sceneReferred;
  proxy.linear = resizeToLongEdge(src.linear, 256);
  engine::point::Params r = engine::point::resolve(ps.edit(), cam, lut);
  r.toneReach = ps.ctx().toneReach;
  if (ps.ctx().hasProxy) engine::point::setToneProxy(r, &proxy);
  const TableEnv env{r, src};
  TableRun out;
  auto lattice = evalColourLattice(env, n);
  out.nodes[NodeType::ColourLattice] = {tk.lattice, *lattice};
  engine::point::TonePre pre;
  const bool move = ps.edit().toneStrength > 0.f;
  if (tk.hasPre) {
    pre = evalToneAnalysisPre(env, lattice.get(), n, ps.frame().fastAnalysis);
    out.nodes[NodeType::ToneAnalysisPre] = {tk.pre, flat(pre)};
  }
  out.nodes[NodeType::ToneTable] = {tk.tone, flat(evalToneTable(env, (move && tk.hasPre) ? &pre : nullptr))};
  if (tk.hasAnalysis) out.nodes[NodeType::Analysis] = {tk.analysis, flat(evalAnalysis(env, tk.hasPre ? &pre : nullptr))};
  if (tk.hasOverflow) out.nodes[NodeType::LatticeOverflow] = {tk.overflow, evalLatticeOverflow(env, 9, 8.f)};
  return out;
}

struct ConformanceStats {
  long equalKeyChecks = 0, changedKeyChecks = 0, runs = 0, skippedKeys = 0;
  std::vector<std::string> violations;
};

ConformanceStats runConformance(const std::vector<Baseline>& baselines, const NodeRegistry& reg, const Lut3D* lut, int stride = 1, const char* onlyKey = nullptr) {
  const ParamRegistry& P = ParamRegistry::instance();
  const SourceImage scene = makeScene(96, 64, true), jpeg = makeScene(96, 64, false);
  ConformanceStats st;
  for (const Baseline& b : baselines) {
    const Lut3D* bl = b.useLut ? lut : nullptr;
    const TableRun base = runTables(b.in, reg, scene, jpeg, bl, camA());
    ++st.runs;
    auto compare = [&](const TableRun& other, const std::string& what) {
      for (const auto& [type, kv] : base.nodes) {
        const auto it = other.nodes.find(type);
        if (it == other.nodes.end()) continue;
        if (kv.first == it->second.first) {
          ++st.equalKeyChecks;
          const auto& a = kv.second;
          const auto& c = it->second.second;
          if (a.size() != c.size() || std::memcmp(a.data(), c.data(), a.size() * 4) != 0)
            st.violations.push_back(b.name + ": " + what + " changed the output of " + NodeRegistry::name(type) + " but not its key");
        } else {
          ++st.changedKeyChecks;
        }
      }
    };
    for (std::size_t k = 0; k < P.size(); ++k) {
      if ((onlyKey ? P.info(ParamKey(k)).name != onlyKey : int(k) % stride != 0)) continue;  // the small twin perturbs every fourth parameter, a control just the one it drops
      for (int variant = 0; variant < 2; ++variant) {
        ParamInputs in2 = b.in;
        if (!P.perturb(ParamKey(k), in2, variant)) {
          if (variant == 0) ++st.skippedKeys;
          continue;
        }
        // keys whose perturbation needs a loaded stock: skip when the library is absent
        const TableRun other = runTables(in2, reg, scene, jpeg, bl, camA());
        ++st.runs;
        compare(other, P.info(ParamKey(k)).name);
      }
    }
    {  // the camera cannot be varied through the registry: use a second real profile
      const TableRun other = runTables(b.in, reg, scene, jpeg, bl, camB());
      ++st.runs;
      compare(other, "ctx.camera");
    }
    if (bl) {  // and the LUT identity: the same edit without the LUT
      const TableRun other = runTables(b.in, reg, scene, jpeg, nullptr, camA());
      ++st.runs;
      compare(other, "ctx.lutIdentity");
    }
  }
  return st;
}

std::vector<Baseline> conformanceBaselines() {
  std::vector<Baseline> v;
  auto mk = [&](const char* name, EditParams e, bool interactive, bool analysis, bool fast, bool lut = false, bool overflow = false) {
    ParamInputs in = inputs(e, interactive, analysis, fast);
    in.frame.bakeSize = 17;
    in.frame.wantOverflow = overflow;
    v.push_back({name, in, lut});
  };
  mk("plain_final", edit0(), false, true, false);
  {
    EditParams e = edit0();
    e.toneStrength = 55.f;
    e.toneTarget = "low-long";
    e.gradeShadows = {210.f, 25.f, 0.f};
    e.hsl[kBlue].saturation = 20.f;
    e.look = "warm";
    mk("tone_move_fast", e, true, true, true);
    mk("tone_move_exact", e, false, true, false, false, true);
    mk("tone_move_lut", e, true, true, true, true);
  }
  mk("interactive_fast_analysis", edit0(), true, true, true);
  if (g_lib) {
    EditParams e = edit0();
    e.filmStock = "kodak_portra_400";
    e.filmStrength = 100.f;
    mk("film_only", e, false, true, false);
    e.filmStrength = 50.f;
    mk("film_blend", e, true, true, true);
  }
  {  // the modern rendering family shares the film selector (section 37): its key and its tone table are declared and tested
    EditParams e = edit0();
    e.filmStock = "modern_vivid";
    e.filmStrength = 100.f;
    mk("modern_final", e, false, true, false);
    e.filmStrength = 60.f;
    e.contrast = 12.f;
    mk("modern_fast", e, true, true, true);
  }
  return v;
}

void conformanceImpl(const std::vector<std::string>& only) {
  const NodeRegistry& N = NodeRegistry::instance();
  const std::string cube = writeCube();
  const auto lut = loadLut(cube);
  CHECK(lut != nullptr);
  std::vector<Baseline> baselines = conformanceBaselines();
  if (!only.empty()) {  // a subset (the first, "plain_final", always stays: the negative controls run on it)
    std::vector<Baseline> keep;
    for (const Baseline& b : baselines)
      if (keep.empty() || std::find(only.begin(), only.end(), b.name) != only.end()) keep.push_back(b);
    baselines = keep;
  }
  const auto t0 = Clock::now();
  const ConformanceStats st = runConformance(baselines, N, lut.get(), only.empty() ? 1 : 4);
  // Known deviations (docs/engine/pipeline-architecture.md 10.2, a3 notes). The harness is exact about them: the set of
  // (key, node) pairs must be inside this list, so a new undeclared dependency fails.
  //  - (fixed in a4b) crop / straighten / vignette: the tonal analysis (Renderer::bake -> analyzeTone) renders the proxy WITH
  //    geometry and vignette, and the old pointKey()/colourKey() masked them, so a crop change returned a stale analysis /
  //    tone-class move. The Analysis / ToneAnalysisPre nodes now declare crop, straighten, rotate, flip and vignette and
  //    pointKey() keeps them (colourKey() still masks them: the lattice does not care). They are no longer allowed here.
  //  - ctx.fastAnalysis (interactive lattice analysis vs exact final) is keyed by ToneAnalysisPre / ToneTable / Analysis, so
  //    it is no longer a deviation.
  const std::set<std::pair<std::string, std::string>> known = {};
  std::set<std::pair<std::string, std::string>> seenKnown;
  int knownCount = 0;
  for (const auto& v : st.violations) {
    const auto colon = v.find(": "), chg = v.find(" changed the output of "), but = v.find(" but not its key");
    const std::string key = v.substr(colon + 2, chg - colon - 2), node = v.substr(chg + 23, but - chg - 23);
    if (known.count({key, node})) {
      seenKnown.insert({key, node});
      ++knownCount;
    } else {
      std::printf("  VIOLATION %s\n", v.c_str());
      ++g_failures;
    }
  }
  std::printf("  known legacy deviations observed: %d evaluations over %zu (key, node) pairs\n", knownCount, seenKnown.size());
  std::printf("  table-node conformance: %zu baselines, %ld node evaluations, %ld equal-key checks (outputs bit-identical), %ld key-changed, %ld keys not perturbable alone (%.1f s)\n",
              baselines.size(), st.runs, st.equalKeyChecks, st.changedKeyChecks, st.skippedKeys, msSince(t0) / 1000.0);
  CHECK(st.equalKeyChecks > (only.empty() ? 1000 : 150));

  // negative control: a wrong declaration must be caught
  const ParamRegistry& P = ParamRegistry::instance();
  ParamMask wrong = N.desc(NodeType::ToneTable).deps;
  wrong.bits.reset(P.mustFind("contrast"));
  const NodeRegistry broken = N.withDeps(NodeType::ToneTable, wrong);
  std::vector<Baseline> one{baselines[0]};
  const ConformanceStats bad = runConformance(one, broken, lut.get(), 1, only.empty() ? nullptr : "contrast");
  bool caught = false;
  for (const auto& v : bad.violations) caught |= v.find("contrast") != std::string::npos && v.find("ToneTable") != std::string::npos;
  CHECK(caught);
  std::printf("  negative control: ToneTable declared without 'contrast' -> %zu violation(s), caught=%d\n", bad.violations.size(), int(caught));
  ParamMask wrong2 = N.desc(NodeType::ColourLattice).deps;
  wrong2.bits.reset(P.mustFind("saturation"));
  const NodeRegistry broken2 = N.withDeps(NodeType::ColourLattice, wrong2);
  const ConformanceStats bad2 = runConformance(one, broken2, lut.get(), 1, only.empty() ? nullptr : "saturation");
  bool caught2 = false;
  for (const auto& v : bad2.violations) caught2 |= v.find("saturation") != std::string::npos;
  CHECK(caught2);
  std::printf("  negative control: ColourLattice declared without 'saturation' -> caught=%d\n", int(caught2));
}
void testConformance() { conformanceImpl({}); }
// every parameter perturbed against the keys of the table nodes on three of the eight baselines (final, exact with overflow, modern fast), and both negative
// controls: in the default run
void testConformanceSmall() { conformanceImpl({"tone_move_exact", "modern_fast"}); }

// ---- ResultCache: byte budget, LRU weighted by cost, slots, device bytes -------------------------------------------------------------
void testCache() {
  ResultCache c(ResultCache::Limits{3000, 2000});
  auto put = [&](CacheSlot slot, std::uint64_t key, std::uint64_t fam, int order, std::size_t host, std::size_t device = 0, double costMs = 0) {
    ResultCache::Entry e;
    e.slot = slot;
    e.key = {key, 1};
    e.family = {fam, 2};
    e.order = order;
    e.payload = std::make_shared<int>(int(key));
    e.hostBytes = host;
    e.deviceBytes = device;
    e.costMs = costMs;
    c.put(std::move(e));
  };
  const CacheSlot tone = slotOf(NodeType::ToneTable), lat = slotOf(NodeType::ColourLattice);
  put(tone, 1, 1, 0, 1000);
  put(tone, 2, 2, 0, 1000);
  CHECK(c.find(tone, {1, 1}));       // 1 is now the most recently used
  put(tone, 3, 3, 0, 1000);           // 3000 bytes: at the budget
  put(tone, 4, 4, 0, 1000);           // over it: the least recently used (2) goes
  CHECK(!c.contains(tone, {2, 1}));
  CHECK(c.contains(tone, {1, 1}) && c.contains(tone, {3, 1}) && c.contains(tone, {4, 1}));
  CHECK(c.hostBytes() == 3000);
  CHECK(c.stats(tone).evictions == 1);
  // cost weighs against recency: an expensive entry outlives cheaper, more recent ones
  c.clear();
  put(tone, 10, 10, 0, 1000, 0, 500.0);  // 500 ms to make
  put(tone, 11, 11, 0, 1000);
  put(tone, 12, 12, 0, 1000);
  put(tone, 13, 13, 0, 1000);
  CHECK(c.contains(tone, {10, 1}) && !c.contains(tone, {11, 1}));
  // device bytes have their own budget; host entries are not evicted for them
  c.clear();
  put(slotOf(NodeType::Dehaze, true), 20, 20, 0, 0, 1500);
  put(tone, 21, 21, 0, 1000);
  put(slotOf(NodeType::Detail, true), 22, 22, 0, 0, 1500);  // over the device budget: the older device entry goes
  CHECK(!c.contains(slotOf(NodeType::Dehaze, true), {20, 1}) && c.contains(slotOf(NodeType::Detail, true), {22, 1}) && c.contains(tone, {21, 1}));
  CHECK(c.deviceBytes() == 1500 && c.hostBytes() == 1000);
  // an entry larger than the budget stays (never the one being inserted), alone
  put(tone, 30, 30, 0, 5000);
  CHECK(c.contains(tone, {30, 1}) && !c.contains(tone, {21, 1}));
  // family lookups (a finer lattice serves a coarser request), payloads outlive eviction
  c.setLimits(ResultCache::Limits{0, 0});
  put(lat, 40, 7, 41, 10);
  put(lat, 41, 7, 57, 10);
  put(lat, 42, 8, 65, 10);
  const Hash128 fam7{7, 2};
  const ResultCache::Hit h = c.findBest(lat, fam7, 41);
  CHECK(h && h.order == 57);  // the finest at least as fine as asked
  CHECK(c.findBest(lat, fam7, 49).order == 57);
  CHECK(!c.findBest(lat, fam7, 58));        // none fine enough
  CHECK(!c.findBest(lat, {9, 2}, 17));      // other family
  CHECK(c.containsFamily(lat, fam7));
  c.eraseIf([&](const ResultCache::Entry& x) { return x.slot == lat && x.family.a == 7; });
  CHECK(c.entries(lat).size() == 1);
  CHECK(h.as<int>() && *h.as<int>() == 41);  // the hit still holds its payload
  std::printf("  cache ok (byte budget, cost-weighted LRU, device budget, families)\n");
}

// ---- lattice reuse on the edit-bench drag sequences (gate of step a3) --------------------------------------------------------------------
struct SeqFrame {
  std::string label;
  std::string json;
  int flags;
  int longEdge;
};

// the frame() lists of cli/edit_bench.cpp (two scenarios, one session each, warm-up + repeat calls per list)
std::vector<SeqFrame> benchSequence(bool smallRun = false) {
  std::vector<SeqFrame> out;
  EditParams autoP = edit0();
  autoP.toneStrength = 60.f;
  EditParams heavy = autoP;
  heavy.clarity = 40; heavy.texture = 30; heavy.nrLuma = 30; heavy.sharpen = 80; heavy.dehaze = 25; heavy.vibrance = 20;
  heavy.hsl[kOrange].saturation = 15;
  heavy.gradeShadows = {220, 30, 0};
  heavy.gradeHighlights = {40, 25, 0};
  const int repeat = smallRun ? 3 : 8;
  const int le1 = smallRun ? 360 : 1080, le2 = smallRun ? 640 : 1600;  // the interactive and the final long edges (the small run: a 640 px source)
  for (const EditParams& base : {autoP, heavy}) {
    auto list = [&](const char* name, auto&& vary, int flags, int le) {
      for (int k = 0; k <= repeat; ++k) {
        EditParams q = base;
        vary(q, k + 1);
        out.push_back({std::string(name) + "/" + std::to_string(k), toJson(q), flags | DAPPLE_FRAME_ANALYSIS, le});
      }
    };
    auto expo = [](EditParams& q, int k) { q.exposure += 0.002f * float(k % 100); };
    auto sat = [](EditParams& q, int k) { q.saturation += 0.1f * float(k % 100); };
    auto clar = [](EditParams& q, int k) { q.clarity = float(k % 60); };
    auto none = [](EditParams&, int) {};
    list("i1080_exposure", expo, DAPPLE_FRAME_INTERACTIVE, le1);
    list("i1080_saturation", sat, DAPPLE_FRAME_INTERACTIVE, le1);
    list("i1080_clarity", clar, DAPPLE_FRAME_INTERACTIVE, le1);
    list("i1600_exposure", expo, DAPPLE_FRAME_INTERACTIVE, le2);
    list("final1600_unchanged", none, 0, le2);
    list("final1600_exposure", expo, 0, le2);
    list("exact1600", none, DAPPLE_FRAME_EXACT, le2);
  }
  return out;
}

struct SeqResult {
  std::string kinds;  // B / R / H per frame
  std::vector<std::string> hashes;
  std::vector<double> ms;
};

SeqResult runSequence(const std::vector<SeqFrame>& seq, int srcW = 1600, int srcH = 1067) {
  auto* s = new DappleSession;
  s->source = makeScene(srcW, srcH, true, 3);
  s->camera = &camA();
  SeqResult r;
  for (const SeqFrame& f : seq) {
    DappleFrameRequest rq{};
    rq.size = sizeof rq;
    rq.long_edge = f.longEdge;
    rq.flags = f.flags;
    DappleImage im{};
    char* an = nullptr;
    const auto ev0 = bakeCounters().latticeEvaluated.load(), re0 = bakeCounters().latticeReused.load();
    const auto t0 = Clock::now();
    const int rc = dapple_session_render_frame(s, f.json.c_str(), nullptr, &rq, &im, &an);
    r.ms.push_back(msSince(t0));
    CHECK(rc == DAPPLE_OK);
    r.kinds += bakeCounters().latticeEvaluated.load() > ev0 ? 'B' : (bakeCounters().latticeReused.load() > re0 ? 'R' : 'H');
    std::uint64_t h = 1469598103934665603ull;
    for (std::size_t i = 0; i < std::size_t(im.width) * im.height * 4; ++i) h = (h ^ im.rgba[i]) * 1099511628211ull;
    if (an)  // the analysis without the frame's measured "timing" (wall times, not content)
      for (const char *c = an, *end = std::strstr(an, ",\"timing\""); *c && c != end; ++c) h = (h ^ std::uint8_t(*c)) * 1099511628211ull;
    r.hashes.push_back(std::to_string(h));
    dapple_free_image(&im);
    dapple_free_string(an);
  }
  delete s;
  return r;
}

void reuseImpl(bool smallRun) {
  const auto seq = benchSequence(smallRun);
  const int W = smallRun ? 640 : 1600, H = smallRun ? 427 : 1067;
  const SeqResult a = runSequence(seq, W, H), b = runSequence(seq, W, H);  // two fresh sessions
  auto count = [](const std::string& k, char c) { return int(std::count(k.begin(), k.end(), c)); };
  std::printf("  edit-bench drag sequences (%zu frames, two scenarios): bake %d, lattice-reuse %d, full-hit %d\n", seq.size(), count(a.kinds, 'B'), count(a.kinds, 'R'),
              count(a.kinds, 'H'));
  CHECK(a.kinds.size() == seq.size());
  CHECK(a.kinds == b.kinds);    // the reuse decisions are deterministic frame by frame
  CHECK(a.hashes == b.hashes);  // and so are the pixels + analysis
  // the reuse rules of a drag, after the first frame of each list: a spatial-only drag (clarity) and an unchanged final frame hit the cached bake, a tone drag
  // (exposure) reuses the colour lattice and rebuilds the tone table only, a colour drag (saturation) bakes the lattice again, the reference render bakes nothing
  for (std::size_t i = 0; i < seq.size(); ++i) {
    const std::string name = seq[i].label.substr(0, seq[i].label.find('/'));
    if (seq[i].label.substr(seq[i].label.find('/') + 1) == "0") continue;
    const char k = a.kinds[i];
    if (name.find("clarity") != std::string::npos || name.find("unchanged") != std::string::npos || name.find("exact") != std::string::npos) CHECK(k == 'H');
    // the first exposure drag rebuilds the tone table; a later one over the same values finds those bakes still cached (byte budget, not three slots)
    else if (name.find("i1080_exposure") != std::string::npos) CHECK(k == 'R');
    else if (name.find("exposure") != std::string::npos) CHECK(k == 'R' || k == 'H');
    else if (name.find("saturation") != std::string::npos) CHECK(k == 'B');
    const bool hitOk = k == 'H' && name.find("exposure") != std::string::npos;
    if (!hitOk && k != (name.find("clarity") != std::string::npos || name.find("unchanged") != std::string::npos || name.find("exact") != std::string::npos ? 'H' : name.find("exposure") != std::string::npos ? 'R' : 'B'))
      std::printf("  frame %s: kind %c\n", seq[i].label.c_str(), k);
  }
  {  // per frame-type medians (ms), 1600x1067 synthetic source; informational, the gate-P numbers come from edit-bench on a RAW
    std::map<std::string, std::vector<double>> g;
    for (std::size_t i = 0; i < seq.size(); ++i)
      if (i % 9 != 0) g[seq[i].label.substr(0, seq[i].label.find('/'))].push_back(a.ms[i]);  // skip each list's warm-up frame
    auto med = [](std::vector<double> v) { std::sort(v.begin(), v.end()); return v[v.size() / 2]; };
    for (const auto& [name, v] : g) std::printf("    %-22s %7.2f ms\n", name.c_str(), med(v));
  }
}
void testReuse() { reuseImpl(false); }

// ---- which tables a pad drag re-bakes -------------------------------------------------------------------------------------------
// The minimal-key contract of the table nodes for the parameters of the app's pads (exposure / white balance / tone / colour): the
// colour lattice and the overflow lattice are functions of the colour stage alone, so exposure, white balance and the tone sliders keep
// them (only the tonal analysis and the tone table follow); a colour slider re-bakes them. Then the same on real frames: the bake of
// a tone-only change shares the cached lattice (no copy), and its pixels + analysis equal a fresh session's.
void testTables() {
  const NodeRegistry& reg = NodeRegistry::instance();
  struct Change {
    const char* name;
    void (*apply)(EditParams&);
    bool colour;  // the colour stage moves
    bool tone;    // the tone table moves without the tonal-class move (the move makes it follow everything the analysis sees)
  };
  const Change changes[] = {
      {"exposure", [](EditParams& q) { q.exposure += 0.5f; }, false, false},
      {"temp", [](EditParams& q) { q.temperature += 15.f; }, false, true},
      {"tint", [](EditParams& q) { q.tint += 10.f; }, false, true},
      {"contrast", [](EditParams& q) { q.contrast += 20.f; }, false, true},
      {"highlights", [](EditParams& q) { q.highlights -= 30.f; }, false, true},
      {"vibrance", [](EditParams& q) { q.vibrance += 30.f; }, true, false},
      {"saturation", [](EditParams& q) { q.saturation += 15.f; }, true, false},
  };
  for (const float strength : {60.f, 0.f}) {
    for (const Change& c : changes) {
      EditParams a = edit0(), b = edit0();
      a.toneStrength = b.toneStrength = strength;
      c.apply(b);
      auto keysOf = [&](const EditParams& e) {
        ParamInputs in = inputs(e, true, true, true);  // an interactive frame with the fast analysis, as in a drag
        in.frame.wantOverflow = true;                  // a GPU frame
        const ParamSet ps = ParamSet::make(in);
        Graph g = GraphBuilder::build(ps, FrameView{});
        g.computeKeys(ps, reg);
        return effectiveTableKeys(g, ps, 57);
      };
      const TableKeys ka = keysOf(a), kb = keysOf(b);
      CHECK((ka.lattice != kb.lattice) == c.colour);
      CHECK(ka.hasOverflow && kb.hasOverflow && (ka.overflow != kb.overflow) == c.colour);
      CHECK(ka.hasPre && ka.pre != kb.pre);  // the fast tonal analysis sees every one of them
      CHECK((ka.tone != kb.tone) == (strength > 0.f || c.tone));
      std::printf("  %-10s move %-3s: lattice %s, overflow %s, analysis re-baked, tone table %s\n", c.name, strength > 0.f ? "on" : "off",
                  ka.lattice != kb.lattice ? "re-baked" : "kept", ka.overflow != kb.overflow ? "re-baked" : "kept", ka.tone != kb.tone ? "re-baked" : "kept");
    }
  }

  // real frames: the lattice is evaluated once for a tone-only drag and shared by every bake that uses it
  const SourceImage src = makeScene(640, 427, true, 3);
  SourceImage proxy;
  proxy.sceneReferred = true;
  proxy.linear = resizeToLongEdge(src.linear, 256);
  auto render = [&](EngineSession& es, const EditParams& p, FrameResult& res) {
    engine::point::Params r = engine::point::resolve(p, camA(), nullptr);
    engine::point::setToneProxy(r, &proxy);
    FrameJob job{p, r, src, &proxy, camA(), nullptr, {}, {}, {}};
    job.request.bakeSize = 57;
    job.request.wantAnalysis = true;
    job.request.fastAnalysis = true;
    job.fastOptions.spatial = SpatialQuality::Interactive;
    CHECK(es.renderFrame(job, res));
  };
  auto analysisKey = [](const ToneAnalysis& a) {
    std::string k = a.nearest + "/" + a.key + "/" + a.range;
    for (float v : a.histogram) k += " " + std::to_string(v);
    return k + " " + std::to_string(a.p5) + " " + std::to_string(a.p50) + " " + std::to_string(a.p95);
  };
  EngineSession es;
  EditParams p = edit0();
  p.toneStrength = 60.f;
  std::vector<std::pair<std::vector<std::uint8_t>, std::string>> last;
  const auto ev0 = bakeCounters().latticeEvaluated.load();
  for (const Change& c : changes) {
    if (c.colour) continue;
    c.apply(p);
    FrameResult res;
    render(es, p, res);
    CHECK(res.rgba != nullptr);
    last.push_back({std::vector<std::uint8_t>(res.rgba, res.rgba + std::size_t(res.w) * res.h * 4), analysisKey(res.analysis)});
    std::free(res.rgba);
  }
  CHECK(bakeCounters().latticeEvaluated.load() == ev0 + 1);  // one lattice for exposure, white balance and tone
  const std::vector<ResultCache::Entry> bakes = es.cache().entries(kBakeSlot);
  CHECK(bakes.size() >= 2);
  for (const ResultCache::Entry& b : bakes) CHECK(static_cast<const BakedLut*>(b.payload.get())->rgb == static_cast<const BakedLut*>(bakes[0].payload.get())->rgb);
  CHECK(es.cache().entries(slotOf(NodeType::ColourLattice)).size() == 1);
  {  // the last frame of the drag equals a fresh session's (the shared lattice carries nothing of the frames before)
    EngineSession fresh;
    FrameResult res;
    render(fresh, p, res);
    CHECK(res.rgba && std::equal(last.back().first.begin(), last.back().first.end(), res.rgba));
    CHECK(analysisKey(res.analysis) == last.back().second);
    std::free(res.rgba);
  }
  // a colour change bakes a second lattice; the first stays shared by the bakes that hold it
  p.saturation += 15.f;
  FrameResult res;
  render(es, p, res);
  std::free(res.rgba);
  CHECK(bakeCounters().latticeEvaluated.load() == ev0 + 3);  // + the fresh session's

  // ---- the interactive lattice (section 57): an interactive frame that must bake the colour lattice bakes the smaller one -------------------------------
  // the app asks for 57 on every interactive frame and for the default size (65) on the settled frame
  const int nI = interactiveLatticeN();
  CHECK(nI > 0 && nI < 57);
  auto renderI = [&](EngineSession& es2, const EditParams& e, bool interactive, FrameResult& r) {
    engine::point::Params pr = engine::point::resolve(e, camA(), nullptr);
    engine::point::setToneProxy(pr, &proxy);
    FrameJob job{e, pr, src, &proxy, camA(), nullptr, {}, {}, {}};
    job.request.bakeSize = interactive ? 57 : 65;
    job.request.interactive = interactive;
    job.request.wantAnalysis = true;
    job.request.fastAnalysis = interactive;
    job.fastOptions.spatial = interactive ? SpatialQuality::Interactive : SpatialQuality::Full;
    CHECK(es2.renderFrame(job, r));
  };
  auto hashOf = [](const FrameResult& r) {
    std::uint64_t h = 1469598103934665603ull;
    for (std::size_t i = 0; i < std::size_t(r.w) * r.h * 4; ++i) h = (h ^ r.rgba[i]) * 1099511628211ull;
    return h;
  };
  auto latOrders = [](EngineSession& es2) {
    std::vector<int> o;
    for (const ResultCache::Entry& le : es2.cache().entries(slotOf(NodeType::ColourLattice))) o.push_back(le.order);
    std::sort(o.begin(), o.end());
    return o;
  };
  {
    EngineSession es2;
    EditParams q = edit0();
    q.toneStrength = 60.f;
    auto count = [] { return bakeCounters().latticeEvaluated.load(); };
    // a colour drag bakes the small lattice on every frame
    std::uint64_t c0 = count();
    for (int i = 0; i < 6; ++i) {
      q.saturation = float(10 + 6 * i);
      FrameResult r;
      renderI(es2, q, true, r);
      CHECK(r.bake == FrameResult::Bake::LatticeBake && r.rgba);
      CHECK(r.bakeN == nI);
      std::free(r.rgba);
    }
    CHECK(count() == c0 + 6);
    for (const int o : latOrders(es2)) CHECK(o == nI);
    // exposure, white balance and tone drags keep the lattice they have: no bake at all
    c0 = count();
    for (const Change& c : changes) {
      if (c.colour) continue;
      c.apply(q);
      FrameResult r;
      renderI(es2, q, true, r);
      CHECK(r.bake != FrameResult::Bake::LatticeBake && r.bakeN == nI && r.rgba);
      std::free(r.rgba);
    }
    CHECK(count() == c0);
    // the settled frame bakes the full lattice once and equals the settled frame of a session that never dragged
    FrameResult settled;
    renderI(es2, q, false, settled);
    CHECK(settled.bake == FrameResult::Bake::LatticeBake && settled.bakeN == 65 && count() == c0 + 1);
    {
      EngineSession fresh2;
      FrameResult f;
      renderI(fresh2, q, false, f);
      CHECK(f.bakeN == 65 && hashOf(f) == hashOf(settled));
      std::free(f.rgba);
    }
    // the next drag: the same colour stage reuses the settled lattice (nothing is baked at 57), a new colour value bakes the small one
    c0 = count();
    for (int i = 0; i < 3; ++i) {
      q.exposure += 0.1f;
      FrameResult r;
      renderI(es2, q, true, r);
      CHECK(r.bake != FrameResult::Bake::LatticeBake && r.bakeN == 65);
      std::free(r.rgba);
    }
    CHECK(count() == c0);
    for (int i = 0; i < 3; ++i) {
      q.saturation += 5.f;
      FrameResult r;
      renderI(es2, q, true, r);
      CHECK(r.bake == FrameResult::Bake::LatticeBake && r.bakeN == nI);
      std::free(r.rgba);
    }
    CHECK(count() == c0 + 3);
    // settle again, then a second drag over the first colour values: every lattice is still one of the two sizes
    FrameResult settled2;
    renderI(es2, q, false, settled2);
    CHECK(settled2.bakeN == 65 && count() == c0 + 4);
    std::free(settled2.rgba);
    for (const int o : latOrders(es2)) CHECK(o == nI || o == 65);
    std::free(settled.rgba);
    std::printf("  interactive lattice %d: colour drag bakes %d, tone/exposure/wb reuse, settle bakes 65 once and equals a fresh settled frame\n", nI, nI);
  }
}
// the same drag sequences on a 640 px source (shorter lists): the reuse rules and determinism of the engine: in the default run
void testReuseSmall() { reuseImpl(true); }

// ---- planner / graph overhead --------------------------------------------------------------------------------------------------------
void testOverhead() {
  EditParams e = edit0();
  e.toneStrength = 60.f;
  e.clarity = 40; e.texture = 30; e.nrLuma = 30; e.sharpen = 80; e.dehaze = 25;
  e.hsl[kOrange].saturation = 15;
  e.gradeShadows = {220, 30, 0};
  e.toneCurve = {{0, 0}, {64, 52}, {192, 208}, {255, 255}};
  ParamInputs in = inputs(e, true, true, true);
  in.ctx.cameraId = camA().id;
  // a populated cache, so the lookups are real
  ResultCache cache;
  for (int i = 0; i < 3; ++i) {
    ResultCache::Entry le;
    le.key = {std::uint64_t(i + 1), 9};
    le.family = {std::uint64_t(i + 1), 8};
    le.order = 57;
    le.slot = slotOf(NodeType::ColourLattice);
    cache.put(le);
    le.slot = kBakeSlot;
    cache.put(le);
  }
  volatile std::uint64_t sink = 0;
  const ParamSet psv = ParamSet::make(in);
  const point::Blocks plan = planFor(psv);
  const FrameBlocks fb = blocksFor(psv, plan);
  auto frame = [&](bool withBlocks) {
    const ParamSet ps = ParamSet::make(in);
    Graph g = GraphBuilder::build(ps, withBlocks ? FrameView{&plan, &fb} : FrameView{});
    const ValidationResult v = g.validate();
    g.computeKeys(ps);
    const TableKeys tk = effectiveTableKeys(g, ps, 57);
    const NodeInstance* lat = g.find(NodeType::ColourLattice);
    cache.findBest(slotOf(NodeType::ColourLattice), lat->family, 57);
    cache.find(kBakeSlot, tk.tone);
    cache.find(slotOf(NodeType::Analysis), tk.analysis);
    sink = sink + (v.ok ? 1 : 0) + tk.tone.a;
  };
  auto measure = [&](bool d) {
    double best = 1e9;
    for (int round = 0; round < 7; ++round) {
      const int N = 4000;
      const auto t0 = Clock::now();
      for (int i = 0; i < N; ++i) frame(d);
      best = std::min(best, msSince(t0) * 1000.0 / N);
    }
    return best;
  };
  const double legacyUs = measure(false);  // the frame graph without blocks (no optional node wired)
  const double fullUs = measure(true);     // with the frame's blocks (every optional node of this edit wired)
  // the old keys
  SourceImage proxy = makeScene(64, 43, true);
  engine::point::Params r = engine::point::resolve(e, camA(), nullptr);
  engine::point::setToneProxy(r, &proxy);
  double oldUs = 1e9;
  for (int round = 0; round < 7; ++round) {
    const int N = 4000;
    const auto t0 = Clock::now();
    for (int i = 0; i < N; ++i) sink = sink + engine::point::pointKey(r).size() + engine::point::colourKey(r).size();
    oldUs = std::min(oldUs, msSince(t0) * 1000.0 / N);
  }
  // stage costs
  auto stage = [&](auto&& fn) {
    double best = 1e9;
    for (int round = 0; round < 5; ++round) {
      const int N = 4000;
      const auto t0 = Clock::now();
      for (int i = 0; i < N; ++i) fn();
      best = std::min(best, msSince(t0) * 1000.0 / N);
    }
    return best;
  };
  const double makeUs = stage([&] { sink = sink + ParamSet::make(in).hash(0).a; });
  const ParamSet ps0 = ParamSet::make(in);
  const double buildUs = stage([&] { sink = sink + GraphBuilder::build(ps0, FrameView{&plan, &fb}).nodes().size(); });
  Graph g0 = GraphBuilder::build(ps0, FrameView{&plan, &fb});
  const double valUs = stage([&] { sink = sink + g0.validate().ok; });
  const double keyUs = stage([&] { g0.computeKeys(ps0); sink = sink + g0.nodes().back().key.a; });
  const double budgetUs = 200.0 * 0.14;  // 0.2 ms on the low-end profile, host runs ~1/0.14 faster (risk 8)
  std::printf("  per-frame engine overhead (host, best of 7x4000): tables graph %.2f us, full graph %.2f us; old pointKey+colourKey %.2f us\n"
              "    tables-graph stages: ParamSet::make %.2f, build %.2f, validate %.2f, keys %.2f us\n"
              "    budget: 200 us on the low-end profile x 0.14 = %.0f us on this host\n",
              legacyUs, fullUs, oldUs, makeUs, buildUs, valUs, keyUs, budgetUs);
  CHECK(legacyUs < budgetUs);
  CHECK(fullUs < budgetUs);
}

}  // namespace

// ---- a long editing session: table time and cache size stay bounded ---------------------------------------------------------------
// The app's alternating pad drags (exposure with film, then the colour pad, ...) for 1200 interactive frames on one session. Every frame of a drag has new
// values, so every frame puts its own small entries (an assembled bake, a tone table, the tonal analysis): with byte budgets alone those piled up by the
// thousand and the frame's table stage walked them (the lattice retention scanned every lattice against every bake), so the same drag's table time grew
// through a session (a phone: 12.5 -> 30 - 35 ms, assembly 0.3 -> 16 ms). Asserted: the cache stays within its entry cap, the assembly stays small, the
// late frames' table time is the early frames'.
void testLongSession() {
  const SourceImage src = makeScene(480, 320, true, 5);
  SourceImage proxy;
  proxy.sceneReferred = true;
  proxy.linear = resizeToLongEdge(src.linear, 256);
  EngineSession es;
  const bool film = g_lib != nullptr;
  auto frame = [&](const EditParams& p, FrameResult& res) {
    engine::point::Params r = engine::point::resolve(p, camA(), nullptr);
    engine::point::setToneProxy(r, &proxy);
    FrameJob job{p, r, src, &proxy, camA(), nullptr, {}, {}, {}};
    job.request.bakeSize = 57;
    job.request.wantAnalysis = true;
    job.request.fastAnalysis = true;
    job.fastOptions.spatial = SpatialQuality::Interactive;
    const bool ok = es.renderFrame(job, res);
    CHECK(ok);
    std::free(res.rgba);
    res.rgba = nullptr;
  };
  const int drags = 60, perDrag = 20;
  std::vector<double> tables, assemble;
  std::size_t maxEntries = 0, maxBakes = 0;
  for (int dg = 0; dg < drags; ++dg) {
    for (int f = 0; f < perDrag; ++f) {
      EditParams p = edit0();
      p.toneStrength = 60.f;
      if (film) p.filmStock = "kodak_portra_400", p.filmStrength = 100.f;
      const float x = -1.f + 2.f * float(f) / float(perDrag - 1) + 0.0173f * float(dg);  // a new value every frame of the session
      if (dg % 2 == 0) p.exposure = x;
      else p.temperature = 30.f * x, p.vibrance = 55.f * x, p.saturation = 25.f * x;
      FrameResult res;
      frame(p, res);
      tables.push_back(res.cpu.tablesMs);
      assemble.push_back(res.cpu.assembleMs);
      maxEntries = std::max(maxEntries, es.cache().size());
      maxBakes = std::max(maxBakes, es.cache().refs(kBakeSlot).size());
    }
  }
  auto median = [](std::vector<double> v) {
    std::sort(v.begin(), v.end());
    return v[v.size() / 2];
  };
  const std::size_t n = tables.size(), w = 200;
  const double early = median(std::vector<double>(tables.begin() + 40, tables.begin() + 40 + w)), late = median(std::vector<double>(tables.end() - w, tables.end()));
  const double asmLate = median(std::vector<double>(assemble.end() - w, assemble.end()));
  std::printf("  %zu frames (film %s): cache entries max %zu (cap %zu), bakes max %zu, table ms median early %.2f late %.2f, assembly late %.3f ms\n", n, film ? "on" : "off",
              maxEntries, ResultCache::kDefaultEntries, maxBakes, early, late, asmLate);
  CHECK(maxEntries <= ResultCache::kDefaultEntries);
  CHECK(late <= early * 1.5 + 1.0);
  CHECK(asmLate < 0.15);  // desktop: 0.012 ms after, 0.40 ms (and growing with the session) before
}

// ---- touch-down: the pool's workers are running when the first frame of a drag comes ----------------------------------------------
// dapple_session_touch_hint (pointer-down, before the first movement) heats the frame pool: its workers spin on their cores for the burst, so the first
// frame's jobs are joined by running workers. Before, the hint only warmed the GPU; the frame's WarmScope woke the workers when that frame had already
// started (a phone: the first frame's table stage 35 - 61 ms against 11 - 15 for the rest of the drag). Asserted with the pool's count of jobs a worker
// joined from sleep: none after the hint, some after the same pause without it (the control that the count sees a cold pool).
void testTouchHeat() {
  ThreadPool& pool = ThreadPool::instance();
  if (pool.size() < 2) {
    std::printf("  one thread: nothing to heat\n");
    return;
  }
  std::atomic<int> sink{0};
  auto job = [&] { pool.run(pool.size() * 4, 1, [&](int a, int b) { sink.fetch_add(b - a); }); };
  job();
  std::this_thread::sleep_for(std::chrono::milliseconds(300));  // the workers sleep
  const std::uint64_t c0 = pool.coldStarts();
  job();
  const std::uint64_t cold = pool.coldStarts() - c0;
  std::this_thread::sleep_for(std::chrono::milliseconds(300));
  pool.heat(200);  // what dapple_session_touch_hint(session, burst > 0) does for the CPU (frame.cpp)
  std::this_thread::sleep_for(std::chrono::milliseconds(30));  // touch-down to the first movement
  const std::uint64_t c1 = pool.coldStarts();
  job();
  const std::uint64_t heated = pool.coldStarts() - c1;
  std::printf("  workers joining from sleep: %llu after a 300 ms pause, %llu after the same pause with the touch heat (%d threads)\n", (unsigned long long)cold,
              (unsigned long long)heated, pool.size());
  CHECK(cold > 0);
  CHECK(heated == 0);
}

// Interactive film frames change their match values smoothly (docs/engine/pipeline-architecture.md section 57): a steady film_shoot drag with the async
// match on and an injected clock; no step of the used film / print EV exceeds the easing's share of the distance to the landed target, and the settled
// frame after the drag renders what a fresh session renders for the same parameters.
double g_easeClock = 0.0;
double easeClock() { return g_easeClock; }
std::uint64_t hashImage(const DappleImage& im) {
  std::uint64_t h = 1469598103934665603ull;
  for (std::size_t i = 0; i < std::size_t(im.width) * im.height * 4; ++i) h = (h ^ im.rgba[i]) * 1099511628211ull;
  return h;
}
void testFilmEase() {
  if (!g_lib) {
    std::printf("  no film pack\n");
    return;
  }
  capi::setFilmClockForTest(&easeClock);
  auto render = [&](DappleSession* s, float shoot, int flags, DappleImage* im) {
    char json[160];
    std::snprintf(json, sizeof json, "{\"film\": \"kodak_portra_400\", \"film_strength\": 100, \"film_shoot\": %.4f}", double(shoot));
    DappleFrameRequest rq{};
    rq.size = sizeof rq;
    rq.long_edge = 320;
    rq.flags = flags;
    return dapple_session_render_frame(s, json, nullptr, &rq, im, nullptr);
  };
  auto* s = new DappleSession;
  s->source = makeScene(1600, 1067, true, 3);
  s->camera = &camA();
  const double dt = 0.033, a = 1.0 - std::exp(-dt / 0.08);
  std::vector<float> used;
  float jump = 0.f, worst = 0.f;
  int landings = 0;
  float lastTarget = 1e9f;
  float prevEv = 0.f, prevPev = 0.f;
  for (int i = 0; i < 90; ++i) {
    g_easeClock += dt;
    DappleImage im{};
    CHECK(render(s, -0.6f + 0.012f * float(i), DAPPLE_FRAME_INTERACTIVE, &im) == DAPPLE_OK);
    dapple_free_image(&im);
    std::this_thread::sleep_for(std::chrono::milliseconds(15));  // the background solves land in between
    float ev, pev, tev, tpev;
    {
      std::lock_guard<std::mutex> lk(s->film.keyMtx);
      ev = s->film.filmUsed.ev, pev = s->film.filmUsed.pev;
      const auto it = s->film.stockLast.find("kodak_portra_400");
      tev = it != s->film.stockLast.end() ? it->second.filmEv : ev;
      tpev = it != s->film.stockLast.end() ? it->second.printEv : pev;
    }
    if (i > 0) {
      const float step = std::fabs(ev - prevEv) + std::fabs(pev - prevPev);
      const float dist = std::fabs(tev - prevEv) + std::fabs(tpev - prevPev);  // distance of the newest landed target from what the last frame showed
      if (std::getenv("DAPPLE_EASE_DUMP")) std::printf("  %d used %.4f %.4f target %.4f %.4f\n", i, double(ev), double(pev), double(tev), double(tpev));
      worst = std::max(worst, step);
      jump = std::max(jump, dist);
      CHECK(step <= float(a) * dist + 0.004f * 2.f + 1e-4f);
    }
    if (tev != lastTarget) ++landings, lastTarget = tev;
    prevEv = ev, prevPev = pev;
  }
  std::printf("  landings %d, largest step %.4f EV, largest distance to target %.4f EV, ease share per frame %.3f\n", landings, double(worst), double(jump), a);
  CHECK(landings >= 2 && jump > 0.02f);  // the drag must actually move the target, or the check above proves nothing
  CHECK(worst <= float(a) * jump + 0.01f);
  // settled frame: exact match, same pixels as a session that never saw an interactive frame
  DappleImage ia{}, ib{};
  CHECK(render(s, 0.5f, 0, &ia) == DAPPLE_OK);
  auto* f = new DappleSession;
  f->source = makeScene(1600, 1067, true, 3);
  f->camera = &camA();
  CHECK(render(f, 0.5f, 0, &ib) == DAPPLE_OK);
  CHECK(ia.rgba && ib.rgba && hashImage(ia) == hashImage(ib));
  dapple_free_image(&ia);
  dapple_free_image(&ib);
  delete s;
  delete f;
  capi::setFilmClockForTest(nullptr);
}

// A steady film_print / film_black drag with the print worker on: the coarse print table of a frame's own values lands a few frames late, so without easing the
// picture shows a stale table and jumps when the bake lands (section 60). With the easing no per-frame change of the mean luminance exceeds a small multiple of the
// drag's own per-frame change; the settled frame is a fresh session's settled frame. (DAPPLE_FILM_EASE=0 makes the largest step several times the drag's rate.)
double meanLuma(const DappleImage& im) {
  double s = 0;
  const std::size_t n = std::size_t(im.width) * im.height;
  for (std::size_t i = 0; i < n; ++i) s += 0.2126 * im.rgba[4 * i] + 0.7152 * im.rgba[4 * i + 1] + 0.0722 * im.rgba[4 * i + 2];
  return s / (255.0 * double(n));
}
// Waits for the background work a frame queued, instead of sleeping wall time: the session's match worker (matchBusy) and the print table worker (filmTablesStale: the newest
// requested table has landed). On a loaded machine the old fixed sleep let frames outrun the worker, so the drag showed a stale picture. Bounded at 60 s only so
// that a lost wake-up fails the test instead of hanging it.
void waitBackgroundIdle(DappleSession* s) {
  const auto t0 = std::chrono::steady_clock::now();
  for (;;) {
    if (!s->film.async.running() && !dapple::engine::filmnode::filmTablesStale()) return;
    if (std::chrono::steady_clock::now() - t0 > std::chrono::seconds(60)) return;
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }
}
void testFilmPrintEase() {
  if (!g_lib) {
    std::printf("  no film pack\n");
    return;
  }
  g_easeClock = 100.0;
  capi::setFilmClockForTest(&easeClock);
  auto render = [&](DappleSession* s, float pr, float bl, int flags, DappleImage* im) {
    char json[200];
    std::snprintf(json, sizeof json, "{\"film\": \"kodak_portra_400\", \"film_strength\": 100, \"film_print\": %.4f, \"film_black\": %.4f}", double(pr), double(bl));
    DappleFrameRequest rq{};
    rq.size = sizeof rq;
    rq.long_edge = 320;
    rq.flags = flags;
    rq.active_param = (flags & DAPPLE_FRAME_INTERACTIVE) ? "film_print" : nullptr;
    return dapple_session_render_frame(s, json, nullptr, &rq, im, nullptr);
  };
  auto* s = new DappleSession;
  s->source = makeScene(1600, 1067, true, 3);
  s->camera = &camA();
  const int N = 70;
  std::vector<double> y;
  for (int i = 0; i < N; ++i) {
    g_easeClock += 0.033;
    DappleImage im{};
    CHECK(render(s, -0.7f + 0.02f * float(i), 0.4f - 0.01f * float(i), DAPPLE_FRAME_INTERACTIVE, &im) == DAPPLE_OK);
    y.push_back(meanLuma(im));
    dapple_free_image(&im);
    waitBackgroundIdle(s);  // v7: the per image print solve is a background match of tens of ms; the next frame starts once it and its tables have landed (a deterministic one-frame lag, not a wall-clock guess)
  }
  double worst = 0, rate = std::fabs(y[N - 1] - y[0]) / double(N - 1);
  for (int i = 1; i < N; ++i) worst = std::max(worst, std::fabs(y[i] - y[i - 1]));
  std::printf("  print drag: largest luminance step %.4f, drag rate %.4f per frame (%.1fx)\n", worst, rate, worst / std::max(rate, 1e-9));
  CHECK(rate > 0.0005);  // the drag must change the picture
  CHECK(worst <= 4.0 * rate + 0.004);
  // let the repaint-driven convergence run: a stopped finger ends on the target (the eased table snaps within an 8-bit code)
  DappleImage ia{}, ib{};
  CHECK(render(s, 0.7f, -0.3f, 0, &ia) == DAPPLE_OK);
  auto* f = new DappleSession;
  f->source = makeScene(1600, 1067, true, 3);
  f->camera = &camA();
  CHECK(render(f, 0.7f, -0.3f, 0, &ib) == DAPPLE_OK);
  CHECK(ia.rgba && ib.rgba && hashImage(ia) == hashImage(ib));
  dapple_free_image(&ia);
  dapple_free_image(&ib);
  delete s;
  delete f;
  capi::setFilmClockForTest(nullptr);
}

int main(int argc, char** argv) {
  struct T {
    const char* id;
    void (*fn)();
  };
  const T tests[] = {{"hash", testHash},           {"registry", testRegistry},     {"validate", testValidate},
                     {"snapshots", testSnapshots}, {"keys", testKeys},             {"conformance", testConformance}, {"conformance_small", testConformanceSmall},
                     {"cache", testCache},         {"reuse", testReuse}, {"reuse_small", testReuseSmall}, {"tables", testTables},           {"overhead", testOverhead}, {"long_session", testLongSession}, {"touch_heat", testTouchHeat}, {"film_ease", testFilmEase}, {"film_print_ease", testFilmPrintEase}};
  if (argc >= 2 && std::string(argv[1]) == "--list") {
    for (const T& t : tests) std::printf("%s\n", t.id);
    return 0;
  }
  if (argc >= 2 && (std::string(argv[1]) == "film_ease" || std::string(argv[1]) == "film_print_ease")) {  // the tests that need the timing dependent paths (async match) on
#ifdef _WIN32
    _putenv_s("DAPPLE_DETERMINISTIC", "0");
#else
    setenv("DAPPLE_DETERMINISTIC", "0", 1);
#endif
  }
  loadFilm();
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
