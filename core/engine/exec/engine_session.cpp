// EngineSession: the frame policy (docs/engine/pipeline-architecture.md section 3, 5.9, section 50). One graph per frame: built from the
// frame's draft blocks (the families' blocks resolved before the bake, at the size of the executor tried first), its table nodes evaluated
// (host_tables.cpp), then planned and run on the GPU executor where it supports the plan (gpu_dispatch.cpp), else on the CPU executor. Nodes
// whose bound blocks turn out to be the identity (HDR once the tone table is known) are elided by the planner.
#include "engine/exec/engine_session.h"

#include "dapple/image.h"
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <optional>
#include <string>
#if defined(__ANDROID__)
#include <android/log.h>
#include <sys/system_properties.h>
#endif

#include "engine/exec/cpu_executor.h"
#include "engine/exec/engine_session_internal.h"
#include "src/adjustments/local/local_eval.h"
#include "engine/nodes/film/frame_trace.h"
#include "engine/exec/sched_diag.h"
#include "src/support/parallel.h"
#include "src/adjustments/warp/warp_field.h"
#include "src/image/resize_rows.h"

namespace dapple::engine::filmnode {
void filmAsyncTableStats(unsigned long long*, unsigned long long*, unsigned long long*);
}
namespace dapple::engine {

namespace session {

Totals& totals() {
  static Totals t;
  return t;
}

Hash128 combine(const Hash128& a, const Hash128& b) {
  Hasher h;
  h.hash(a);
  h.hash(b);
  return h.finish();
}

Hash128 withOrder(const Hash128& family, int order) {
  Hasher h;
  h.hash(family);
  h.i32(order);
  return h.finish();
}

void gpuLog(const char* what, const std::string& why) {
#if defined(__ANDROID__)
  __android_log_print(ANDROID_LOG_WARN, "dapple-gpu", "%s: %s", what, why.c_str());
#else
  std::fprintf(stderr, "dapple-gpu: %s: %s\n", what, why.c_str());
#endif
}


void addStats(EngineStats& st, const ExecStats& es) {
  st.sweeps += std::uint64_t(es.sweeps);
  st.tiles += std::uint64_t(es.tiles);
  st.solveHits += std::uint64_t(es.solveHits);
  st.solveBuilds += std::uint64_t(es.solveBuilds);
  st.streamed += es.streamed ? 1 : 0;
}

PlanRequest request(int w, int h, ExecMode mode, int tile, std::size_t budget, const FrameView& view) {
  PlanRequest rq;
  rq.frameW = w;
  rq.frameH = h;
  rq.mode = mode;
  rq.tile = tile;
  rq.memBudget = budget;
  rq.view = view;
  return rq;
}

void keyGraph(Graph& g, const ParamSet& ps, bool holdSolves) {
  if (holdSolves) g.computeKeysHoldingSolves(ps);
  else g.computeKeys(ps);
}

void notePlanned(EngineStats& st, double ms) {
  st.planMs += ms;
  totals().planUs.fetch_add(std::uint64_t(ms * 1000.0), std::memory_order_relaxed);
  ++st.planned;
  totals().planned.fetch_add(1, std::memory_order_relaxed);
}

}  // namespace session

using session::Clock;
using session::msSince;
using session::totals;

namespace {

std::atomic<std::uint64_t> g_nextId{1};

// ---- per-frame executor accounting + throttled log (executorStatsJson, docs/engine/pipeline-architecture.md 24) --------------------------------
struct ExecLog {
  std::mutex mu;
  std::map<std::string, std::uint64_t> reasons;  // CPU frames by the reason the GPU did not render them (at most kMaxReasons distinct texts)
  std::uint64_t gpu = 0, cpu = 0, sinceLog = 0;
  double maxTotalMs = 0;  // slowest frame since the last log line
  std::string lastExec, lastReason;
};
constexpr std::size_t kMaxReasons = 48;
ExecLog& execLog() {
  static ExecLog* l = new ExecLog;  // leaked: frames may still be counted while statics are destroyed
  return *l;
}

bool engineLogOn() {
#if defined(__ANDROID__)
  return true;
#else
  const char* e = std::getenv("DAPPLE_ENGINE_LOG");
  return e && e[0] == '1';
#endif
}

void diagLine(const std::string& l) {
#if defined(__ANDROID__)
  __android_log_print(ANDROID_LOG_INFO, "dapple_sched", "%s", l.c_str());
#else
  std::fprintf(stderr, "dapple_sched: %s\n", l.c_str());
#endif
}

// debug.dapple.diag_sched / DAPPLE_DIAG_SCHED (section 56): at most every 2 s, from the thread that ran a frame, the placement of that thread and of
// the pools' workers, and a fixed workload timed three ways (threads spawned by this thread on every cpu, this thread alone, the frame pool).
void schedReport() {
  static std::atomic<std::int64_t> last{0};
  const std::int64_t now = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now().time_since_epoch()).count();
  std::int64_t prev = last.load();
  if (now - prev < 2000 || !last.compare_exchange_strong(prev, now)) return;
  std::string l = "frame thread " + sched::describe(sched::placementOf());
  auto pool = [&](const char* name, ThreadPool& p) {
    l += std::string(" | ") + name + " " + std::to_string(p.size()) + ":";
    for (int t : p.workerTids()) {
      const sched::Placement q = sched::placementOf(t);
      char b[96];
      std::snprintf(b, sizeof b, " [n%d c%d %llx %s]", q.nice, q.cpus, (unsigned long long)q.mask, q.cpuset.c_str());
      l += b;
    }
  };
  pool("pool", ThreadPool::instance());
  pool("bgpool", ThreadPool::background());
  const double spawned = sched::fixedWorkMs(0), single = sched::fixedWorkMs(1, 32);
  std::atomic<std::uint32_t> sink{0};
  const auto t0 = Clock::now();
  ThreadPool::instance().run(256, 1, [&](int a, int b) {
    for (int i = a; i < b; ++i) {
      float x = 1.0f + float(i) * 1e-6f, y = 0.999f;
      for (int k = 0; k < 200000; ++k) x = x * y + 1e-4f, y = y * 0.99999f + 1e-5f;
      sink.fetch_add(std::uint32_t(x * 1000.f), std::memory_order_relaxed);
    }
  });
  const double onPool = msSince(t0);
  char b[200];
  std::snprintf(b, sizeof b, " | work256 spawned-all %.1f ms, pool %.1f ms, single-thread 32 chunks %.1f ms", spawned, onPool, single);
  diagLine(l + b);
}

std::string jsonStr(const std::string& s) {
  std::string o;
  for (char c : s) {
    if (c == '"' || c == '\\') o.push_back('\\');
    if (static_cast<unsigned char>(c) >= 32) o.push_back(c);
  }
  return o;
}

// One frame of the engine finished: count it and log "frame WxH tier film exec reason" once per 30 frames and whenever the executor or reason changes.
void noteFrame(const FrameJob& job, const FrameResult& out) {
  const std::string exec = out.executor.empty() ? "cpu" : out.executor;
  const bool onGpu = exec == "vulkan" || exec == "gles31" || exec == "metal";
  const std::string reason = onGpu ? std::string() : (out.why.empty() ? std::string("none given") : out.why);
  ExecLog& L = execLog();
  bool doLog = false;
  bool lumaProp = false;
  double maxMs = 0;
  std::uint64_t g = 0, cp = 0;
  {
    std::lock_guard<std::mutex> lk(L.mu);
    if (onGpu) ++L.gpu;
    else {
      ++L.cpu;
      auto it = L.reasons.find(reason);
      if (it != L.reasons.end()) ++it->second;
      else ++L.reasons[L.reasons.size() < kMaxReasons ? reason : std::string("(other)")];
    }
    L.maxTotalMs = std::max(L.maxTotalMs, out.cpu.totalMs);
    const bool changed = exec != L.lastExec || reason != L.lastReason;
    static const bool every = std::getenv("DAPPLE_FRAME_PROFILE") != nullptr;  // one line per frame (bench)
    // one line per frame on a phone too: `setprop debug.dapple.frame_profile 1` (read per frame, a cheap property lookup)
    bool everyProp = false;
#if defined(__ANDROID__)
    {
      char pv[PROP_VALUE_MAX] = {0};
      everyProp = __system_property_get("debug.dapple.frame_profile", pv) > 0 && (pv[0] == '1' || pv[0] == '2');
      lumaProp = everyProp && pv[0] == '2';  // '2': also the film values and the luminance of the frame (the view then reads the picture back)
    }
#endif
    // a frame whose CPU side alone took over 25 ms is always logged (wave 8: any frame over 33 ms in a drag must be attributable from logcat)
    const bool slow = out.cpu.totalMs > 25.0;
    doLog = changed || ++L.sinceLog >= 30 || every || everyProp || slow;
    if (doLog) {
      L.sinceLog = 0;
      maxMs = L.maxTotalMs;
      L.maxTotalMs = 0;
      L.lastExec = exec;
      L.lastReason = reason;
    }
    g = L.gpu;
    cp = L.cpu;
  }
  if (sched::diagSched()) schedReport();
  if (lumaProp) {  // debug.dapple.frame_profile=2: what the frame showed (film exposure values, table generation, luminance of the picture)
    dapple::ftrace::S().on.store(true);
    dapple::ftrace::Rec r;
    {
      std::lock_guard<std::mutex> lk(dapple::ftrace::S().m);
      r = dapple::ftrace::S().cur;
    }
    double mean = -1, med = -1;
    if (out.rgba && out.w > 0 && out.h > 0) {
      std::uint32_t hist[256] = {0};
      const std::size_t n = std::size_t(out.w) * std::size_t(out.h);
      const std::size_t step = std::max<std::size_t>(1, n / 60000);
      double sum = 0;
      std::size_t cnt = 0;
      for (std::size_t i = 0; i < n; i += step) {
        const std::uint8_t* p = out.rgba + i * 4;
        const int y = int((p[0] * 2126 + p[1] * 7152 + p[2] * 722) / 10000);
        ++hist[y];
        sum += y;
        ++cnt;
      }
      std::size_t acc = 0;
      int m = 0;
      for (; m < 255; ++m) {
        acc += hist[m];
        if (acc * 2 >= cnt) break;
      }
      mean = sum / double(cnt) / 255.0;
      med = double(m) / 255.0;
    }
    char b[320];
    std::snprintf(b, sizeof b, "film_trace stock=%s mk=%d ev=%.4f pev=%.4f pk=%d gen=%llu wgen=%llu luma_mean=%.5f luma_med=%.5f p50=%.4f", r.stock, r.matchKind, double(job.params.filmKeyEv),
                  double(job.params.filmPrintEv), r.printKind, (unsigned long long)r.printGen, (unsigned long long)r.wantedGen, mean, med, double(out.analysis.p50));
#if defined(__ANDROID__)
    __android_log_print(ANDROID_LOG_INFO, "dapple_engine", "%s", b);
#else
    std::fprintf(stderr, "dapple_engine: %s\n", b);
#endif
  }
  if (!doLog || !engineLogOn()) return;
  const SpatialQuality q = job.fastOptions.spatial;
  const char* tier = q == SpatialQuality::Interactive ? "interactive" : q == SpatialQuality::Full ? "full" : "off";
  char line[512];
  const FrameResult::CpuSplit& c = out.cpu;
  int n = std::snprintf(line, sizeof line, "frame %dx%d tier=%s film=%s exec=%s%s%s | gpu %llu cpu %llu", out.w, out.h, tier, engine::point::filmActive(job.point.p) ? "on" : "off",
                        exec.c_str(), onGpu ? "" : " reason=", onGpu ? "" : reason.c_str(), (unsigned long long)g, (unsigned long long)cp);
  // where the CPU side of the frame went (ms): match = film exposure solve, renderer = point::resolve, graph, tables, exec = plan + executor incl. GPU wait
  if (n > 0 && n < int(sizeof line))
    std::snprintf(line + n, sizeof line - std::size_t(n), " | cpu_ms %.1f (match %.1f point %.1f graph %.1f tables %.1f exec %.1f; prep %.1f turn %.1f upload %.1f gpu %.1f) max %.1f",
                  c.totalMs, c.matchMs, c.rendererMs, c.graphMs, c.tablesMs, c.execMs, out.gpu.prepMs, out.gpu.turnWaitMs, out.gpu.uploadMs, out.gpu.gpuMs,
                  std::max(maxMs, c.totalMs));
  if (const std::size_t len = std::strlen(line); len + 96 < sizeof line)  // inside `tables`: the table nodes baked this frame and the bake assembly
    std::snprintf(line + len, sizeof line - len, " | tables_ms lat %.1f pre %.1f tone %.1f ov %.1f an %.1f asm %.1f", c.latticeMs, c.preMs, c.toneMs, c.overflowMs,
                  c.analysisMs, c.assembleMs);
  if (engine::point::filmActive(job.point.p)) {  // background print tables of the film drag (wave 8): frames that used the previous step, tables finished, requests
    unsigned long long su = 0, bk = 0, rq = 0;
    filmnode::filmAsyncTableStats(&su, &bk, &rq);
    const std::size_t len = std::strlen(line);
    if (len + 64 < sizeof line) std::snprintf(line + len, sizeof line - len, " | film_tables stale %llu baked %llu requested %llu", su, bk, rq);
  }
  if (onGpu && sched::diagUpload()) {  // debug.dapple.diag_upload (section 56): the parts of uploadMs, resized-source builds, pool image creations
    const auto& g2 = out.gpu;
    char u[300];
    std::snprintf(u, sizeof u, "up res %.1f rsz %.1f(%d) film %.1f tab %.1f (begin %.1f wait %.1f) aux %.1f loc %.1f rec %.1f sub %.1f (graph %.1f queue %.1f) wait %.1f trim %.1f poolNew %d",
                  g2.residentMs, g2.resizeMs, g2.resizeBuilt, g2.filmUpMs, g2.tablesUpMs, g2.bufBeginMs, g2.bufWaitMs, g2.auxMs, g2.localMs, g2.recordMs, g2.submitMs,
                  g2.graphRecMs, g2.queueSubmitMs, g2.waitMs, g2.trimMs, g2.poolCreated);
#if defined(__ANDROID__)
    __android_log_print(ANDROID_LOG_INFO, "dapple_engine", "frame %dx%d %s", out.w, out.h, u);
#else
    std::fprintf(stderr, "dapple_engine: frame %dx%d %s\n", out.w, out.h, u);
#endif
  }
#if defined(__ANDROID__)
  __android_log_print(ANDROID_LOG_INFO, "dapple_engine", "%s", line);
#else
  std::fprintf(stderr, "dapple_engine: %s\n", line);
#endif
}

// SessionCtx::gainFn: white balance x exposure of the Gain node (what the film folds into its input matrix)
struct GainCtx {
  const CameraProfile* camera;
  bool sceneReferred;
};
void gainOf(const void* user, const EditParams& e, float out[3]) {
  const auto* g = static_cast<const GainCtx*>(user);
  engine::point::inputGain(e, *g->camera, g->sceneReferred, out);
}

}  // namespace

