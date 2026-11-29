#pragma once
// EngineSession: per-photo engine state (docs/engine/pipeline-architecture.md section 3, stage a2/a3).
//
// renderFrame() builds the frame's one graph (GraphBuilder, from the frame's draft blocks), computes the node keys, evaluates its table
// nodes through the ResultCache (host_tables.cpp; the assembled bake in kBakeSlot), then plans the same graph and runs it on the GPU executor
// where it supports the plan (gpu_dispatch.cpp), otherwise the CPU executor on that same graph. The C layer keeps everything in front of it (parsing, LUT, scaled
// source, proxy). The session's ResultCache also holds the GPU executor's device copies (device slots) under one budget.
#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <span>
#include <string>
#include <vector>

#include "dapple/film.h"
#include "engine/nodes/point/point.h"
#include "engine/exec/gpu_iface.h"
#include "engine/exec/result_cache.h"
#include "engine/exec/source_store.h"
#include "engine/graph/graph.h"
#include "engine/nodes/frame_blocks.h"
#include "engine/plan/plan.h"

namespace dapple::engine {

// The table nodes' payloads and bake contexts are the point family's (nodes/point/point.h).
using point::TableBakeCtx;
using point::TableEnv;
using point::ToneTableOut;
// Lattice size an interactive frame bakes when it has to rebuild the colour lattice (a request for more is lowered to it; 0 = off). Docs 57.
constexpr int kInteractiveLatticeN = 53;
int interactiveLatticeN();

// Runs `type`'s CpuImpl::bake; null payload when the node has no bake or it failed. Payload types: ColourLattice and
// LatticeOverflow std::vector<float>, ToneAnalysisPre engine::point::TonePre, ToneTable ToneTableOut, Analysis ToneAnalysis,
// Resize SourceImage.
std::shared_ptr<void> bakeNode(NodeType type, const void* resolved, std::span<const void* const> inputs = {});

// Convenience wrappers over bakeNode (conformance tests, bench).
std::shared_ptr<std::vector<float>> evalColourLattice(const TableEnv& env, int n);
engine::point::TonePre evalToneAnalysisPre(const TableEnv& env, const std::vector<float>* lattice, int n, bool fast);
ToneTableOut evalToneTable(const TableEnv& env, const engine::point::TonePre* pre);
std::vector<float> evalLatticeOverflow(const TableEnv& env, int n, float maxV);
ToneAnalysis evalAnalysis(const TableEnv& env, const engine::point::TonePre* pre);

// The keys under which the executor stores the table nodes of a frame. They are the graph's node keys plus the
// lattice that was actually used (`nLattice`: the size the lookup returned): the tonal analysis and the tone-class move
// belong to the bake they were made in (the semantics of the bakes[3] slots this replaces).
struct TableKeys {
  Hash128 lattice, pre, tone, analysis, overflow;
  bool hasPre = false, hasAnalysis = false, hasOverflow = false;
};
TableKeys effectiveTableKeys(const Graph& g, const ParamSet& ps, int nLattice);

// One explicit description of the pixels a frame executes on. The canonical
// store is the only source of truth; workingWidth/Height are the execution
// extent (already including the parent geometry of a region), and the
// analysis guide has its own extent. None of these is inferred from another
// image's dimensions.
struct FrameSourceSpec {
  int canonicalWidth = 0, canonicalHeight = 0;
  int workingWidth = 0, workingHeight = 0;
  RenderRegion region{};              // parent-space geometry of a region frame
  std::uint64_t identity = 0;         // SourceStore::identity(), 0 = host-only
  bool sceneReferred = true;
  bool completeWorking = false;       // hostWorking is a real complete source, never a guide
  int analysisEdge = 0;               // long edge of tableGuide/proxy (independent of working)
  bool hasCanonical() const { return canonicalWidth > 0 && canonicalHeight > 0; }
};
// Derives the spec from a canonical store. The caller supplies the already
// resolved working extent and region; this does not allocate pixels.
FrameSourceSpec frameSourceSpec(const SourceStore& store, int workingWidth, int workingHeight,
                                const RenderRegion& region, bool completeWorking, int analysisEdge);

struct FrameJob {
  const EditParams& params;
  engine::point::Params& point;
  // A real complete working image, or null until an explicit host consumer.
  // A bounded table guide must never masquerade as this source.
  const SourceImage* hostWorking = nullptr;
  const SourceImage* tableGuide = nullptr;
  const SourceImage* proxy = nullptr;
  const CameraProfile& camera;
  const Lut3D* lut = nullptr;
  FrameJob(const EditParams& p,engine::point::Params& resolved,const SourceImage& host,const SourceImage* tone,
           const CameraProfile& profile,const Lut3D* table,FrameRequest rq={},FastOptions fast={},SourceStore* pixels=nullptr)
      :params(p),point(resolved),hostWorking(&host),tableGuide(&host),proxy(tone),camera(profile),lut(table),
       request(std::move(rq)),fastOptions(std::move(fast)),store(pixels){}
  FrameJob(const EditParams& p,engine::point::Params& resolved,const CameraProfile& profile,const Lut3D* table=nullptr)
      :params(p),point(resolved),camera(profile),lut(table){}
  FrameRequest request;       // bakeSize = n as the C layer resolved it
  FastOptions fastOptions;
  // Canonical immutable pixels shared by executor bindings. The working extent
  // is explicit; a missing host binding is prepared from this store by the engine.
  SourceStore* store = nullptr;
  // Cache-aware guide lookup (the C layer's source guide cache). The engine
  // uses it for the bounded HDR/tone proxies; it is never the complete source.
  std::function<Result<std::shared_ptr<SourceImage>>(int)> guideProvider;
  // Frame-owned preparation from `store`; kept alive for the whole execution.
  // The pointers in hostWorking/point.hdrProxy are only borrowed from these.
  std::shared_ptr<SourceImage> ownedWorking;
  std::shared_ptr<SourceImage> ownedHdrProxy;
  float resizeSharpen = 0.f;  // extra output sharpening when the GPU downscales (export), 0 for frames
  // GPU only, zero readback (docs/engine/present.md): the final 8-bit picture is copied into this image, which belongs to the
  // presenter (hal::ExternalImage: VkImage + layouts + semaphores). On success FrameResult::rgba stays null and `external` is
  // set; when the GPU cannot take the frame the CPU result is returned in rgba as usual (the presenter uploads it).
  const hal::ExternalImage* gpuTarget = nullptr;
  GpuTarget outputTarget{};
  std::function<void(int,int)> onOutputSize;
  // Physical execution choices; all entry adapters share the frame's ParamSet/Graph.
  ExecMode mode = ExecMode::Whole;
  int tile = 0;
  std::size_t memoryBudget = 0;
  bool cpuOnly = false;
  bool forceStream = false;
  ResultCache* executorCache = nullptr;
  ExecStats* executionStats = nullptr;
  std::function<void()> beforeExec;
  std::function<const ImageF*(int,int,int,int)> sourceWindow;


