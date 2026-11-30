#include "session.h"
#include "frame_request_internal.h"
#include "../image/resize_rows.h"
#ifdef DAPPLE_HAVE_GPU
#include "engine/exec/device_source.h"
#endif

using namespace dapple;
using namespace capi;
namespace fs = std::filesystem;

static std::string toneJson(const ToneAnalysis& a) {
  std::string j = "{\"histogram\":[";
  for (std::size_t i = 0; i < a.histogram.size(); ++i) j += (i ? "," : "") + n(a.histogram[i]);
  j += "],\"p5\":" + n(a.p5) + ",\"p50\":" + n(a.p50) + ",\"p95\":" + n(a.p95);
  j += ",\"nearest\":" + q(a.nearest) + ",\"key\":" + q(a.key) + ",\"range\":" + q(a.range);
  j += ",\"distance\":" + n(a.distance) + ",\"margin\":" + n(a.margin) + "}";
  return j;
}

static thread_local bool tlHintFrame = false;  // set on the touch-hint worker: its frames are not real frames

// Foreground frames run on ONE dedicated, long-lived render thread: a stable tid for the ADPF hint session, pinned
// to the performance cores on big.LITTLE. The calling isolate thread just waits (no CPU) for the result.
class RenderThread {
 public:
  static RenderThread& instance() {
    static RenderThread* r = new RenderThread;
    return *r;
  }
  void run(const std::function<void()>& fn) {
    std::lock_guard<std::mutex> serial(serial_);
    std::unique_lock<std::mutex> lock(m_);
    submission_.error = nullptr;
    submission_.job = &fn;
    done_ = false;
    cv_.notify_all();
    cv_.wait(lock, [&] { return done_; });
    submission_.job = nullptr;
    submission_.rethrow();
  }
  int tid() const { return tid_.load(); }

 private:
  RenderThread() {
    std::thread([this] { loop(); }).detach();
  }
  void loop() {
    if (sys::topology().hetero() && !std::getenv("DAPPLE_THREADS")) sys::setAffinity(sys::topology().perf);
    sys::setInteractivePriority(false);
    tid_.store(sys::gettid_());
    sys::g_class = 1;
    std::unique_lock<std::mutex> lock(m_);
    for (;;) {
      cv_.wait(lock, [&] { return submission_.job && !done_; });
      lock.unlock();
      submission_.execute();
      lock.lock();
      done_ = true;
      cv_.notify_all();
    }
  }
  std::mutex serial_, m_;
  std::condition_variable cv_;
  FrameSubmission submission_;
  bool done_ = true;
  std::atomic<int> tid_{0};
};

static bool nearEq(float a, float b) { return std::fabs(a - b) < 1e-6f; }
static thread_local double tlSwatchTablesMs = 0, tlSwatchExecMs = 0;
static thread_local int tlSwatchGpu = 0;
static thread_local double tlSwatchMatchMs = 0;  // film match time of the swatch frames of this thread's current dapple_session_base_previews call

// The frame's own split, appended to its analysis JSON as "timing" (dapple_c.h): what of the frame scales with its pixels and what does not,
// measured instead of modelled by the app's preview-size controller. tablesMs: the host tables (lattice, tone, film) and the executor's CPU
// preparation of them; execMs: the pixel execution (GPU or CPU executor: recording, the GPU work and its readback) without the uploads and
// without waiting for another session's device turn; uploadMs: device copies of tables / source; waitMs: waiting for the device; mpx: pixels rendered.
static std::string withTiming(std::string json, const dapple::engine::FrameResult& res) {
  if (json.empty() || json.back() != '}') return json;
  const dapple::engine::GpuStats& g = res.gpu;
  const bool gpu = res.executor != "cpu";
  const double tables = res.cpu.tablesMs + (gpu ? g.prepMs : 0.0), upload = gpu ? g.uploadMs : 0.0, wait = gpu ? g.turnWaitMs : 0.0;
  const double exec = std::max(0.0, res.cpu.execMs - (gpu ? g.prepMs + g.uploadMs + g.turnWaitMs : 0.0));
  char b[200];
  std::snprintf(b, sizeof b, ",\"timing\":{\"tablesMs\":%.3f,\"execMs\":%.3f,\"uploadMs\":%.3f,\"waitMs\":%.3f,\"mpx\":%.4f}", tables, exec, upload, wait,
                double(res.w) * double(res.h) / 1e6);
  json.insert(json.size() - 1, b);
  return json;
}