std::string executorStatsJson() {
  ExecLog& L = execLog();
  std::string j;
  std::string api;
  {
    std::lock_guard<std::mutex> lk(L.mu);
    api = L.lastExec.empty() ? "none" : L.lastExec;
    j = "{\"gpuFrames\":" + std::to_string(L.gpu) + ",\"cpuFrames\":" + std::to_string(L.cpu) + ",\"deviceLost\":" + std::to_string(totals().gpuLost.load()) +
        ",\"demotions\":" + std::to_string(totals().gpuDemotions.load()) + ",\"api\":\"" + api + "\",\"lastReason\":\"" + jsonStr(L.lastReason) + "\",\"unsupported\":{";
    bool first = true;
    for (const auto& kv : L.reasons) {
      j += std::string(first ? "" : ",") + "\"" + jsonStr(kv.first) + "\":" + std::to_string(kv.second);
      first = false;
    }
  }
  const local::Counters lc = local::counters();  // local adjustments (docs section 40): plane builds / cache hits
  j += "},\"local\":{\"binds\":" + std::to_string(lc.binds) + ",\"brushBuilds\":" + std::to_string(lc.brushBuilds) +
       ",\"brushPrefixHits\":" + std::to_string(lc.brushPrefixHits) + ",\"rasterBuilds\":" + std::to_string(lc.rasterBuilds) +
       ",\"guideBuilds\":" + std::to_string(lc.guideBuilds) + ",\"planeHits\":" + std::to_string(lc.planeHits);
  return j + "}}";
}

