// Internal header of the C API implementation (core/src/capi/*.cpp): the session object and the helpers the translation units share.
// Not part of the public API (that is dapple/dapple_c.h).
#pragma once

#include "dapple/dapple_c.h"
#include "session_state.h"
#include "../support/file_util.h"

#include <algorithm>
#include <atomic>
#include <cstdarg>
#include <cmath>
#include <cstdio>
#include <ctime>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <memory>
#include <mutex>
#include <thread>
#include <chrono>
#include <string>
#include <vector>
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
  capi::FilmMatchState film;
  capi::SessionHint hint;
  std::atomic<std::uint64_t> swatchSeq{0};  // dapple_session_base_previews: the newest request (or cancel) wins
  std::shared_ptr<capi::SessionActivity::Lease> enterActivity() { return activity.enter(); }
  capi::SessionActivity activity;
  ~DappleSession();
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

namespace capi {

namespace fs = std::filesystem;

// Live sessions (dapple_memory_report_json, pipeline-architecture.md 42.9): registered for their whole lifetime.
std::mutex& sessionRegistryMutex();
std::vector<DappleSession*>& sessionRegistry();

// ---- error channel, strings, JSON writing, LUT cache (session.cpp) ----
const std::string& lastError();
void setError(std::string message);
char* dupString(const std::string& s);
// UTF-8 C string -> path (std::filesystem handles non-ASCII on Windows).
fs::path toPath(const char* utf8);
const dapple::CameraRegistry& cameras();
const dapple::DecoderRegistry& decoders();
std::string esc(const std::string& s);
std::string q(const std::string& s);
std::string n(double v);
std::shared_ptr<const dapple::Lut3D> loadLut(const std::string& pathUtf8);
bool parseParams(const char* paramsJson, dapple::EditParams& params);
// In place: 8-bit sRGB -> 8-bit Display P3 (colorimetric, D65, same transfer curve).
void srgb8ToDisplayP3(dapple::Image8& img);
bool fillImage(const dapple::Image8& img, DappleImage* out);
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
// `params` with dapple::EditParams::filmKeyEv set: the EV that puts the film render's median lightness where the normal develop
// render of the same edit has it (film_match.h). A few film evaluations of the 256 px proxy, cached by key.
dapple::EditParams withFilmKey(DappleSession* s, dapple::EditParams params, const char* lutPath = nullptr, bool interactive = false);
// Clock of the match easing in seconds (tests inject one; null = steady_clock). Not part of the C API.
void setFilmClockForTest(double (*fn)());

// All encoded output is a sink of the same frame assembly.
bool renderOutputFrame(DappleSession*,const dapple::EditParams&,const char* lutPath,int32_t longEdge,dapple::Image8&,float toneReach=1.f);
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
dapple::Result<std::shared_ptr<dapple::SourceImage>> sourceGuide(DappleSession*,int longEdge);
const std::string& sessionPhotoId(DappleSession* s);
using RowSink = std::function<bool(int y0, int n, const std::uint8_t* rgb)>;
bool exportProgressOk(DappleSession*,float);
void srgb8RowsToDisplayP3(std::uint8_t*,std::size_t);
bool renderOutputBands(DappleSession*,const dapple::EditParams&,const char* lutPath,int32_t longEdge,
                       const std::function<void(int,int)>& onSize,const RowSink&,float toneReach=1.f);
// ---- export (export.cpp, hdr.cpp) ----
int exportSpaceOf(const char* optionsJson);
bool applyExportMeta(DappleSession* s, const char* optionsJson, const dapple::Image8& img, dapple::JpegOptions& jo);
// Streaming export of a lazy session: 1 = written, 0 = this edit cannot stream, -1 = failed.
int streamExportJpeg(DappleSession* s, const dapple::EditParams& ep, const char* lutPath, int32_t outLongEdge, int32_t quality, const char* outPath,
                     const char* exportJson, bool hdr, float headroom, DappleHdrInfo* info);
struct HdrDecision {
  float H = 0.f, peak = 0.f;
  int reason = 0;
  dapple::Image8 bright;  // at H
};
// Decides H (requested 0 = from the scene) and renders the bright rendition at `longEdge`.
bool hdrDecide(DappleSession* s, const dapple::EditParams& params, const char* lutPath, int longEdge, float requested, HdrDecision& d);
void fillHdrInfo(DappleHdrInfo* info, const HdrDecision& d, bool written, float gainMax, float capMax);
bool writeBytesAtomic(const fs::path& path, const std::vector<std::uint8_t>& bytes);

// ---- local rasters and AI masks (ai.cpp) ----
std::vector<std::string> missingRasterIds(const dapple::EditParams& p);
// Export rule: every raster plane the edit uses must exist, else it is re-created (disk cache, then recomputation); if that fails the export fails.
bool ensureLocalRasters(DappleSession* s, const dapple::EditParams& p);
// A foreground exact frame never shows a silently empty AI mask: a plane of this photo that the edit references and the store no longer holds is
// re-created first. Failures are not errors of the frame.
void recreateLocalRastersSoft(DappleSession* s, const dapple::EditParams& p);

}  // namespace capi