// `quiet` (base swatches): `paramsIn` replaces the JSON, the frame leaves the session's "last frame" memory (noise
// decision, kept LUT) alone and skips noise reduction, so a background swatch never changes what the editor's next
// frame does.
static void configureFrameRequest(DappleSession* s, const EditParams& params, const DappleFrameRequest& rq, bool quiet,
                                  int own, int srcLong, bool hasRegion, bool analysis, engine::FrameJob& job) {
  const bool interactive = (rq.flags & DAPPLE_FRAME_INTERACTIVE) != 0;
  const std::string active = rq.active_param ? rq.active_param : "";
  job.request.longEdge = rq.long_edge;
  job.request.exact = (rq.flags & DAPPLE_FRAME_EXACT) != 0;
  job.request.interactive = interactive;
  job.request.activeParam = rq.active_param ? rq.active_param : "";
  job.request.wantAnalysis = analysis;
  job.request.bakeSize = rq.bake_size > 0 ? rq.bake_size : interactive ? 57 : 65;
  job.request.fastAnalysis = interactive && !std::getenv("DAPPLE_EXACT_ANALYSIS");
  job.request.noise = !quiet && (!interactive || !s->haveLast || !nearEq(s->lastParams.nrLuma, params.nrLuma) ||
                                 !nearEq(s->lastParams.nrColor, params.nrColor));
  job.fastOptions.spatial = interactive ? SpatialQuality::Interactive : SpatialQuality::Full;
  job.fastOptions.noise = job.request.noise;
  job.fastOptions.keepGrain = interactive && (active == "grain" || active == "film_grain");
  job.fastOptions.coarseFilm = interactive && !active.empty() && active != "grain" && active != "film_grain" &&
                               active != "film_strength" && active != "film_halation" &&
                               !std::getenv("DAPPLE_FILM_COARSE_OFF");
  job.fastOptions.fullLongEdge = (!hasRegion && srcLong < own && !std::getenv("DAPPLE_GRAIN_SCALE_OFF")) ? own : 0;
}
static bool renderFrame(DappleSession* s, const char* paramsJson, const char* lutPath, const DappleFrameRequest& rq,
                        DappleImage* out, char** analysisOut, const EditParams* supplied = nullptr,
                        bool explicitOutput = false, float toneReach = 1.f,
                        const engine::GpuTarget* outputTarget = nullptr,
                        const std::function<void(int, int)>& onSize = {}) {
  if (!s) {
    setError("null session");
    return false;
  }
  EditParams params;
  if (supplied) {
    params = *supplied;
  } else if (!parseParams(paramsJson, params)) {
    return false;
  }
  const bool quiet = supplied && !explicitOutput;
  if (!quiet && paramsJson && !(rq.flags & DAPPLE_FRAME_INTERACTIVE) && !tlHintFrame) {
    recreateLocalRastersSoft(s, params);
  }
#ifdef DAPPLE_HAVE_GPU
  engine::gpu::installProvider();
#endif
  std::unique_lock<std::mutex> sessionLock(s->mtx);
  std::lock_guard<std::recursive_mutex> sourceLock(s->lazyMtx);
  auto store = sourceStoreShared(s);
  if (!store) {
    setError("session has no prepared canonical source");
    return false;
  }
  const auto matchStart = std::chrono::steady_clock::now();
  params = withFilmKey(s, params, lutPath, (rq.flags & DAPPLE_FRAME_INTERACTIVE) && !quiet);
  const double matchMs = std::chrono::duration<double>(std::chrono::steady_clock::now() - matchStart).count();
  if (quiet) {
    tlSwatchMatchMs += matchMs;
  }
  const std::string file = lutPath && *lutPath ? lutPath : params.lutPath;
  auto lut = file.empty() ? std::shared_ptr<const Lut3D>{} : loadLut(file);
  if (!file.empty() && !lut) {
    return false;
  }
  const int own = std::max(store->width(), store->height());
  const auto regionRequest = frameRegionRequest(rq, own);
  const RenderRegion& region = regionRequest.region;
  const bool hasRegion = regionRequest.hasRegion;
  const int srcLong = regionRequest.sourceLongEdge;
  const auto specification = resize::geom(store->width(), store->height(), srcLong);
  // The C layer supplies only the bounded analysis guide/proxy and a guide
  // callback. The engine owns complete-working preparation (exact/local/
  // reshape/HDR) from the store and the explicit spec below; no effect flag
  // materializes a full host image here.
  auto guide = sourceGuide(s, 1024), proxy = sourceGuide(s, 256);
  if (!guide || !proxy) {
    setError(!guide ? guide.error().message : proxy.error().message);
    return false;
  }
  const auto started = std::chrono::steady_clock::now();
  auto point = engine::point::resolve(params, *s->camera, lut.get());
  point.toneReach = toneReach;
  engine::point::setToneProxy(point, proxy->get());
  const double rendererMs =
      std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - started).count();
  engine::FrameJob job{params, point, *s->camera, lut.get()};
  job.hostWorking = nullptr;
  job.tableGuide = guide->get();
  job.proxy = proxy->get();
  job.store = store.get();
  // One structured source contract for both executors: canonical identity and
  // scene, explicit working extent (with the region's parent geometry), and
  // the analysis guide's own extent. `completeWorking` is false: the engine
  // prepares real working pixels from the store when they are required.
  job.source = engine::frameSourceSpec(*store, specification.dw, specification.dh, region, false, 1024);
  job.guideProvider = [s](int edge) { return capi::sourceGuide(s, edge); };
  job.matchMs = matchMs;
  job.rendererMs = rendererMs;
  if (explicitOutput) {
    job.resizeSharpen = .2f;
  }
  if (outputTarget) {
    job.outputTarget = *outputTarget;
  }
  job.onOutputSize = onSize;
  configureFrameRequest(s, params, rq, quiet, own, srcLong, hasRegion,
                        analysisOut && (rq.flags & DAPPLE_FRAME_ANALYSIS), job);
  job.fastOptions.region = region;
  hal::ExternalImage external;
  if (rq.external && rq.external->image) {
    external.handle = rq.external->image;
    external.fmt = hal::Format::RGBA8;
    external.w = rq.external->width;
    external.h = rq.external->height;
    external.layoutIn = rq.external->layout_in;
    external.layoutOut = rq.external->layout_out;
    external.waitSemaphore = rq.external->wait_semaphore;
    external.signalSemaphore = rq.external->signal_semaphore;
    job.gpuTarget = &external;
  }
  engine::FrameResult result;
  if (!s->engine.renderFrame(job, result)) {
    setError(result.error.empty() ? "shared frame failed" : result.error);
    return false;
  }
  // Analysis and session bookkeeping can still throw. Transfer the allocation
  // to the C caller only once the entire result is ready.
  std::unique_ptr<std::uint8_t, decltype(&std::free)> pixels(result.rgba, &std::free);
  if (quiet) {
    tlSwatchTablesMs += result.cpu.tablesMs;
    tlSwatchExecMs += result.cpu.execMs;
    tlSwatchGpu += result.executor != "cpu";
  } else if (!explicitOutput) {
    s->lutKeep = lut;
    s->lastParams = params;
    s->haveLast = true;
  }
  if (analysisOut && (rq.flags & DAPPLE_FRAME_ANALYSIS)) {
    auto analysis = result.analysis;
    if (engine::point::filmActive(point.p) && result.rgba) {
      applyFrameHistogram(analysis, result.rgba, result.w, result.h);
    }
    *analysisOut = dupString(withTiming(toneJson(analysis), result));
  }
  out->width = result.w;
  out->height = result.h;
  out->rgba = pixels.release();
  return true;
}