  // CPU time the C layer spent before the engine call (film exposure match, point::resolve): reported in FrameResult::cpu
  double matchMs = 0, rendererMs = 0;
  // Video frames (docs/engine/pipeline-architecture.md section 30): non-null = the clamped, display-encoded float frame goes here instead of the
  // 8-bit rgba (CPU executor, Whole plan; the GPU executor writes 8-bit, so such a frame is always a CPU frame). FrameResult::rgba stays null.
  ImageF* outFloat = nullptr;
  // Video clips: the frame-global solves (dehaze, detail base) are found under the keys of frame index 0, i.e. they are held from the reference frame.
  bool holdSolves = false;
  // Explicit specification extent, independent of table-guide dimensions.
  // Host-only jobs default to their real working image dimensions. Callers
  // requesting another source specification provide it once, before dispatch.
  // `source` is the same contract in structured form (canonical identity/scene,
  // working extent, region parent, analysis guide extent); the legacy fields
  // remain for host-only test jobs.
  FrameSourceSpec source;
  int workingWidth = 0,workingHeight = 0;
  std::pair<int,int> workingExtent() const;
  std::uint64_t sourceIdentity() const {
    if (source.identity) return source.identity;
    return store ? store->identity() : 0;
  }
  bool sceneReferred() const {
    if (source.hasCanonical()) return source.sceneReferred;
    return store ? store->sceneReferred() : hostWorking ? hostWorking->sceneReferred : tableGuide ? tableGuide->sceneReferred : true;
  }
  // Exactly one output destination may be active (rgba is the implicit third).
  bool hasOutputTarget() const { return gpuTarget != nullptr || outputTarget.external != nullptr || bool(outputTarget.sink); }
  const SourceImage& tables() const { return *(tableGuide ? tableGuide : hostWorking); }
};

struct FrameResult {
  bool sinkOutput = false;
  std::uint8_t* rgba = nullptr;  // malloc()ed, the caller free()s
  int w = 0, h = 0;
  bool hasAnalysis = false;
  ToneAnalysis analysis;
  std::string error;
  // what this frame did (tests, edit-bench)
  enum class Bake : std::uint8_t { FullHit, LatticeReuse, LatticeBake } bake = Bake::FullHit;
  int bakeN = 0;         // lattice size the frame used (the colour lattice of its bake)
  std::string executor;  // "cpu", "vulkan" or "gles31": who produced the pixels (Full mode)
  std::string why;       // when the CPU rendered although a GPU was asked for or could have been: the reason (Unsupported text, "GPU self-test running", ...)
  bool external = false; // the pixels are in FrameJob::gpuTarget, not in rgba
  bool floatOut = false; // the pixels are in FrameJob::outFloat, not in rgba
  GpuStats gpu;          // GPU runs only
  // CPU time of this frame by stage, ms (reported by the throttled dapple_engine line): match = film exposure solve (C layer), renderer = point::resolve
  // construction (C layer), graph = ParamSet + graph + keys, tables = host tables (lattice, tone, film), exec = plan + executor incl. GPU wait
  struct CpuSplit {
    double matchMs = 0, rendererMs = 0, graphMs = 0, tablesMs = 0, execMs = 0, totalMs = 0;
    // inside tablesMs: the table nodes this frame baked (0 = cache hit) and the assembly of the frame's bake
    double latticeMs = 0, preMs = 0, toneMs = 0, overflowMs = 0, analysisMs = 0, assembleMs = 0;
  } cpu;
};

struct EngineStats {
  std::uint64_t frames = 0, fullHits = 0, latticeReuse = 0, latticeBake = 0, toneTableBuilds = 0, preBuilds = 0,
                analysisBuilds = 0;
  double graphMs = 0;  // accumulated ParamSet + build + validate + keys time
  // Full mode
  std::uint64_t planned = 0, sweeps = 0, tiles = 0, solveHits = 0, solveBuilds = 0, streamed = 0, cancelled = 0, fallbacks = 0;
  double planMs = 0, execMs = 0;
  // GPU executor (5.9): frames it produced, plans it could not run (CPU took them), transient failures, device losses
  std::uint64_t gpuFrames = 0, gpuUnsupported = 0, gpuTransients = 0, gpuLost = 0;
  // of gpuUnsupported: tiled exports of a film with the enlarger diffusion filter (a whole-frame blur, no window form, docs/engine/pipeline-architecture.md 28.3)
  std::uint64_t gpuEnlargerTiled = 0;
};

// Process-wide GPU counters (dapple_gpu_status_json).
struct GpuCounters {
  std::uint64_t frames = 0, fallbacks = 0, transients = 0, lost = 0, demotions = 0;
};
GpuCounters gpuCounters();

// Per-frame executor accounting (EngineSession::renderFrame, process-wide): which executor rendered each frame and, for CPU frames, why the GPU did
// not. JSON: {"gpuFrames":n,"cpuFrames":n,"deviceLost":n,"api":"vulkan|gles31|cpu","unsupported":{"<reason>":n,..}}. Also logged (logcat tag
// dapple_engine on Android, stderr when DAPPLE_ENGINE_LOG=1 elsewhere): once per 30 frames and on every change of executor or reason.
std::string executorStatsJson();

class EngineSession {
 public:
  EngineSession();
  bool renderFrame(FrameJob& job, FrameResult& out);
  const EngineStats& stats() const { return stats_; }
  ResultCache& cache() { return cache_; }
  // Latest-wins cancellation (5.8): bumps the ticket; a render in flight returns early (error "cancelled"). Lock-free, any thread.
  void cancel() { latest_.fetch_add(1, std::memory_order_relaxed); }
  std::uint64_t ticket() const { return latest_.load(std::memory_order_relaxed); }
  const std::atomic<std::uint64_t>* cancelCell() const { return &latest_; }  // work outside the executors polls it too (streaming export)

