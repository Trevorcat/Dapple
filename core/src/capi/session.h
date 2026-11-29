// Internal header of the C API implementation (core/src/capi/*.cpp): the session object and the helpers the translation units share.
// Not part of the public API (that is dapple/dapple_c.h).
#pragma once

#include "dapple/dapple_c.h"
#include "../support/file_util.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdarg>
#include <cmath>
#include <cstdio>
#include <ctime>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <map>
#include <memory>
#include <optional>
#include <mutex>
#include <thread>
#include <chrono>
#include <string>
#include <vector>
#include <condition_variable>
#include <filesystem>
#include <functional>

#include "dapple/auto_adjust.h"
#include "dapple/camera.h"
#include "dapple/decoder.h"
#include "dapple/mosaic.h"
#include "engine/nodes/demosaic/demosaic.h"
#include "dapple/edit_params.h"
#include "dapple/encode.h"
#include "../io/exif_writer.h"
#include "dapple/film.h"
#include "dapple/film_match.h"
#include "dapple/look.h"
#include "dapple/lut.h"
#include "engine/nodes/point/point.h"
#include "../io/dng_thumbnail.h"
#include "dapple/tone.h"
#include "dapple/ultrahdr.h"
#include "../support/parallel.h"
#include "../support/determinism.h"
#include "../support/sysperf.h"
#include "dapple/xmp_preset.h"
#include "engine/exec/engine_session.h"  // the frame engine: every frame and export
#include "engine/nodes/point/cpu.h"
#include "../adjustments/local/local_eval.h"
#include "../adjustments/warp/warp_field.h"
#include "../masks/ai_masks.h"
#include "engine/nodes/film/film_async.h"
#include "engine/nodes/film/frame_trace.h"
#include "../color/color.h"
#include "../pipeline/export_stream.h"  // streaming (band) export, docs/engine/pipeline-architecture.md section 42
#include "../support/mem_probe.h"
#include "engine/nodes/film/film_nodes.h"  // releaseFrameWorkspaces (dapple_memory_trim)
#ifdef DAPPLE_HAVE_GPU
#include "engine/exec/gpu_runtime.h"  // optional GPU executor (core/gpu): runtime flag, status; frames go through EngineSession
#include "engine/nodes/demosaic/demosaic_backend.h"  // GPU Demosaic backend for the decoder (own device, docs 32)
#include "engine/hal/hal.h"  // live device memory (memory report)
#endif

#ifndef DAPPLE_VERSION_STRING
#define DAPPLE_VERSION_STRING "0.1.0"
#endif

struct DappleSession {
  explicit DappleSession(std::shared_ptr<dapple::SourceImage> backing = {});
  DappleSession(const DappleSession&) = delete;
  DappleSession& operator=(const DappleSession&) = delete;
  // The reference keeps existing source access syntax; the immutable owner
  // pointer cannot be rebound while stores/renderers share its host allocation.
  const std::shared_ptr<dapple::SourceImage> sourceOwned;
  dapple::SourceImage& source = *sourceOwned;
  std::atomic<bool> storeSourcePending{false}, deviceSourceBacked{false};
  std::once_flag photoIdOnce;  // photoId: the 16 hex digits of the AI plane ids (aimask::photoIdOf), computed on first use
  std::string photoId;
  const dapple::CameraProfile* camera = nullptr;  // &cameraOwned: the profile with this file's exposure anchor
  dapple::CameraProfile cameraOwned;