namespace capi {
bool renderOutputBands(DappleSession* s,const EditParams& params,const char* lutPath,int32_t longEdge,
                       const std::function<void(int,int)>& onSize,const RowSink& sink,float toneReach){
  EditParams working=params;
  const bool p3=working.outputSpace==1&&engine::point::filmActive(working);
  if(p3)working.outputSpace=0;
  int width=0,height=0,bandY=-1,bandRows=0;
  std::vector<std::uint8_t> band;
  engine::GpuTarget target;
  target.sink=[&](int x,int y,int w,int h,const std::uint8_t* rgba,std::size_t stride){
    if(!exportProgressOk(s,float(y)/std::max(1,height)))return false;
    if(y!=bandY){bandY=y;bandRows=h;band.assign(std::size_t(width)*h*3,0);}
    if(h!=bandRows||x<0||x+w>width)return false;
    for(int row=0;row<h;++row)for(int column=0;column<w;++column)
      std::copy_n(rgba+std::size_t(row)*stride+column*4,3,band.data()+(std::size_t(row)*width+x+column)*3);
    if(x+w==width){
      if(p3)srgb8RowsToDisplayP3(band.data(),std::size_t(width)*h);
      if(!sink(y,h,band.data()))return false;
    }
    return true;
  };
  DappleFrameRequest request{};request.size=sizeof request;request.long_edge=longEdge;request.flags=DAPPLE_FRAME_BACKGROUND;
  DappleImage output{};
  const bool ok=renderFrame(s,nullptr,lutPath,request,&output,nullptr,&working,true,toneReach,&target,[&](int w,int h){width=w;height=h;bandY=-1;bandRows=0;band.clear();onSize(w,h);});
  std::free(output.rgba);
  return ok&&exportProgressOk(s,1.f);
}
bool renderOutputFrame(DappleSession* s,const EditParams& params,const char* lutPath,int32_t longEdge,Image8& out,float toneReach){
  return renderOutputBands(s,params,lutPath,longEdge,[&](int w,int h){out.width=w;out.height=h;out.data.resize(std::size_t(w)*h*3);},
    [&](int y,int n,const std::uint8_t* rows){std::copy_n(rows,std::size_t(out.width)*n*3,out.data.data()+std::size_t(y)*out.width*3);return true;},toneReach);
}
}