  // Export / reference render (Full graph, exact variant: per-pixel tone + colour, always full quality) into RGB8.
  // mode = TiledExport splits the frame into tiles of `tile` px (0 = from the memory budget). false: failed (error in `err`).
  struct ExactOptions {
    ExecMode mode = ExecMode::Whole;
    int tile = 0;
    std::size_t memBudget = 512u << 20;
    bool spatial = true;
    bool hasProxy = false;
    // false (export): the frame-global solves are cached in a private cache that lives for this call only. A solve is keyed by
    // the node keys of the frame; an export has no LUT identity or other pointer-valued context that could make two different
    // renders share a key, and it never hits anyway. true: the session cache (tests of the sweep pruning).
    bool sessionCache = false;
    // Test hook: runs after the cancel ticket was taken and before execution (a deterministic cancel point).
    std::function<void()> beforeExec;
    // Non-null: the clamped, display-encoded float frame goes here instead of the 8-bit `out` (Whole plans; analysis, swatches).
    ImageF* outFloat = nullptr;
    // Streaming export (docs/engine/pipeline-architecture.md section 42): set = `src` carries the size and metadata only (no pixels, its analyses
    // come from point::setAnalysisSources); sourceWindow(sx0, sy0, sx1, sy1) returns the source pixels of that rect (window pixel (0, 0) =
    // (sx0, sy0); valid until the next call; null aborts) and rows(y0, n, rgb) receives every finished band of the output in order (RGB8, width * 3
    // bytes per row; false aborts). TiledExport with `tile` rows per band; the GPU executor is not tried here; `out` gets the size, no pixels.
    std::function<const ImageF*(int sx0, int sy0, int sx1, int sy1)> sourceWindow;
    std::function<bool(int y0, int n, const std::uint8_t* rgb)> rows;
  };
  bool renderExact(const EditParams& params, const engine::point::Params& point, const SourceImage& src, const ExactOptions& opt,
                   Image8& out, std::string* err = nullptr, ExecStats* stats = nullptr);