  // ---- interactive frame caches (see dapple_session_render_frame) ----
  std::mutex mtx;
  std::shared_ptr<dapple::SourceImage> proxy;                  // 256 px copy for the tonal analysis
  std::shared_ptr<const dapple::Lut3D> lutKeep;
  dapple::EditParams lastParams;
  bool haveLast = false;
  dapple::engine::EngineSession engine;  // interactive / final frames (docs/engine/pipeline-architecture.md)
  // film exposure that keeps the photo's key (film_match.h): own 256 px proxy, results cached by filmMatchKey()
  std::mutex keyMtx;
  std::shared_ptr<dapple::SourceImage> keyProxy;
  struct FilmKeyEntry {
    std::string key;
    dapple::FilmExposure ev;
    bool exact;
  };
  std::vector<FilmKeyEntry> filmKeys;
  std::string lastMatchStock;  // stock of the newest filmKeys entry (keyMtx)
  // The match values an interactive film frame actually used (keyMtx): they ease toward the latest landed match instead of stepping when a background solve lands
  // (docs/engine/pipeline-architecture.md section 57). stockLast = the newest landed match of each stock (the film map's remembered match).
  struct FilmUsed {
    bool valid = false;
    std::string stock;
    float ev = 0.f, pev = 0.f;
    double t = 0.0;
  } filmUsed;
  std::map<std::string, dapple::FilmExposure> stockLast;
  // background refresh of the match while a slider moves: the queue, its
  // payload and its running flag are one object with atomic publish/take/stop.
  struct FilmAsync {
    struct Job {
      dapple::EditParams params;
      std::string lut, key;
    };
    // Publishes a job; true means this caller owns starting the worker.
    bool publish(const dapple::EditParams& params, const std::string& lut, const std::string& key) {
      std::lock_guard<std::mutex> lock(mutex);
      this->params = params;
      this->lut = lut;
      this->key = key;
      have = true;
      if (running_) return false;
      running_ = true;
      return true;
    }
    // Thread creation failed (or the entry could not be registered).
    void rollbackStart() {
      std::lock_guard<std::mutex> lock(mutex);
      running_ = false;
    }
    void stop() {
      std::lock_guard<std::mutex> lock(mutex);
      have = false;
    }
    bool running() const {
      std::lock_guard<std::mutex> lock(mutex);
      return running_;
    }
    std::optional<Job> take() {
      std::lock_guard<std::mutex> lock(mutex);
      if (!have) return std::nullopt;
      have = false;
      return Job{params, lut, key};
    }
    // The worker's last act: if no new job arrived, stop accepting under the
    // same lock. A concurrent queue() then either observes running_ and is
    // taken by this loop, or observes the stop and starts a new worker.
    bool finishIfIdle() {
      std::lock_guard<std::mutex> lock(mutex);
      if (have) return false;
      running_ = false;
      return true;
    }
    bool idle() const {
      std::lock_guard<std::mutex> lock(mutex);
      return !have;
    }
   private:
    mutable std::mutex mutex;
    dapple::EditParams params;
    std::string lut, key;
    bool have = false, running_ = false;
    friend struct DappleSession;
  };
  std::mutex matchMtx;  // filmCache + keyProxy: the frame thread (exact solves) and the refresh worker
  FilmAsync filmAsync;
  // touch hint (dapple_session_touch_hint): the newest interactive frame
  // request, the sequence that ends a burst and the one-worker flag. All of
  // them live in the object that owns the snapshot and its lock.
  struct Hint {
    struct Snapshot {
      std::string json, lut, active;
      DappleFrameRequest rq{};
    };
    void publish(const char* json, const char* lut, const char* active, const DappleFrameRequest& rq) {
      std::lock_guard<std::mutex> lock(mutex);
      this->json = json ? json : "";
      this->lut = lut ? lut : "";
      this->active = active ? active : "";
      this->rq = rq;
      have = true;
    }
    std::optional<Snapshot> take() const {
      std::lock_guard<std::mutex> lock(mutex);
      if (!have) return std::nullopt;
      return Snapshot{json, lut, active, rq};
    }
    bool begin() {
      bool expected = false;
      return running_.compare_exchange_strong(expected, true);
    }
    void finish() { running_.store(false); }
    bool running() const { return running_.load(); }
    void bump() { sequence_.fetch_add(1, std::memory_order_relaxed); }
    std::uint64_t sequence() const { return sequence_.load(std::memory_order_relaxed); }
   private:
    mutable std::mutex mutex;
    std::string json, lut, active;
    DappleFrameRequest rq{};
    bool have = false;
    std::atomic<std::uint64_t> sequence_{0};
    std::atomic<bool> running_{false};
  };
  Hint hint;
  std::atomic<std::uint64_t> swatchSeq{0};  // dapple_session_base_previews: the newest request (or cancel) wins
  // Background workers (film-match refresh, touch-hint burst) own a lease in
  // this registry for their whole lifetime. Registration happens before the
  // thread is created; the destructor closes the registry under the same lock,
  // then cancels the work, then waits for the count to reach zero. The final
  // decrement and notify are one critical section, so close cannot return
  // while a worker still touches the session or its condition variable.
  //
  // Lease is private to Activity: it can only be produced by a successful
  // enter(), so no unrelated caller can decrement the count. It is held by a
  // shared_ptr: the creating frame keeps one reference until after every
  // fallible step (including a failed std::thread construction) has finished,
  // and a successfully created worker owns the other until it exits.
  struct Activity {
    struct Lease {
      ~Lease() { if (owner) owner->leave(); }
      Lease(const Lease&) = delete;
      Lease& operator=(const Lease&) = delete;
     private:
      friend struct Activity;
      explicit Lease(Activity* owner) : owner(owner) {}
      Activity* owner = nullptr;
    };
    std::shared_ptr<Lease> enter() {
      // Allocate the lease (and its control block) before taking the lock:
      // allocation may throw, and a throwing shared_ptr would destroy an
      // armed Lease whose leave() locks this same mutex. The unarmed lease's
      // destructor is a no-op; only the locked section arms it.
      std::shared_ptr<Lease> lease(new Lease(nullptr));
      std::lock_guard<std::mutex> lock(mutex);
      if (closing) return {};
      ++running;
      lease->owner = this;
      return lease;  // no allocation or throw after arming
    }
    void leave() {
      std::lock_guard<std::mutex> lock(mutex);
      if (--running == 0) cv.notify_all();
    }
    template <class Cancel>
    void closeAndWait(Cancel&& cancel) {
      {
        std::lock_guard<std::mutex> lock(mutex);
        closing = true;
      }
      cancel();
      std::unique_lock<std::mutex> lock(mutex);
      cv.wait(lock, [&] { return running == 0; });
    }
   private:
    std::mutex mutex;
    std::condition_variable cv;
    int running = 0;
    bool closing = false;
  };
  std::shared_ptr<Activity::Lease> enterActivity() { return activity.enter(); }
  Activity activity;
  ~DappleSession();
  dapple::FilmMatchCache filmCache;  // image statistics + remembered medians of the match (film_match.h)
  // Where the executors read the full-resolution source from (the GPU keeps a device copy per store identity)
  std::mutex storeMtx;
  std::shared_ptr<dapple::engine::SourceStore> store;
  std::shared_ptr<dapple::engine::SourceTransfers> sourceTransfers;  // survives an explicit CPU fallback
  // ---- streaming export (docs/engine/pipeline-architecture.md section 42) ----
  // A FULL open of a large mosaic RAW keeps the cached mosaic instead of the float picture: source.linear stays empty (meta and scene flag are
  // set) until a call needs the whole picture (ensureSource); explicit outputs consume the same source through GPU tiles.
  std::unique_ptr<dapple::LazyFull> lazy;
  std::atomic<bool> lazyOpen{false};
  std::recursive_mutex lazyMtx;
  std::shared_ptr<dapple::xstream::BandSource> bands;  // the band source of the export in flight: its row cache carries the analysis pass's rows to the render
  std::filesystem::path fullRawPath;                   // a FULL open of a RAW at natural size (retained input identity for explicit archive metadata)
  DappleProgressFn exportProgress = nullptr;           // dapple_session_set_export_progress
  void* exportProgressUser = nullptr;
};

