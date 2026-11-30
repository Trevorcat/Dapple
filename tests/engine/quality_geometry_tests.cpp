#include "engine/nodes/point/kernels.h"
#include "engine/plan/plan.h"

#include <array>
#include <cmath>
#include <cstdio>
#include <cstring>

namespace {

using namespace dapple;
using namespace dapple::engine;

int failures = 0;
#define CHECK(condition) do { if (!(condition)) { \
  std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); ++failures; \
} } while (false)

Plan regionPlan(int sourceW, int sourceH, const RenderRegion& region, ExecMode mode = ExecMode::Whole, int tile = 0) {
  ParamInputs in;
  in.frame.exact = false;
  in.frame.region[0] = region.x0;
  in.frame.region[1] = region.y0;
  in.frame.region[2] = region.x1;
  in.frame.region[3] = region.y1;
  in.frame.regionLongEdge = region.outLongEdge;
  in.ctx.srcW = sourceW;
  in.ctx.srcH = sourceH;
  const ParamSet ps = ParamSet::make(in);
  point::Blocks blocks;
  blocks.geo = point::resolveGeometry(in.edit, sourceW, sourceH, region);
  const FrameView view{&blocks, nullptr};
  Graph graph = GraphBuilder::build(ps, view);
  CHECK(graph.validate().ok);
  CHECK(graph.find(NodeType::ToneColour) != nullptr);
  graph.computeKeys(ps);
  PlanRequest rq;
  rq.frameW = blocks.geo.outW;
  rq.frameH = blocks.geo.outH;
  rq.view = view;
  rq.mode = mode;
  rq.tile = tile;
  return Planner::plan(graph, rq, nullptr);
}

void planner() {
  // Only geometry and a plan are built. Even the 2^30-square case has one tile and no pixel storage.
  constexpr std::array edges{1, 4, 64, 640, 32768, 1 << 29, (1 << 30) - 64, 1 << 30, (1 << 30) + 128};
  for (const int edge : edges) {
    const Plan plan = regionPlan(64, 64, RenderRegion{0.f, 0.f, 1.f, 1.f, edge});
    CHECK(!plan.unsupported);
    CHECK(plan.mode == ExecMode::Whole);
    CHECK(plan.grid.frameW == edge && plan.grid.frameH == edge);
    CHECK(plan.grid.tile == (1 + (edge - 1) / 4) * 4);
    CHECK(plan.grid.nx == 1 && plan.grid.ny == 1);
    CHECK(plan.sweeps() == 1);
    const auto& tiles = plan.stages.back().tiles;
    CHECK(tiles.size() == 1);
    if (tiles.size() == 1) {
      CHECK(tiles[0].interior.x0 == 0 && tiles[0].interior.y0 == 0);
      CHECK(tiles[0].interior.x1 == edge && tiles[0].interior.y1 == edge);
    }
  }
  struct GridCase { int width, height, nx, ny; };
  constexpr std::array cases{GridCase{1, 1, 1, 1}, GridCase{64, 64, 1, 1}, GridCase{65, 127, 2, 2},
                             GridCase{640, 480, 10, 8}, GridCase{480, 640, 8, 10}};
  for (const auto& c : cases) {
    const Plan plan = regionPlan(c.width, c.height, RenderRegion{}, ExecMode::TiledExport, 64);
    CHECK(!plan.unsupported);
    CHECK(plan.grid.tile == 64);
    CHECK(plan.grid.nx == c.nx && plan.grid.ny == c.ny);
    const auto& tiles = plan.stages.back().tiles;
    CHECK(tiles.size() == std::size_t(c.nx * c.ny));
    std::size_t covered = 0;
    for (std::size_t i = 0; i < tiles.size(); ++i) {
      const Rect& r = tiles[i].interior;
      CHECK(r.x0 == int(i % c.nx) * 64 && r.y0 == int(i / c.nx) * 64);
      CHECK(r.x1 == std::min(r.x0 + 64, c.width));
      CHECK(r.y1 == std::min(r.y0 + 64, c.height));
      covered += std::size_t(r.x1 - r.x0) * std::size_t(r.y1 - r.y0);
    }
    CHECK(covered == std::size_t(c.width) * std::size_t(c.height));
  }
  std::puts("planner: Whole boundary and normal tiled-grid checks complete");
}

void geometry() {
  const EditParams edit;
  const float last = std::nextafter(1.f, 0.f);
  const std::array regions{
      RenderRegion{0.99995f, 0.f, 1.f, 1.f, 0}, RenderRegion{0.f, 0.99995f, 1.f, 1.f, 0},
      RenderRegion{0.99995f, 0.99995f, 1.f, 1.f, 0}, RenderRegion{last, 0.f, 1.f, 1.f, 0},
      RenderRegion{0.f, last, 1.f, 1.f, 0}, RenderRegion{last, last, 1.f, 1.f, 17},
      RenderRegion{0.99995f, 0.f, 1.f, 1.f, 17}, RenderRegion{0.f, 0.99995f, 1.f, 1.f, 17}};
  for (const auto& region : regions) {
    float scale = 0.f;
    const point::Geometry g = point::resolveGeometry(edit, 4000, 3000, region, &scale);
    CHECK(g.region && g.useGeo && !g.exact);
    CHECK(g.outW >= 1 && g.outH >= 1);
    CHECK(g.stepX > 0.f && g.stepY > 0.f);
    CHECK(std::isfinite(scale) && scale > 0.f);
    CHECK(g.ox0 >= 0.f && g.oy0 >= 0.f);
    CHECK(g.ox0 + g.stepX * float(g.outW) <= g.fullW);
    CHECK(g.oy0 + g.stepY * float(g.outH) <= g.fullH);
  }
  const point::Geometry whole = point::resolveGeometry(edit, 4000, 3000, RenderRegion{});
  CHECK(!whole.region && whole.exact && !whole.useGeo);
  CHECK(whole.outW == 4000 && whole.outH == 3000);
  float scale = 0.f;
  const point::Geometry regular = point::resolveGeometry(edit, 4000, 3000, RenderRegion{0.25f, 0.25f, 0.75f, 0.75f, 1000}, &scale);
  CHECK(regular.outW == 1000 && regular.outH == 750);
  CHECK(regular.ox0 == 1000.f && regular.oy0 == 750.f);
  CHECK(regular.stepX == 2.f && regular.stepY == 2.f);
  CHECK(scale == 2000.f / 2048.f);
  // Preserve the existing minimum span away from the upper edge.
  const point::Geometry interior = point::resolveGeometry(edit, 4000, 3000, RenderRegion{0.5f, 0.f, 0.50005f, 1.f, 0});
  CHECK(interior.stepX * float(interior.outW) == ((0.5f + 1e-4f) - 0.5f) * 4000.f);
  CHECK(interior.outW == 1 && interior.outH == 3000);
  std::puts("geometry: narrow edge regions and ordinary geometry checks complete");
}

}  // namespace

int main(int argc, char** argv) {
  if (argc == 1) {
    planner();
    geometry();
  } else if (argc == 2 && std::strcmp(argv[1], "planner") == 0) {
    planner();
  } else if (argc == 2 && std::strcmp(argv[1], "geometry") == 0) {
    geometry();
  } else {
    std::fprintf(stderr, "usage: quality_geometry_tests [planner|geometry]\n");
    return 2;
  }
  std::printf("quality geometry: %d failure(s)\n", failures);
  return failures ? 1 : 0;
}