EngineSession::EngineSession() : id_(g_nextId.fetch_add(1)) {}

FrameSourceSpec frameSourceSpec(const SourceStore& store, int workingWidth, int workingHeight,
                                const RenderRegion& region, bool completeWorking, int analysisEdge) {
  FrameSourceSpec spec;
  spec.canonicalWidth = store.width();
  spec.canonicalHeight = store.height();
  spec.workingWidth = workingWidth;
  spec.workingHeight = workingHeight;
  spec.region = region;
  spec.identity = store.identity();
  spec.sceneReferred = store.sceneReferred();
  spec.completeWorking = completeWorking;
  spec.analysisEdge = analysisEdge;
  return spec;
}

namespace {
Result<std::shared_ptr<SourceImage>> frameGuide(const FrameJob& job, int edge) {
  if (edge <= 0) return fail("invalid frame guide extent");
  try {
    if (job.guideProvider) return job.guideProvider(edge);
  } catch (const std::exception& e) {
    return fail(std::string("frame guide: ") + e.what());
  }
  if (job.store && job.store->hasGuide()) return job.store->guide(edge);
  return fail("frame source has no bounded guide provider");
}

// The complete working image is prepared once, by the engine, from the
// canonical store with the ordinary banded resize. It is never a guide.
Result<std::shared_ptr<SourceImage>> materializeWorking(const FrameJob& job, int width, int height) {
  if (!job.store || width <= 0 || height <= 0) return fail("frame working source is unavailable");
  const auto geometry = ::dapple::resize::geom(job.store->width(), job.store->height(), std::max(width, height));
  if (geometry.dw != width || geometry.dh != height) return fail("frame working source specification mismatch");
  auto image = std::make_shared<SourceImage>();
  image->meta = job.tableGuide ? job.tableGuide->meta : ShotMetadata{};
  image->sceneReferred = job.store->sceneReferred();
  image->linear = ImageF(width, height);
  ImageF band;
  int bandFirst = 0, bandLast = 0;
  for (int y = 0; y < height; ++y) {
    int first = 0, last = 0;
    ::dapple::resize::rowSpan(geometry, y, first, last);
    if (first < bandFirst || last > bandLast) {
      bandFirst = first;
      bandLast = std::min(job.store->height(), std::max(last, first + 64));
      auto rows = job.store->readRows(bandFirst, bandLast - bandFirst);
      if (!rows) return std::unexpected(rows.error());
      band = std::move(*rows);
    }
    if (geometry.copy) {
      std::copy_n(band.row(y - bandFirst), std::size_t(width) * 3, image->linear.row(y));
    } else {
      ::dapple::resize::row(geometry, y, [&](int row) { return band.row(row - bandFirst); }, image->linear.row(y));
    }
  }
  return image;
}

// Two-level bounded area reduction for the HDR field: canonical -> working
// (g1) -> min(working,512) (g2), without materializing the whole working
// image. g2's rows are produced from a sliding source band; each needed g1
// row is computed once and cached for the g2 row that consumes it.
Result<std::shared_ptr<SourceImage>> materializeHdrProxy(const FrameJob& job, int width, int height) {
  if (!job.store || width <= 0 || height <= 0) return fail("HDR proxy has no canonical source");
  const auto g1 = ::dapple::resize::geom(job.store->width(), job.store->height(), std::max(width, height));
  if (g1.dw != width || g1.dh != height) return fail("HDR working geometry mismatch");
  const auto g2 = ::dapple::resize::geom(width, height, 512);
  auto image = std::make_shared<SourceImage>();
  image->meta = job.tableGuide ? job.tableGuide->meta : ShotMetadata{};
  image->sceneReferred = job.store->sceneReferred();
  image->linear = ImageF(g2.dw, g2.dh);
  std::map<int, ImageF> workingRows;
  ImageF band;
  int bandFirst = 0, bandLast = 0;
  std::string failure;
  auto ensureRow = [&](int workingRow) -> const float* {
    if (auto found = workingRows.find(workingRow); found != workingRows.end()) return found->second.row(0);
    int first = 0, last = 0;
    ::dapple::resize::rowSpan(g1, workingRow, first, last);
    if (first < bandFirst || last > bandLast) {
      bandFirst = first;
      bandLast = std::min(job.store->height(), std::max(last, first + 64));
      auto rows = job.store->readRows(bandFirst, bandLast - bandFirst);
      if (!rows) { failure = rows.error().message; return nullptr; }
      band = std::move(*rows);
    }
    ImageF row(1, width);
    if (g1.copy) {
      std::copy_n(band.row(workingRow - bandFirst), std::size_t(width) * 3, row.row(0));
    } else {
      ::dapple::resize::row(g1, workingRow, [&](int sourceRow) { return band.row(sourceRow - bandFirst); }, row.row(0));
    }
    auto [it, inserted] = workingRows.emplace(workingRow, std::move(row));
    return it->second.row(0);
  };
  std::size_t peakCachedRows = 0;
  for (int y = 0; y < g2.dh; ++y) {
    int first = 0, last = 0;
    ::dapple::resize::rowSpan(g2, y, first, last);
    for (int r = first; r < last; ++r)
      if (!ensureRow(r)) return fail(failure.empty() ? "HDR proxy working row unavailable" : failure);
    if (g2.copy) {
      std::copy_n(ensureRow(y), std::size_t(g2.dw) * 3, image->linear.row(y));
    } else {
      ::dapple::resize::row(g2, y, [&](int r) { return ensureRow(r); }, image->linear.row(y));
    }
    // Retain only rows overlapping the next output row's footprint. This is
    // the bounded-row cache: never the whole working image.
    int nextFirst = first;
    if (y + 1 < g2.dh) {
      int nextLast = last;
      ::dapple::resize::rowSpan(g2, y + 1, nextFirst, nextLast);
    } else {
      nextFirst = last;
    }
    for (auto it = workingRows.begin(); it != workingRows.end() && it->first < nextFirst;)
      it = workingRows.erase(it);
    peakCachedRows = std::max(peakCachedRows, workingRows.size());
    if (workingRows.size() > 64)
      return fail("HDR proxy working row cache exceeded its local bound");
  }
  (void)peakCachedRows;
  return image;
}
}  // namespace

