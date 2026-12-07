// GPU executor selection (docs/engine/pipeline-architecture.md 5.9) and the GPU renders of a session:
//   Unsupported  this plan cannot run on the GPU -> this frame on the CPU executor, the GPU stays in use (counted by GpuReason)
//   Transient    release device copies and retry once only without an external sink; otherwise fail this frame
//   DeviceLost   -> the provider rebuilds the device once (executors re-create their copies from SourceStore + tables);
//                   a failed rebuild or a second loss selects the next backend for subsequent frames
// The provider owns the device(s); the session owns one executor per device generation, and its ResultCache holds the executor's device copies.
#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <utility>

#include "engine/exec/engine_session_internal.h"
#include "src/adjustments/local/local_eval.h"

namespace dapple::engine {

using session::Clock;
using session::msSince;
using session::totals;

namespace {
std::atomic<GpuProvider*> g_provider{nullptr};
}
void installGpuProvider(GpuProvider* p) { g_provider.store(p); }
GpuProvider* gpuProvider() { return g_provider.load(); }

GpuCounters gpuCounters() {
  const session::Totals& t = totals();
  return {t.gpuFrames.load(), t.gpuFallbacks.load(), t.gpuTransients.load(), t.gpuLost.load(), t.gpuDemotions.load()};
}

const char* gpuReasonName(GpuReason r) {
  switch (r) {
    case GpuReason::None: return "none";
    case GpuReason::Cancelled: return "cancelled";
    case GpuReason::Injected: return "injected";
    case GpuReason::PlanUnsupported: return "plan unsupported";
    case GpuReason::NodeWithoutGpu: return "node without GPU implementation";
    case GpuReason::FrameUnsupported: return "frame unsupported";
    case GpuReason::FrameTooLarge: return "frame too large";
    case GpuReason::SourceTooLarge: return "source too large";
    case GpuReason::LatticeUnusable: return "lattice unusable";
    case GpuReason::LookLutTooLarge: return "look LUT too large";
    case GpuReason::FilmUnavailable: return "film unavailable";
    case GpuReason::FilmEffect: return "film effect not ported";
    case GpuReason::FilmEnlargerTiled: return "film enlarger filter in a tiled export";
    case GpuReason::FilmTiledLocal: return "tiled film export with local detail";
    case GpuReason::NoSink: return "no tile sink";
    case GpuReason::SinkAborted: return "sink aborted";
    case GpuReason::OutOfMemory: return "out of memory";
    case GpuReason::DeviceError: return "device error";
    case GpuReason::Recording: return "recording failed";
    case GpuReason::DeviceLost: return "device lost";
  }
  return "?";
}

void EngineSession::useGpuExecutor(IGpuExecutor* x, bool force) {
  gpuOverride_ = x;
  gpuForce_ = force && x;
  if (x) gpuOwned_.reset();
}

void EngineSession::injectGpuFailure(GpuFailure f, int count) {
  if (IGpuExecutor* x = gpuExecutor()) x->injectFailure(f, count);
}

bool EngineSession::gpuUsable(const FrameJob& job) const {
  if (!job.store || job.outFloat) return false;
  if (gpuOverride_) return true;
  GpuProvider* p = gpuProvider();
  return p && p->enabled();
}

IGpuExecutor* EngineSession::gpuExecutor() {
  if (gpuOverride_) return gpuOverride_;
  GpuProvider* p = gpuProvider();
  if (!p || !p->enabled()) return nullptr;
  if (gpuOwned_ && gpuGen_ == p->generation()) return gpuOwned_.get();
  gpuOwned_.reset();
  cache_.eraseIf([](const ResultCache::Entry& e) { return isDeviceSlot(e.slot); });  // copies of the previous device
  std::string why;
  gpuOwned_ = p->createExecutor(why);
  gpuGen_ = p->generation();  // creating the first context bumps it
  if (!gpuOwned_) {
    if (why != gpuWhy_) {
      gpuWhy_ = why;
      session::gpuLog("GPU unavailable, using the CPU", why);
    }
    return nullptr;
  }
  return gpuOwned_.get();
}

// 0 = `go` holds the result, 1 = the CPU takes it, -1 = failed (forced executor), -2 = cancelled
int EngineSession::runOnGpu(const GpuRun& run, GpuOut& go) {
  GpuProvider* pv = gpuProvider();
  for (int attempt = 0; attempt < 2; ++attempt) {
    IGpuExecutor* x = gpuExecutor();
    if (!x) {
      frameWhy_ = gpuWhy_.empty() ? "no GPU executor" : gpuWhy_;
      return 1;
    }
    go = GpuOut{};
    const Status s = x->run(run, go);
    if (s == Status::Ok) {
      ++stats_.gpuFrames;
      totals().gpuFrames.fetch_add(1, std::memory_order_relaxed);
      gpuLastApi_ = x->api();
      return 0;
    }
    std::free(go.rgba);
    go.rgba = nullptr;
    if (s == Status::Cancelled) return -2;
    const std::string what = std::string(gpuReasonName(go.reason)) + (go.error.empty() ? "" : ": " + go.error);
    if (gpuForce_) {
      session::gpuLog("forced executor failed", std::string("status ") + std::to_string(int(s)) + ", " + what);
      return -1;
    }
    switch (go.failure) {
      case GpuFailure::Transient:
        ++stats_.gpuTransients;
        totals().gpuTransients.fetch_add(1, std::memory_order_relaxed);
        session::gpuLog("frame failed", what);
        x->release();  // drop the device copies (resident source, film tables; the cache's device slots): rebuilt from the SourceStore
        cache_.eraseIf([](const ResultCache::Entry& e) { return isDeviceSlot(e.slot); });
        frameWhy_ = "transient GPU failure: " + what;
        if (attempt == 0&&!run.target.sink) continue;
        return -1;
      case GpuFailure::DeviceLost: {
        ++stats_.gpuLost;
        totals().gpuLost.fetch_add(1, std::memory_order_relaxed);
        session::gpuLog("device lost", what);
        frameWhy_ = "device lost: " + what;
        if (pv && !gpuOverride_) {
          std::string why;
          if (pv->recover(why)) {
            session::gpuLog("device rebuilt", "");
          } else {
            totals().gpuDemotions.fetch_add(1, std::memory_order_relaxed);
            session::gpuLog(pv->enabled() ? "device rebuild failed, next backend" : "device rebuild failed, CPU for the rest of the session", why);
          }
          gpuOwned_.reset();
        }
        return -1;
      }
      default:
        if(s!=Status::Unsupported){frameWhy_="GPU execution failed: "+what;return -1;}
        ++stats_.gpuUnsupported;
        if (go.reason == GpuReason::FilmEnlargerTiled) ++stats_.gpuEnlargerTiled;
        totals().gpuFallbacks.fetch_add(1, std::memory_order_relaxed);
        frameWhy_ = go.error.empty() ? std::string(gpuReasonName(go.reason)) : go.error;
        return 1;
    }
  }
  return 1;
}

int EngineSession::renderGpu(FrameJob& job, const ParamSet& ps, const BakedLut& bake, const FrameDraft& draft, FrameResult& out) {
  const auto t0 = Clock::now();
  point::Blocks fp = draft.point;
  if (job.hostWorking) engine::point::hdrBind(job.point, *job.hostWorking, fp.hdr, &bake.tone);
  else if (job.point.hdrProxy) engine::point::hdrBind(job.point, *job.point.hdrProxy, fp.hdr, &bake.tone);
  if (const SourceImage* fitSrc = job.hostWorking ? job.hostWorking : job.point.hdrProxy)  // v8: the film's scene range fit (film_src applies it), measured on the same source as the HDR field
    engine::point::filmFitBind(job.point, job.point.p, *fitSrc, fp.filmFit);
  if (fp.supported && fp.filmFit.active() && draft.blocks.local.active()) fp.supported = false, fp.why = "film range fit with local adjustments (local_film_in has no fit)";
  if (!fp.supported) {
    ++stats_.gpuUnsupported;
    totals().gpuFallbacks.fetch_add(1, std::memory_order_relaxed);
    frameWhy_ = "unsupported on the GPU: " + fp.why;
    if (gpuForce_) return out.error = frameWhy_, -1;
    return 1;
  }
  const FrameView view{&fp, &draft.blocks};
  // the GPU plan looks the frame-global solves up among the executor's device copies (the session cache's device slots): a frame whose dehaze /
  // clarity solve is still on the device skips the accumulation sweep and the solve
  const bool outputSink=bool(job.outputTarget.sink);
  const bool windowed=outputSink||job.mode==ExecMode::TiledExport||(job.store->supportsDeviceWindows()&&!job.store->deviceImage());
  auto* executor=gpuExecutor();
  if(!executor)return 1;
  const auto& caps=executor->caps();
  const int tile=job.tile>0?job.tile:outputSink?(caps.unifiedMemory?1024:2048):windowed?512:0;
  PlanRequest rq=session::request(fp.geo.outW,fp.geo.outH,windowed?ExecMode::TiledExport:ExecMode::Whole,
                                  tile,job.memoryBudget,view);
  rq.maxSide=int(caps.maxImage2D);
  rq.device = true;
  rq.filmTiles=outputSink;
  Plan plan=Planner::plan(graph_,rq,&cache_);
  if(plan.hasFilm&&plan.mode==ExecMode::TiledExport){
    const int want=std::min(plan.filmTileFor(1.3),std::max(64,rq.maxSide-2*(plan.maxHalo()+plan.filmHalo)));
    if(want>plan.grid.tile){rq.tile=want;plan=Planner::plan(graph_,rq,&cache_);}
  }
  session::notePlanned(stats_, msSince(t0));
  const std::shared_ptr<const std::vector<float>> over = overflowFor(ps, bake.n);
  GpuRun run{plan, graph_, cache_, fp, draft.blocks, *job.store, bake, over.get(), &job.point, GpuCancel{&latest_, latest_.load(std::memory_order_relaxed)}, {}, false};
  run.target=job.outputTarget;run.forceStream=job.forceStream;
  bool sinkStarted=false;
  if(outputSink)run.target.sink=[&](int x,int y,int w,int h,const std::uint8_t* pixels,std::size_t stride){
    sinkStarted=true;
    return job.outputTarget.sink(x,y,w,h,pixels,stride);
  };
  if(job.gpuTarget)run.target.external=job.gpuTarget;
  std::unique_ptr<std::uint8_t,decltype(&std::free)> tiledOutput(nullptr,&std::free);
  if (windowed&&!outputSink) {
    const auto pixels=std::uint64_t(fp.geo.outW)*fp.geo.outH;
    if(pixels>SIZE_MAX/4) {out.error="output allocation overflow";return -1;}
    tiledOutput.reset(static_cast<std::uint8_t*>(std::malloc(std::size_t(pixels)*4)));
    if(!tiledOutput){out.error="out of memory";return -1;}
    // The existing presenter accepts a final RGBA fallback. This remains a GPU
    // image render; no complete source RGB is materialized or re-uploaded.
    run.target.external=nullptr;
    run.target.sink=[&](int x,int y,int w,int h,const std::uint8_t* rgba,std::size_t stride){
      for(int row=0;row<h;++row)std::memcpy(tiledOutput.get()+(std::size_t(y+row)*fp.geo.outW+x)*4,
                                          rgba+std::size_t(row)*stride,std::size_t(w)*4);
      return true;
    };
  }
  run.interactive = job.request.interactive || job.gpuTarget != nullptr;  // a drag frame, or a frame into the presenter's image
  GpuOut go;
  struct PixelGuard {
    GpuOut& output;
    ~PixelGuard() { std::free(output.rgba); }
  } pixels{go};
  const auto t1 = Clock::now();
  const int r = runOnGpu(run, go);
  if (r == 0) {
    if(windowed){if(!outputSink)go.rgba=tiledOutput.release();go.w=fp.geo.outW;go.h=fp.geo.outH;}
    out.sinkOutput=outputSink;
    const double ms = msSince(t1);
    stats_.execMs += ms;
    totals().execUs.fetch_add(std::uint64_t(ms * 1000.0), std::memory_order_relaxed);
    out.rgba = std::exchange(go.rgba, nullptr);
    out.w = go.w;
    out.h = go.h;
    out.external = job.gpuTarget != nullptr && out.rgba == nullptr;
    out.gpu = go.stats;
    out.executor = gpuLastApi_ == hal::Api::Gles31 ? "gles31" : gpuLastApi_ == hal::Api::Metal ? "metal" : "vulkan";
    return 0;
  }
  if (r == -2) {
    ++stats_.cancelled;
    totals().cancelled.fetch_add(1, std::memory_order_relaxed);
    out.error = "cancelled";
    return -1;
  }
  if(r==1&&sinkStarted){out.error="GPU capability decline after output began";return -1;}
  if (r == 1 && go.failure != GpuFailure::None && go.failure != GpuFailure::Unsupported) {
    out.error = go.error.empty() ? "device source GPU execution failed" : go.error;
    return -1;  // cancellation/OOM/submission failure is not a capability decline
  }
  if (r < 0) out.error = go.error.empty() ? "GPU frame failed" : go.error;
  return r;
}


}  // namespace dapple::engine