char* dapple_session_analyze_json(DappleSession* session) { return dapple_session_analyze_params_json(session, nullptr); }

char* dapple_session_analyze_params_json(DappleSession* session, const char* params_json) {
  return guarded(
      [&]() -> char* {
        if (!session) {
          setError("null session");
          return nullptr;
        }
        EditParams params;
        if (!parseParams(params_json,params)) return nullptr;
        params=withFilmKey(session,params);
        auto proxy=sourceGuide(session,256);
        if (!proxy) {setError(proxy.error().message);return nullptr;}
        ToneAnalysis a=analyzeTone(**proxy,*session->camera,params);
        applyFilmHistogram(a,**proxy,*session->camera,params);
        return dupString(toneJson(a));
      },
      nullptr);
}

// Touch hint (wave 8): on pointer-down the editor calls this before the first parameter change. A short burst of the newest interactive frame is rendered on a
// background thread (the same frames a drag renders, results dropped) so the GPU clock that fell during the pause is up when the first real frame arrives;
// the burst ends at `burst_ms` or as soon as a real frame is requested. It runs only while a finger is down (one burst per call, never two at once).
// Round 10: the default is the GPU keep-warm pump (gpu_runtime.h keepWarm): GPU-only units of ~1.5 ms (at most two ahead of a frame, none submitted while
// a real frame is pending, more queued behind each frame of the drag), so a finger that moves at once is not held behind a burst frame. Section 55: a burst also heats the frame pool
// (ThreadPool::heat: the workers spin for the burst), so the first frame of the drag finds the cores at speed. DAPPLE_HINT_MODE=frames selects the frame burst below
// (measurement only), =off disables the hint.
static int32_t touchHintImpl(DappleSession* session, int32_t burst_ms);
int32_t dapple_session_touch_hint(DappleSession* session, int32_t burst_ms) {
  return guarded([&]() -> int32_t { return touchHintImpl(session, burst_ms); }, DAPPLE_ERROR);
}
static int32_t touchHintImpl(DappleSession* session, int32_t burst_ms) {
  if (!session || burst_ms == 0) return DAPPLE_OK;
  const char* hintMode = std::getenv("DAPPLE_HINT_MODE");
  if (hintMode && std::strcmp(hintMode, "off") == 0) return DAPPLE_OK;
  // the CPU side of the keep-warm: the pool's workers spin for the burst (the cores' clocks fell during the pause; the first frame's table stage needs them)
  if (burst_ms > 0) dapple::ThreadPool::instance().heat(burst_ms);
  if (!(hintMode && std::strcmp(hintMode, "frames") == 0)) {
#ifdef DAPPLE_HAVE_GPU
    dapple::engine::gpu::keepWarm(burst_ms);  // no-op when frames do not run on the GPU
#endif
    return DAPPLE_OK;
  }
  const bool prepareOnly = burst_ms < 0;  // one burst-size frame: builds the plans of that size now (idle), so the first real burst does not
  // Copy the snapshot and all strings before `begin()`: those copies may
  // throw, and `running` must not be left true in that case.
  auto snapshot = session->hint.take();
  if (!snapshot) return DAPPLE_OK;
  std::string json = snapshot->json, lut = snapshot->lut, active = snapshot->active;
  DappleFrameRequest rq = snapshot->rq;
  rq.flags |= DAPPLE_FRAME_INTERACTIVE;
  {  // the burst renders a larger frame than the drag does (DAPPLE_HINT_SCALE, default 3x the long edge): the GPU has to be close to saturated for its governor to step up
    const char* e = std::getenv("DAPPLE_HINT_SCALE");
    const double sc = e ? std::atof(e) : 3.0;
    if (sc > 0.0 && rq.long_edge > 0) rq.long_edge = std::max<std::int32_t>(rq.long_edge, std::int32_t(double(rq.long_edge) * sc));
  }
  // Register before creating the thread; close() closes the registry before
  // it cancels the burst, so a worker that has not entered yet cannot start
  // after the session is gone. The shared lease is held locally until after
  // every fallible step, including a failed std::thread construction.
  auto lease = session->enterActivity();
  if (!lease) return DAPPLE_OK;
  if (!session->hint.begin()) return DAPPLE_OK;  // another burst owns running_
  try {
    std::thread([session, json, lut, active, rq, burst_ms, prepareOnly, lease]() mutable {
      // A detached entry point must never let an exception reach
      // std::terminate; the lease releases the activity on every path.
      try {
        tlHintFrame = true;
        const std::uint64_t seq0 = session->hint.sequence();
        const auto t0 = std::chrono::steady_clock::now();
        rq.active_param = active.empty() ? nullptr : active.c_str();
        do {
          DappleImage img{};
          if (dapple_session_render_frame(session, json.c_str(), lut.empty() ? nullptr : lut.c_str(), &rq, &img, nullptr) != DAPPLE_OK) break;
          dapple_free_image(&img);
        } while (!prepareOnly && std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count() < double(burst_ms) && session->hint.sequence() == seq0);
      } catch (...) {
      }
      session->hint.finish();
    }).detach();
  } catch (...) {  // the local lease still holds the registration during this access
    session->hint.finish();
  }
  return DAPPLE_OK;
}