std::pair<int,int> FrameJob::workingExtent() const {
  if (source.workingWidth > 0 && source.workingHeight > 0) return {source.workingWidth,source.workingHeight};
  if (workingWidth > 0 && workingHeight > 0) return {workingWidth,workingHeight};
  if (hostWorking) return {hostWorking->linear.width,hostWorking->linear.height};
  return store ? std::pair{store->width(),store->height()} : std::pair{0,0};
}

// Both executors bind the same working specification. HDR is bound after the tone table is available.
EngineSession::FrameDraft EngineSession::draftFrame(const FrameJob& job,bool gpu) const {
  FrameDraft d;d.gpu=gpu;
  const auto [rw,rh]=job.workingExtent();
  d.point = engine::point::resolveFrame(job.point, rw, rh, job.sceneReferred(), job.fastOptions, job.hostWorking,job.request.exact);
  if (job.hostWorking) d.local = localadj::bind(job.point.p, *job.hostWorking, job.fastOptions.spatial == SpatialQuality::Interactive);
  if (job.resizeSharpen > 0.f && job.store && (rw < job.store->width() || rh < job.store->height())) d.point.resizeSharpen = job.resizeSharpen;  // adds the Detail node
  d.blocks = resolveFrameBlocks(job.point.p, point::facts(d.point, job.fastOptions, job.sceneReferred()), {d.local.get(), d.point.warp.field.get()});
  return d;
}