using namespace dapple;
namespace fs = std::filesystem;

namespace capi {

// Live sessions (dapple_memory_report_json, pipeline-architecture.md 42.9): registered for their whole lifetime.
std::mutex& sessionRegistryMutex();
std::vector<DappleSession*>& sessionRegistry();

// ---- error channel, strings, JSON writing, LUT cache (session.cpp) ----
const std::string& lastError();
void setError(std::string message);
char* dupString(const std::string& s);
// UTF-8 C string -> path (std::filesystem handles non-ASCII on Windows).
fs::path toPath(const char* utf8);
const CameraRegistry& cameras();
const DecoderRegistry& decoders();
std::string esc(const std::string& s);
std::string q(const std::string& s);
std::string n(double v);
std::shared_ptr<const Lut3D> loadLut(const std::string& pathUtf8);
bool parseParams(const char* paramsJson, EditParams& params);
// In place: 8-bit sRGB -> 8-bit Display P3 (colorimetric, D65, same transfer curve).
void srgb8ToDisplayP3(Image8& img);
bool fillImage(const Image8& img, DappleImage* out);
// One-line stage log (field diagnostics): tag dapple_engine on Android, os_log on Apple, stderr elsewhere.
void stageLog(const char* fmt, ...) __attribute__((format(printf, 1, 2)));
double msSince(std::chrono::steady_clock::time_point t0);

// Runs `fn`; an exception becomes the error message and `failure`.
template <class Fn>
auto guarded(Fn&& fn, decltype(fn()) failure) -> decltype(fn()) {
  try {
    return fn();
  } catch (const std::exception& e) {
    setError(std::string("exception: ") + e.what());
  } catch (...) {
    setError("unknown exception");
  }
  return failure;
}

// The same for entry points that return nothing.
template <class Fn>
void guardedVoid(Fn&& fn) {
  try {
    fn();
  } catch (const std::exception& e) {
    setError(std::string("exception: ") + e.what());
  } catch (...) {
    setError("unknown exception");
  }
}

// ---- film match (film.cpp) ----
// `params` with EditParams::filmKeyEv set: the EV that puts the film render's median lightness where the normal develop
// render of the same edit has it (film_match.h). A few film evaluations of the 256 px proxy, cached by key.
EditParams withFilmKey(DappleSession* s, EditParams params, const char* lutPath = nullptr, bool interactive = false);
// Clock of the match easing in seconds (tests inject one; null = steady_clock). Not part of the C API.
void setFilmClockForTest(double (*fn)());

// All encoded output is a sink of the same frame assembly.
bool renderOutputFrame(DappleSession*,const EditParams&,const char* lutPath,int32_t longEdge,Image8&,float toneReach=1.f);
// Where the executors read the full-resolution source from (the GPU keeps a device copy per store identity).
std::shared_ptr<dapple::engine::SourceStore> sourceStoreShared(DappleSession* s);
#ifdef DAPPLE_HAVE_GPU
// What a whole-frame GPU export of a W x H picture adds on this device (42.9). `extra` counts on unified memory (the GPU's images come out of the RAM
// the CPU budget is about); `fits` = false when the driver's budget (VK_EXT_memory_budget) cannot hold the resident source, the film images and the
// pool. No active device: nothing to add, fits.
struct GpuWhole {
  bool active = false, unified = false, fits = true;
  std::size_t extra = 0, need = 0, free = 0;
};
GpuWhole gpuWholeCheck(int W, int H, bool film);
#endif

// ---- streaming export of a lazy session (stream.cpp), section 42 ----
// A lazy FULL session gets its float picture here when a call needs the whole of it (no-op otherwise).
bool ensureSource(DappleSession* s);
Result<std::shared_ptr<SourceImage>> sourceGuide(DappleSession*,int longEdge);
using RowSink = std::function<bool(int y0, int n, const std::uint8_t* rgb)>;
bool exportProgressOk(DappleSession*,float);
void srgb8RowsToDisplayP3(std::uint8_t*,std::size_t);
bool renderOutputBands(DappleSession*,const EditParams&,const char* lutPath,int32_t longEdge,
                       const std::function<void(int,int)>& onSize,const RowSink&,float toneReach=1.f);
// ---- export (export.cpp, hdr.cpp) ----
int exportSpaceOf(const char* optionsJson);
bool applyExportMeta(DappleSession* s, const char* optionsJson, const Image8& img, JpegOptions& jo);
// Streaming export of a lazy session: 1 = written, 0 = this edit cannot stream, -1 = failed.
int streamExportJpeg(DappleSession* s, const EditParams& ep, const char* lutPath, int32_t outLongEdge, int32_t quality, const char* outPath,
                     const char* exportJson, bool hdr, float headroom, DappleHdrInfo* info);
struct HdrDecision {
  float H = 0.f, peak = 0.f;
  int reason = 0;
  Image8 bright;  // at H
};
// Decides H (requested 0 = from the scene) and renders the bright rendition at `longEdge`.
bool hdrDecide(DappleSession* s, const EditParams& params, const char* lutPath, int longEdge, float requested, HdrDecision& d);
void fillHdrInfo(DappleHdrInfo* info, const HdrDecision& d, bool written, float gainMax, float capMax);
bool writeBytesAtomic(const fs::path& path, const std::vector<std::uint8_t>& bytes);

// ---- local rasters and AI masks (ai.cpp) ----
std::vector<std::string> missingRasterIds(const EditParams& p);
// Export rule: every raster plane the edit uses must exist, else it is re-created (disk cache, then recomputation); if that fails the export fails.
bool ensureLocalRasters(DappleSession* s, const EditParams& p);
// A foreground exact frame never shows a silently empty AI mask: a plane of this photo that the edit references and the store no longer holds is
// re-created first. Failures are not errors of the frame.
void recreateLocalRastersSoft(DappleSession* s, const EditParams& p);

}  // namespace capi
using namespace capi;