int32_t dapple_session_render_frame(DappleSession* session, const char* params_json, const char* lut_path,
                                    const DappleFrameRequest* request, DappleImage* out, char** analysis_json) {
  return guarded(
      [&]() -> int32_t {
        if (analysis_json) *analysis_json = nullptr;
        if (!out) {
          setError("null output");
          return DAPPLE_ERROR;
        }
        out->width = out->height = 0;
        out->rgba = nullptr;
        if (!session) {
          setError("null session");
          return DAPPLE_ERROR;
        }
        DappleFrameRequest rq{};
        if (request) {  // size-versioned: a shorter (older) struct leaves the newer fields zero
          const std::size_t n = request->size > 0 ? std::min<std::size_t>(std::size_t(request->size), sizeof rq) : sizeof rq;
          std::memcpy(&rq, request, n);
          rq.size = std::int32_t(sizeof rq);
        }
#ifdef DAPPLE_HAVE_GPU
        struct KeepWarmBracket {  // a real foreground frame is pending: the keep-warm pump submits nothing until it returned
          bool on;
          explicit KeepWarmBracket(bool o) : on(o) { if (on) dapple::engine::gpu::keepWarmFrame(1); }
          ~KeepWarmBracket() { if (on) dapple::engine::gpu::keepWarmFrame(-1); }
        } keepWarmBracket(!tlHintFrame && !(rq.flags & DAPPLE_FRAME_BACKGROUND));
#endif
        if (!tlHintFrame) {  // a real frame: remembered for the touch hint, and it ends a running burst
          session->hint.bump();
          if ((rq.flags & DAPPLE_FRAME_INTERACTIVE) && params_json) {
            DappleFrameRequest snapshot = rq;
            snapshot.active_param = nullptr;
            snapshot.external = nullptr;
            session->hint.publish(params_json, lut_path, rq.active_param, snapshot);
          }
        }
        bool ok = false;
        if (rq.flags & DAPPLE_FRAME_BACKGROUND) {
          // low priority work (detail session...): this thread, never the shared pool (the background pool while no finger is down). Efficiency cores and
          // nice 10 only while a finger is on a control: with no finger down the frame is the sharp picture the user is waiting for (the zoomed detail after
          // a finger-up), 3x slower on the efficiency cores of a Note10+ (sysperf.h setBackground).
          sys::setBackground(true, sys::interacting());
          try {
            ok = renderFrame(session, params_json, lut_path, rq, out, analysis_json);
          } catch (...) {
            sys::setBackground(false);
            throw;
          }
          sys::setBackground(false);
          return ok ? DAPPLE_OK : DAPPLE_ERROR;
        }
        const bool timed = (rq.flags & DAPPLE_FRAME_INTERACTIVE) != 0;
        const bool hintFrame = tlHintFrame;  // the touch hint's keep-warm frames are never shown: not in the trace
        std::string renderError;
        const std::function<void()> job = [&] {
          const auto t0 = std::chrono::steady_clock::now();
          if (!hintFrame && dapple::ftrace::on()) dapple::ftrace::beginFrame();
          const auto finish = [&]() noexcept {
            // Diagnostics must not replace the frame result or its original exception.
            try {
              if (timed)
                sys::adpf().reportDuration(std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - t0).count());
            } catch (...) {
            }
            try {
              if (!hintFrame)
                dapple::ftrace::endFrame(std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count(), rq.long_edge, out->width, out->height,
                                       timed ? 1 : 0, ok);
            } catch (...) {
            }
          };
          try {
            if (timed) {
              std::vector<std::int32_t> tids = ThreadPool::instance().workerTids();
              tids.push_back(RenderThread::instance().tid());
              sys::adpf().ensure(tids);
            }
            ok = renderFrame(session, params_json, lut_path, rq, out, analysis_json);
            if (!ok) renderError = dapple_last_error();
          } catch (...) {
            finish();
            throw;
          }
          finish();
        };
        RenderThread::instance().run(job);
        if (!ok && !renderError.empty()) setError(renderError);
        return ok ? DAPPLE_OK : DAPPLE_ERROR;
      },
      DAPPLE_ERROR);
}