int EngineSession::renderFull(FrameJob& job,const ParamSet& ps,const BakedLut& bake,const FrameDraft& draft,FrameResult& out){
  if(draft.gpu){const int result=renderGpu(job,ps,bake,draft,out);if(result!=1)return result;}
  const auto ticket=latest_.load(std::memory_order_relaxed);
  // A backend binding consumes this same immutable source and specification.
  // It never reopens a file, re-enters CAPI, or rebuilds parameters/logic graph.
  std::shared_ptr<SourceImage> owned;
  const auto [workingWidth,workingHeight]=job.workingExtent();
  const SourceImage* source=job.hostWorking;
  if(source&&(source->linear.width!=workingWidth||source->linear.height!=workingHeight))source=nullptr;
  std::unique_ptr<MemorySourceStore> hostStore;
  SourceStore* bindingStore=job.store;
  if(!bindingStore&&job.hostWorking){hostStore=std::make_unique<MemorySourceStore>(*job.hostWorking);bindingStore=hostStore.get();}
  if(!source){
    if(!bindingStore){out.error="CPU binding has no canonical source";return -1;}
    auto geometry=::dapple::resize::geom(bindingStore->width(),bindingStore->height(),std::max(workingWidth,workingHeight));
    if(geometry.dw!=workingWidth||geometry.dh!=workingHeight){out.error="CPU binding source specification mismatch";return -1;}
    owned=std::make_shared<SourceImage>();owned->meta=job.tables().meta;owned->sceneReferred=bindingStore->sceneReferred();
    owned->linear=ImageF(workingWidth,workingHeight);
    ImageF rowBand;int bandFirst=0,bandLast=0;
    for(int y=0;y<workingHeight;++y){
      if(latest_.load(std::memory_order_relaxed)!=ticket){out.error="cancelled";return -1;}
      int first,last;::dapple::resize::rowSpan(geometry,y,first,last);
      if(first<bandFirst||last>bandLast){
        bandFirst=first;bandLast=std::min(bindingStore->height(),std::max(last,first+64));
        auto rows=bindingStore->readRows(bandFirst,bandLast-bandFirst);
        if(!rows){out.error=rows.error().message;return -1;}
        rowBand=std::move(*rows);
      }
      if(geometry.copy)std::copy_n(rowBand.row(y-bandFirst),std::size_t(workingWidth)*3,owned->linear.row(y));
      else ::dapple::resize::row(geometry,y,[&](int row){return rowBand.row(row-bandFirst);},owned->linear.row(y));
    }
    source=owned.get();
  }
  // The CPU binding consumes the draft the frame already resolved, and the local adjustments bound to that same source.
  // If the host working image had to be replaced by a store-backed one (specification mismatch), resolve the blocks and
  // local binding against the CPU source instead, but keep the frame specification the graph was built from (resizeSharpen).
  const bool reuseDraft = !job.hostWorking || source == job.hostWorking;
  point::Blocks rebased;
  std::shared_ptr<const local::Frame> rebasedLocal;
  if (!reuseDraft) {
    rebased = point::resolveFrame(job.point, source->linear.width, source->linear.height, source->sceneReferred,
                                  job.fastOptions, source, job.request.exact);
    rebased.resizeSharpen = draft.point.resizeSharpen;
    rebasedLocal = localadj::bind(job.point.p, *source, job.fastOptions.spatial == SpatialQuality::Interactive);
  }
  const point::Blocks& frameBlocks = reuseDraft ? draft.point : rebased;
  const std::shared_ptr<const local::Frame>& frameLocal = reuseDraft ? draft.local : rebasedLocal;
  const point::CpuFrame::Resolved resolved{frameBlocks, frameLocal};
  point::CpuFrame frame(job.point,*source,job.request.exact?nullptr:&bake,job.fastOptions,resolved);
  if(!frame.valid()){out.error="CPU source binding is invalid";return -1;}
  const FrameBlocks blocks=frame.frameBlocks();const FrameView view{&frame.blocks(),&blocks};
  const bool sink=bool(job.outputTarget.sink);
  ResultCache& cache=job.executorCache?*job.executorCache:cache_;
  auto request=session::request(frame.width(),frame.height(),sink?ExecMode::TiledExport:job.mode,
                                job.tile>0?job.tile:sink?512:0,job.memoryBudget,view);
  request.filmTiles=bool(job.sourceWindow)||(std::getenv("DAPPLE_FILM_TILES")&&std::getenv("DAPPLE_FILM_TILES")[0]=='1');
  const auto planStart=Clock::now();
  Plan plan=Planner::plan(graph_,request,&cache);
  if(job.sourceWindow&&job.tile>0&&!std::getenv("DAPPLE_EXPORT_STREAM_TILE")){
    const int want=std::min(1024,(2*plan.maxHalo()+63)/64*64);
    if(want>job.tile&&plan.grid.nx*plan.grid.ny>1){request.tile=want;plan=Planner::plan(graph_,request,&cache);}
  }
  session::notePlanned(stats_,msSince(planStart));
  if(plan.unsupported){out.error="same frame graph is unsupported by the CPU backend";return -1;}
  const int width=frame.width(),height=frame.height();
  std::vector<std::uint8_t> band;
  auto* rgba=(!sink&&!job.outFloat)?static_cast<std::uint8_t*>(std::malloc(std::size_t(width)*height*4)):nullptr;
  if(!sink&&!job.outFloat&&!rgba){out.error="out of memory";return -1;}
  ExecEnv env{frame,graph_,cache,CancelToken{&latest_,ticket},rgba,4,job.outFloat};
  if(sink){
    const int rows=plan.grid.nx*plan.grid.ny==1?height:std::min(height,plan.grid.tile);
    band.resize(std::size_t(width)*rows*4);env.out=band.data();
    env.bandDone=[&](int first,int last){return job.outputTarget.sink(0,first,width,last-first,band.data(),std::size_t(width)*4);};
  }
  int winX0=0,winY0=0,winX1=0,winY1=0;bool haveWin=false;
  std::string filmWhy;
  if(job.sourceWindow){
    const int W=width;
    auto useWindow = [&](int sx0, int sy0, int sx1, int sy1) {
      if (haveWin && sx0 >= winX0 && sy0 >= winY0 && sx1 <= winX1 && sy1 <= winY1) return true;
      frame.setSourceWindow(nullptr, 0, 0);
      haveWin = false;
      const ImageF* w = job.sourceWindow(sx0, sy0, sx1, sy1);
      if (!w || w->width != sx1 - sx0 || w->height != sy1 - sy0) return false;
      frame.setSourceWindow(w, sx0, sy0);
      winX0 = sx0, winY0 = sy0, winX1 = sx1, winY1 = sy1;
      haveWin = true;
      return true;
    };
    frame.setSourceProvider(useWindow);
    env.filmBegin = [&] { return frame.filmStreamBegin(&filmWhy); };
    env.filmRows = [&](int y0, int y1, ImageF& o) { return frame.filmStreamRows(y0, y1, o); };
    env.filmAux = [&](int x0, int y0, int x1, int y1, const local::AuxTarget& a) { return frame.filmStreamAux(x0, y0, x1, y1, a); };
    env.prepare = [&, W](const TileWin& tw) {  // W is a block local: capture it by value, the executor runs after the block
      // the plan's source window of the tile (the same the GPU executor streams)
      int sx0 = tw.source.x0, sy0 = tw.source.y0, sx1 = tw.source.x1, sy1 = tw.source.y1;
      if (haveWin && sx0 >= winX0 && sy0 >= winY0 && sx1 <= winX1 && sy1 <= winY1) return true;
      // the source of the whole band row when that is not much more than the band (no or quarter-turn geometry), else of this tile alone
      const int y0 = tw.work.y0, y1 = tw.work.y1;
      int bx0, by0, bx1, by1;
      frame.sourceRect(0, y0, W, y1, bx0, by0, bx1, by1);
      if (double(bx1 - bx0) * double(by1 - by0) <= 2.5 * double(W) * double(y1 - y0)) sx0 = bx0, sy0 = by0, sx1 = bx1, sy1 = by1;
      frame.setSourceWindow(nullptr, 0, 0);
      haveWin = false;
      const ImageF* w = job.sourceWindow(sx0, sy0, sx1, sy1);
      if (!w || w->width != sx1 - sx0 || w->height != sy1 - sy0) return false;
      frame.setSourceWindow(w, sx0, sy0);
      winX0 = sx0, winY0 = sy0, winX1 = sx1, winY1 = sy1;
      haveWin = true;
      return true;
    };
  }
  if(job.beforeExec)job.beforeExec();
  ExecStats stats;const auto result=CpuExecutor::run(plan,env,&stats);session::addStats(stats_,stats);
  if(job.executionStats)*job.executionStats=stats;
  if(job.sourceWindow){frame.setSourceWindow(nullptr,0,0);frame.setSourceProvider(nullptr);}
  if(result!=Status::Ok){if(result==Status::Cancelled){++stats_.cancelled;totals().cancelled.fetch_add(1,std::memory_order_relaxed);}std::free(rgba);out.error=result==Status::Cancelled?"cancelled":result==Status::OutOfMemory?"out of memory":"CPU backend could not execute the frame graph";return -1;}
  out.rgba=rgba;out.w=width;out.h=height;out.executor="cpu";out.floatOut=job.outFloat!=nullptr;out.sinkOutput=sink;
  return 0;
}