  // The graph of the last frame (diagnostics, tests): the one graph the frame was built, tabled, planned and executed from.
  const Graph& lastGraph() const { return graph_; }

  // ---- GPU executor selection (5.9) ----------------------------------------------------------------------------------------------
  // Tests / start-up self-test: run exactly this executor instead of the provider's, and force it (a plan it cannot run is an
  // error of the frame, not a CPU fallback). nullptr = back to the provider.
  void useGpuExecutor(IGpuExecutor* x, bool force);
  // Test seam: the next `count` GPU runs of this session fail with this classification before touching the device.
  void injectGpuFailure(GpuFailure f, int count);

 private:
  // The frame's blocks before the bake (the builder's wiring), at the size of the executor tried first.
  struct FrameDraft {
    bool gpu=false;
    point::Blocks point;
    std::shared_ptr<const local::Frame> local;
    FrameBlocks blocks;
    FrameView view() const { return FrameView{&point, &blocks}; }
  };
  FrameDraft draftFrame(const FrameJob& job,bool gpu) const;
  bool gpuUsable(const FrameJob& job) const;
  // One plan on the GPU with the selection of 5.9. 0 = out filled, 1 = CPU takes the frame, -1 = failed (forced), -2 = cancelled.
  int runOnGpu(const GpuRun& run, GpuOut& out);
  int renderGpu(FrameJob& job, const ParamSet& ps, const BakedLut& bake, const FrameDraft& draft, FrameResult& out);
  std::shared_ptr<const std::vector<float>> overflowFor(const ParamSet& ps, int n);
  hal::Api gpuLastApi_ = hal::Api::Null;
  IGpuExecutor* gpuExecutor();
  std::unique_ptr<IGpuExecutor> gpuOwned_;
  std::uint64_t gpuGen_ = 0;
  IGpuExecutor* gpuOverride_ = nullptr;
  bool gpuForce_ = false;
  std::string gpuWhy_;  // last reason for not using the GPU (diagnostics)
  std::string frameWhy_;  // reason the GPU did not render the frame being rendered (reset by renderFrame; FrameResult::why)

  // The HostTable stage (host_tables.cpp): evaluates the table nodes of `graph_` through their CpuImpl::bake (cached in the ResultCache
  // under the effective node keys) and assembles the frame's BakedLut.
  std::shared_ptr<const BakedLut> runHostTables(FrameJob& job, const ParamSet& ps, int n, FrameResult& out);

  // 0 = out.rgba is the frame, 1 = not supported here (an explicit engine error), -1 = failed / cancelled (out.error)
  int renderFull(FrameJob& job, const ParamSet& ps, const BakedLut& bake, const FrameDraft& draft, FrameResult& out);

  std::uint64_t id_;
  std::atomic<std::uint64_t> latest_{1};
  ResultCache cache_;
  EngineStats stats_;
  Graph graph_;

 public:
  // The Resize node: the session source resampled to `longEdge` (CpuImpl::bake of Resize, cached in the session's ResultCache under its
  // host budget, least recently used by cost first out). Null when the source is not larger than `longEdge` (the caller reads `full` itself).
  // The returned image stays valid while the caller holds it, whatever the cache does.
  // cacheLarge = false (exports, previews): a copy of more than 64 MB is returned but not kept.
  std::shared_ptr<const SourceImage> resizedSource(const SourceImage& full, int longEdge, bool cacheLarge = true);

 private:
  std::mutex resizeMtx_;
};

// One-shot reference-quality renders for callers that have no DappleSession (CLI, developer, tone analysis, swatches): a private
// EngineSession, the exact variant of the Full graph through the Planner and the CpuExecutor (frames above 16 MP in tiles). The old
// `point` carries the resolved point parameters (point::resolve). `spatial` = false skips the neighbourhood stages. False: failed (error in `err`).
bool renderImage8(const EditParams& params, const CameraProfile& camera, const Lut3D* lut, const SourceImage& src, Image8& out,
                  std::string* err = nullptr, float toneReach = 1.f);
bool renderImageF(const EditParams& params, const CameraProfile& camera, const Lut3D* lut, const SourceImage& src, bool spatial,
                  ImageF& out, std::string* err = nullptr);

// Process-wide summary for dapple_engine_info_json().
std::string infoJson();

}  // namespace dapple::engine