int32_t dapple_session_cancel(DappleSession* session) {
  if (!session) return DAPPLE_ERROR;
  session->engine.cancel();  // lock-free: the render in flight (any thread) polls the ticket
  return DAPPLE_OK;
}

int32_t dapple_session_render_look_previews(DappleSession* session, const char* params_json, int32_t out_long_edge,
                                            DappleImage* out) {
  return guarded(
      [&]() -> int32_t {
        if (!out) {
          setError("null output");
          return DAPPLE_ERROR;
        }
        for (int i = 0; i < 9; ++i) out[i] = DappleImage{0, 0, nullptr};
        if (!session) {
          setError("null session");
          return DAPPLE_ERROR;
        }
        EditParams base;
        if (!parseParams(params_json, base)) return DAPPLE_ERROR;
        base.hasPalette = false;
        base.lookStrength = 100.f;
        for (int i = 0; i < 9; ++i) {
          EditParams p = base;
          p.look = looks()[i].id;
          DappleFrameRequest request{};request.size=sizeof request;request.long_edge=out_long_edge;request.flags=DAPPLE_FRAME_BACKGROUND;
          if (!renderFrame(session,nullptr,nullptr,request,&out[i],nullptr,&p)) {
            for (int j = 0; j < i; ++j) dapple_free_image(&out[j]);
            return DAPPLE_ERROR;
          }
        }
        return DAPPLE_OK;
      },
      DAPPLE_ERROR);
}

int32_t dapple_session_render_tone_previews(DappleSession* session, const char* params_json, int32_t out_long_edge,
                                            float strength, DappleImage* out) {
  return guarded(
      [&]() -> int32_t {
        if (!out) {
          setError("null output");
          return DAPPLE_ERROR;
        }
        for (int i = 0; i < 9; ++i) out[i] = DappleImage{0, 0, nullptr};
        if (!session) {
          setError("null session");
          return DAPPLE_ERROR;
        }
        EditParams base;
        if (!parseParams(params_json, base)) return DAPPLE_ERROR;
        // Previews show each class at full strength with a wide reach so the nine cells are
        // clearly different; `strength` only matters when given explicitly (>= 0).
        const float s = strength >= 0.f ? std::min(100.f, strength) : 100.f;
        for (int i = 0; i < 9; ++i) {
          EditParams p = base;
          p.toneTarget = toneClasses()[i].name;
          p.toneStrength = s;
          DappleFrameRequest request{};request.size=sizeof request;request.long_edge=out_long_edge;request.flags=DAPPLE_FRAME_BACKGROUND;
          if (!renderFrame(session,nullptr,nullptr,request,&out[i],nullptr,&p,false,20.f)) {
            for (int j = 0; j < i; ++j) dapple_free_image(&out[j]);
            return DAPPLE_ERROR;
          }
        }
        return DAPPLE_OK;
      },
      DAPPLE_ERROR);
}