bool EngineSession::renderExact(const EditParams& params,const engine::point::Params& resolved,const SourceImage& src,
                                const ExactOptions& opt,Image8& out,std::string* err,ExecStats* statsOut) {
  if(!resolved.camera){if(err)*err="frame camera is missing";return false;}
  auto point=resolved;
  MemorySourceStore source(src);
  ResultCache privateCache;
  FrameJob job{params,point,src,opt.hasProxy?point.toneProxy:nullptr,*point.camera,point.lut};
  job.store=opt.sessionCache?nullptr:&source;
  job.request.exact=true;
  job.request.noise=true;
  job.request.bakeSize=65;
  job.fastOptions.spatial=opt.spatial?SpatialQuality::Full:SpatialQuality::Off;
  job.mode=opt.mode;job.tile=opt.tile;job.memoryBudget=opt.memBudget;
  job.cpuOnly=opt.sessionCache||!opt.spatial||bool(opt.sourceWindow)||bool(opt.beforeExec);
  job.executorCache=opt.sessionCache?nullptr:&privateCache;
  job.executionStats=statsOut;job.beforeExec=opt.beforeExec;
  job.outFloat=opt.outFloat;job.sourceWindow=opt.sourceWindow;
  std::vector<std::uint8_t> rgb;
  if(opt.rows){
    job.outputTarget.sink=[&](int x,int y,int w,int h,const std::uint8_t* rgba,std::size_t stride){
      if(x!=0||w!=out.width)return false;
      rgb.resize(std::size_t(w)*h*3);
      for(int row=0;row<h;++row)for(int col=0;col<w;++col)
        std::copy_n(rgba+std::size_t(row)*stride+col*4,3,rgb.data()+(std::size_t(row)*w+col)*3);
      return opt.rows(y,h,rgb.data());
    };
    job.onOutputSize=[&](int w,int h){out.width=w;out.height=h;out.data.clear();};
  }
  FrameResult result;
  if(!renderFrame(job,result)){if(err)*err=result.error;return false;}
  if(!opt.outFloat&&!opt.rows){
    out.width=result.w;out.height=result.h;out.data.resize(std::size_t(result.w)*result.h*3);
    for(std::size_t i=0;i<std::size_t(result.w)*result.h;++i)std::copy_n(result.rgba+i*4,3,out.data.data()+i*3);
  }
  std::free(result.rgba);
  return true;
}

bool EngineSession::renderFrame(FrameJob& job, FrameResult& out) {
  const auto t0 = Clock::now();
  if (!job.tableGuide && !job.hostWorking) {
    out.error="frame requires an explicit table input";
    return false;
  }
  if (job.source.hasCanonical() && job.source.identity && job.store && job.store->identity()!=job.source.identity) {
    out.error="frame source identity changed";
    return false;
  }
  const auto [frameW,frameH]=job.workingExtent();
  // Reshape is geometry-only (resolveFrame no longer needs pixels). It must
  // not force a full host download before the GPU binding; the CPU fallback
  // still reads the same store inside renderFull when execution needs pixels.
  const bool completeEffect = job.request.exact || !job.params.local.empty();
  // The engine, not the C layer, prepares the complete working image when an
  // effect or the exact CPU binding reads real pixels. The canonical store is
  // read in bands; a guide is never promoted to this source.
  if (!job.hostWorking && completeEffect) {
    if (!job.store) {
      out.error="frame effect requires the complete working source";
      return false;
    }
    auto prepared=materializeWorking(job,frameW,frameH);
    if(!prepared){out.error=prepared.error().message;return false;}
    job.ownedWorking=std::move(*prepared);
    job.hostWorking=job.ownedWorking.get();
  }
  // A frame that promised a complete working image must actually carry one.
  if (job.source.completeWorking && !job.hostWorking) {
    out.error="frame source spec requires the complete working source";
    return false;
  }
  const SourceImage* savedHdrProxy=job.point.hdrProxy;
  struct HdrProxyRestore {
    engine::point::Params& p;
    const SourceImage* saved;
    ~HdrProxyRestore(){p.hdrProxy=saved;}
  } hdrProxyRestore{job.point,savedHdrProxy};
  // Single-image HDR reads a bounded field. Preserve the sampling chain: when
  // the working image is smaller than the canonical store, the field comes
  // from store -> working -> min(working, 512), never from a fresh store->512
  // resample that bypasses working.
  if (job.params.hdr!=0 && !savedHdrProxy) {  // an explicit caller proxy always wins
    const int nativeEdge=std::max(job.store?job.store->width():frameW,job.store?job.store->height():frameH);
    const int workingEdge=std::max(frameW,frameH);
    if (job.hostWorking) {
      auto proxy=std::make_shared<SourceImage>();
      proxy->meta=job.hostWorking->meta;
      proxy->sceneReferred=job.hostWorking->sceneReferred;
      proxy->linear=workingEdge<=512 ? job.hostWorking->linear : resizeToLongEdge(job.hostWorking->linear,512);
      job.ownedHdrProxy=std::move(proxy);
    } else if (workingEdge<nativeEdge && workingEdge>512) {
      // strict two-level area chain, bounded rows only
      auto proxy=materializeHdrProxy(job,frameW,frameH);
      if(!proxy){out.error=proxy.error().message;return false;}
      job.ownedHdrProxy=std::move(*proxy);
    } else {
      const int edge=std::max(1,std::min(512,workingEdge));
      auto proxy=frameGuide(job,edge);
      if(!proxy){out.error=proxy.error().message;return false;}
      job.ownedHdrProxy=std::move(*proxy);
    }
    if(job.ownedHdrProxy) job.point.hdrProxy=job.ownedHdrProxy.get();
  }
  // the table stage is a few short pool jobs between serial pieces (lattice, the proxy's tonal analysis, overflow): wake the workers now and
  // keep them spinning until the tables are done, so no job waits for a worker to come out of an idle core
  std::optional<ThreadPool::WarmScope> warm;
  if (!sys::inBackground()) warm.emplace(ThreadPool::instance());  // background frames run on the background pool or serially
  frameWhy_.clear();
  ParamInputs in;
  in.edit = job.params;
  in.frame = job.request;
  const bool gpuFrame=gpuUsable(job)&&!job.cpuOnly&&!job.sourceWindow;
  if(gpuFrame)in.frame.wantOverflow = true;  // the device needs the overflow lattice next to the lattice (HostTable payload)
  const RenderRegion& frameRegion = job.source.region.active() ? job.source.region : job.fastOptions.region;
  if (frameRegion.active()) {  // the region is part of what a frame (and its cached solves) depends on
    const RenderRegion& R = frameRegion;
    in.frame.region[0] = R.x0, in.frame.region[1] = R.y0, in.frame.region[2] = R.x1, in.frame.region[3] = R.y1;
    in.frame.regionLongEdge = R.outLongEdge;
  }
  in.ctx.sourceId = job.sourceIdentity() ? job.sourceIdentity() : id_;
  in.ctx.sceneReferred = job.sceneReferred();
  const auto& tableSource = job.tables();
  in.ctx.tableW = tableSource.linear.width; in.ctx.tableH = tableSource.linear.height;
  in.ctx.proxyW = job.proxy ? job.proxy->linear.width : 0;
  in.ctx.proxyH = job.proxy ? job.proxy->linear.height : 0;
  in.ctx.hasProxy = job.proxy != nullptr;
  in.ctx.toneReach=job.point.toneReach;
  in.ctx.cameraId = job.camera.id;
  in.ctx.lutIdentity = job.lut ? std::uintptr_t(job.lut->contentId()) : 0;  // content hash, not the pointer
  const std::shared_ptr<const film::FilmLibrary> lib = film::defaultLibrary();
  in.ctx.filmLib = lib.get();
  const auto [workingW,workingH]=job.workingExtent();
  in.ctx.srcW = workingW;
  in.ctx.srcH = workingH;
  in.ctx.fullLongEdge = job.fastOptions.fullLongEdge;  // scale-aware film grain (14 Q8)
  in.ctx.frameIndex = job.fastOptions.frameIndex;
  const GainCtx gainCtx{&job.camera, job.sceneReferred()};
  in.ctx.gainFn = &gainOf;
  in.ctx.gainUser = &gainCtx;
  const ParamSet ps = ParamSet::make(std::move(in));
  // the one graph of the frame: its table nodes are evaluated first, then it is planned against the bound blocks of the executor
  const FrameDraft draft = draftFrame(job,gpuFrame);
  graph_ = GraphBuilder::build(ps, draft.view());
  const ValidationResult v = graph_.validate();
  if (!v.ok) {
    out.error = "engine graph: " + v.error;
    return false;
  }
  session::keyGraph(graph_, ps, job.holdSolves);
  stats_.graphMs += msSince(t0);

  const int n = job.request.bakeSize;
  const auto tTables = Clock::now();
  out.cpu.graphMs = msSince(t0);
  const std::shared_ptr<const BakedLut> bake = job.request.exact
      ? (gpuFrame?engine::point::bake(job.point,job.tables(),65,nullptr,false):std::make_shared<BakedLut>())
      : runHostTables(job,ps,n,out);
  warm.reset();
  out.cpu.tablesMs = msSince(tTables);
  if (!bake) {
    if (out.error.empty()) out.error = "tables";
    return false;
  }

  // ---- the frame: GPU executor where it supports the plan, else the CpuExecutor on the same graph ---------------------------------
  const auto tExec = Clock::now();
  if(job.onOutputSize)job.onOutputSize(draft.point.geo.outW,draft.point.geo.outH);
  const int r = renderFull(job, ps, *bake, draft, out);
  out.cpu.execMs = msSince(tExec);
  out.cpu.matchMs = job.matchMs;
  out.cpu.rendererMs = job.rendererMs;
  out.cpu.totalMs = msSince(t0) + job.matchMs + job.rendererMs;
  if (r < 0) return false;
  if (r != 0) {
    // neither executor took the plan. There is no second point behind it: that is an explicit error (also for a film whose stock / paper is not
    // in the library or whose table bake failed; highlight boost and the enlarger diffusion filter are film nodes).
    out.error = "engine: plan not supported by either frame backend" + (frameWhy_.empty() ? std::string() : " (" + frameWhy_ + ")") +
                (engine::point::filmActive(job.point.p) ? " [film: unknown stock / paper or failed table bake]" : "");
    return false;
  }
  if (!out.rgba && !out.external && !out.floatOut && !out.sinkOutput) {
    out.error = "out of memory";
    return false;
  }
  if (out.executor.empty()) {out.error="frame executor did not identify its result";return false;}
  out.why = frameWhy_;
  noteFrame(job, out);

  ++stats_.frames;
  totals().frames.fetch_add(1, std::memory_order_relaxed);
  switch (out.bake) {
    case FrameResult::Bake::FullHit: ++stats_.fullHits; totals().fullHits.fetch_add(1, std::memory_order_relaxed); break;
    case FrameResult::Bake::LatticeReuse: ++stats_.latticeReuse; totals().latticeReuse.fetch_add(1, std::memory_order_relaxed); break;
    case FrameResult::Bake::LatticeBake: ++stats_.latticeBake; totals().latticeBake.fetch_add(1, std::memory_order_relaxed); break;
  }
  return true;
}