// ---- Base swatches (dapple_session_base_previews) ----
// One small interactive frame per base id on the session's own picture: the shared work (the downscaled source of that long edge, the tone proxy, geometry, the engine
// plans and the film tables) is the session's and is reused from one base to the next; only the base changes. Frames use the coarse film tier (prebaked tables), run on
// the calling thread at background priority and yield to the editor: between two bases the call waits while a finger is down (dapple_set_interaction), or while a
// touch-hint burst runs, and it holds the session lock only for one frame at a time.
int32_t dapple_session_base_previews(DappleSession* session, const char* params_json, const char* const* base_ids, int32_t n, int32_t long_edge,
                                     DappleImage* out) {
  return guarded(
      [&]() -> int32_t {
        if (!out || n <= 0 || n > 256) {
          setError("base previews: bad output");
          return DAPPLE_ERROR;
        }
        for (int i = 0; i < n; ++i) out[i] = DappleImage{0, 0, nullptr};
        if (!session) {
          setError("null session");
          return DAPPLE_ERROR;
        }
        EditParams base;
        if (!parseParams(params_json, base)) return DAPPLE_ERROR;
        const std::uint64_t mine = session->swatchSeq.fetch_add(1) + 1;  // a newer request or a cancel makes this one stop
        const auto cancelled = [&] { return session->swatchSeq.load() != mine; };
        const auto lib = film::defaultLibrary();
        struct Background {  // the calling thread is a background thread for the whole call
          Background() { sys::setBackground(true); }
          ~Background() { sys::setBackground(false); }
        } background;
        int done = 0;
        tlSwatchMatchMs = tlSwatchTablesMs = tlSwatchExecMs = 0;
        tlSwatchGpu = 0;
        const auto tBatch = std::chrono::steady_clock::now();
        for (int i = 0; i < n && !cancelled(); ++i) {
          while ((sys::interacting() || session->hint.running()) && !cancelled()) std::this_thread::sleep_for(std::chrono::milliseconds(4));
          if (cancelled()) break;
          EditParams p = base;
          std::string id = base_ids && base_ids[i] ? base_ids[i] : "";
          if (!id.empty() && !isModernId(id) && !(lib && lib->find(id))) {
            stageLog("base previews: unknown base '%.40s', standard rendering", id.c_str());
            id.clear();
          }
          p.filmStock = id;
          DappleFrameRequest rq{};
          rq.size = std::int32_t(sizeof rq);
          rq.long_edge = long_edge > 0 ? long_edge : 96;
          rq.flags = DAPPLE_FRAME_INTERACTIVE | DAPPLE_FRAME_BACKGROUND;
          rq.bake_size = 33;  // a 96 px picture does not need the 57-node lattice of a drag frame: a modern base bakes in a fraction of the time
          rq.active_param = "film_swatch";  // not a grain slider; a table-moving name: the coarse print tier (cached tables, never a bake on this thread)
          DappleImage img{0, 0, nullptr};
          bool ok = false;
          try {
            ok = renderFrame(session, nullptr, nullptr, rq, &img, nullptr, &p);
          } catch (const std::exception& e) {
            setError(e.what());
          }
          if (ok && img.rgba) {
            out[i] = img;
            ++done;
          } else {
            dapple_free_image(&img);
          }
        }
        stageLog("base previews: %d of %d at %d px in %.0f ms (film match %.0f, tables %.0f, exec %.0f; %d on GPU)%s", done, n, long_edge > 0 ? long_edge : 96, msSince(tBatch),
                 tlSwatchMatchMs, tlSwatchTablesMs, tlSwatchExecMs, tlSwatchGpu, cancelled() ? " cancelled" : "");
        if (done == 0 && !cancelled()) return DAPPLE_ERROR;  // every frame failed (the error of the last one is set)
        return DAPPLE_OK;
      },
      DAPPLE_ERROR);
}

void dapple_session_base_previews_cancel(DappleSession* session) {
  if (session) session->swatchSeq.fetch_add(1);
}