bool renderImage8(const EditParams& params, const CameraProfile& camera, const Lut3D* lut, const SourceImage& src, Image8& out,
                  std::string* err, float toneReach) {
  engine::point::Params point = engine::point::resolve(params, camera, lut);
  point.toneReach = toneReach;
  EngineSession session;
  EngineSession::ExactOptions o;
  if (std::size_t(src.linear.width) * src.linear.height > 16000000u) o.mode = ExecMode::TiledExport;  // as the C layer's exports
  return session.renderExact(params, point, src, o, out, err);
}

bool renderImageF(const EditParams& params, const CameraProfile& camera, const Lut3D* lut, const SourceImage& src, bool spatial,
                  ImageF& out, std::string* err) {
  engine::point::Params point = engine::point::resolve(params, camera, lut);
  EngineSession session;
  EngineSession::ExactOptions o;
  o.spatial = spatial;
  o.outFloat = &out;
  Image8 unused;
  return session.renderExact(params, point, src, o, unused, err);
}

std::string infoJson() {
  const session::Totals& t = totals();
  const BakeCounters& c = bakeCounters();
  std::string j = "{\"engine\":\"full\",\"frames\":" + std::to_string(t.frames.load());
  j += ",\"fullHits\":" + std::to_string(t.fullHits.load());
  j += ",\"latticeReuse\":" + std::to_string(t.latticeReuse.load());
  j += ",\"latticeBake\":" + std::to_string(t.latticeBake.load());
  const std::uint64_t n = t.planned.load();
  j += ",\"planned\":" + std::to_string(n);
  j += ",\"planUsPerFrame\":" + std::to_string(n ? t.planUs.load() / n : 0);
  j += ",\"execUsPerFrame\":" + std::to_string(n ? t.execUs.load() / n : 0);
  j += ",\"sweeps\":" + std::to_string(t.sweeps.load()) + ",\"tiles\":" + std::to_string(t.tiles.load());
  j += ",\"solveHits\":" + std::to_string(t.solveHits.load()) + ",\"cancelled\":" + std::to_string(t.cancelled.load());
  j += ",\"fallbacks\":" + std::to_string(t.fallbacks.load());
  j += ",\"bakeLatticeEvaluated\":" + std::to_string(c.latticeEvaluated.load());
  j += ",\"bakeLatticeReused\":" + std::to_string(c.latticeReused.load());
  j += ",\"bakeToneTables\":" + std::to_string(c.toneTables.load());
  j += "}";
  return j;
}

}  // namespace dapple::engine
