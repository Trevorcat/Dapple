#include "session.h"
#include "dapple/merge.h"
#include "engine/nodes/demosaic/demosaic_backend.h"
#include "../support/json_lite.h"
#include "../merge/merge_source.h"
#include "../merge/hdr_source.h"
#include "../merge/pano_source.h"
#ifdef DAPPLE_HAVE_GPU
#include "engine/nodes/merge/merge_plane.h"
#endif

using namespace dapple;
using namespace capi;
namespace fs = std::filesystem;

namespace {

static_assert(sizeof(DappleProgressCell) == 8 && alignof(DappleProgressCell) == 4);
static_assert(offsetof(DappleProgressCell, fraction) == 0 && offsetof(DappleProgressCell, stage) == 4);
#if defined(_MSC_VER) && !defined(__clang__)
static_assert(std::atomic_ref<volatile float>::is_always_lock_free);
static_assert(std::atomic_ref<volatile int32_t>::is_always_lock_free);
static_assert(std::atomic_ref<volatile float>::required_alignment <= alignof(float));
static_assert(std::atomic_ref<volatile int32_t>::required_alignment <= alignof(int32_t));
#else
static_assert(__atomic_always_lock_free(sizeof(float), nullptr));
static_assert(__atomic_always_lock_free(sizeof(int32_t), nullptr));
static_assert(alignof(float) >= sizeof(float) && alignof(int32_t) >= sizeof(int32_t));
#endif

// NDK 28's libc++ has no atomic_ref. Both branches retain the C storage and its cv qualifiers.
template <class T>
T atomicLoad(const volatile T& value) noexcept {
#if defined(_MSC_VER) && !defined(__clang__)
  return std::atomic_ref<const volatile T>(value).load(std::memory_order_relaxed);
#else
  T result;
  __atomic_load(&value, &result, __ATOMIC_RELAXED);
  return result;
#endif
}

template <class T>
void atomicStore(volatile T& value, T desired) noexcept {
#if defined(_MSC_VER) && !defined(__clang__)
  std::atomic_ref<volatile T>(value).store(desired, std::memory_order_relaxed);
#else
  __atomic_store(&value, &desired, __ATOMIC_RELAXED);
#endif
}

Result<std::unique_ptr<DappleSession>> adoptMergeSource(mergeutil::Source source) {
  auto session=std::make_unique<DappleSession>(source.host);
  if (!source.pixels) return fail("merged result has no canonical source store");
  if (source.host) {
    if(source.host->linear.width!=source.pixels->width()||source.host->linear.height!=source.pixels->height()||
       source.host->linear.data.size()!=std::size_t(source.pixels->width())*source.pixels->height()*3)
      return fail("merged result has incompatible host backing");
  } else {
    session->source.meta=std::move(source.metadata);session->source.sceneReferred=source.sceneReferred;
    if(!source.pixels->attachHostBacking(session->sourceOwned))return fail("merged source cannot share its host backing");
    session->storeSourcePending=true;
  }
  session->store=std::move(source.pixels);session->sourceTransfers=session->store->transfers();
  session->deviceSourceBacked=session->store->supportsDeviceWindows();
  return session;
}

MergeControl makeControl(DappleProgressFn progress, void* user, const volatile int32_t* cancelFlag) {
  MergeControl c;
  auto cancelled = std::make_shared<std::atomic<bool>>(false);
  if (progress)
    c.progress = [progress, user, cancelled](float f, const char* stage) {
      if (progress(f, stage, user) != 0) cancelled->store(true);
    };
  c.shouldCancel = [cancelFlag, cancelled]() { return cancelled->load() || dapple_cancel_flag_load(cancelFlag) != 0; };
  return c;
}

std::vector<fs::path> toPaths(const char* const* paths, int32_t count) {
  std::vector<fs::path> out;
  for (int32_t i = 0; i < count; ++i) out.push_back(toPath(paths[i]));
  return out;
}

DecodeQuality qualityOf(const std::string& opts) {
  return jsonlite::text(opts, "quality", "full") == "preview" ? DecodeQuality::Preview : DecodeQuality::Full;
}

std::string hdrReportJson(const HdrReport& r) {
  std::string j = "{\"kind\":\"hdr\",\"base\":" + std::to_string(r.baseIndex) + ",\"fusion\":" + (r.exposureFusion ? "true" : "false");
  j += ",\"maxValue\":" + n(r.maxValue) + ",\"seconds\":{\"load\":" + n(r.secLoad) + ",\"align\":" + n(r.secAlign) +
       ",\"merge\":" + n(r.secMerge) + "},\"frames\":[";
  for (std::size_t i = 0; i < r.frames.size(); ++i) {
    const auto& f = r.frames[i];
    j += (i ? "," : "");
    j += "{\"path\":" + q(f.path) + ",\"evExif\":" + (std::isfinite(f.evExif) ? n(f.evExif) : "null") + ",\"evUsed\":" + n(f.evUsed) +
         ",\"evFromData\":" + (f.evFromData ? "true" : "false") + ",\"aligned\":" + (f.aligned ? "true" : "false") +
         ",\"alignMethod\":" + n(f.alignMethod) + ",\"alignScore\":" + n(f.alignScore) + ",\"shiftPx\":" + n(f.shiftPx) +
         ",\"ghostFraction\":" + n(f.ghostFraction) + "}";
  }
  j += "],\"warnings\":[";
  for (std::size_t i = 0; i < r.warnings.size(); ++i) j += (i ? "," : "") + q(r.warnings[i]);
  return j + "]}";
}

std::string panoReportJson(const PanoReport& r) {
  std::string j = "{\"kind\":\"pano\",\"projection\":" + q(toString(r.projection)) + ",\"framesUsed\":" + std::to_string(r.framesUsed) + ",\"used\":[";
  for (std::size_t i = 0; i < r.usedIndices.size(); ++i) j += (i ? "," : "") + std::to_string(r.usedIndices[i]);
  j += "],\"canvas\":[" + std::to_string(r.canvasWidth) + "," + std::to_string(r.canvasHeight) + "],\"crop\":[" + std::to_string(r.cropX) +
       "," + std::to_string(r.cropY) + "],\"validFraction\":" + n(r.validFraction) + ",\"seconds\":{\"load\":" + n(r.secLoad) +
       ",\"features\":" + n(r.secFeatures) + ",\"estimate\":" + n(r.secEstimate) + ",\"compose\":" + n(r.secCompose) + "},\"frames\":[";
  for (std::size_t i = 0; i < r.frames.size(); ++i) {
    const auto& f = r.frames[i];
    j += (i ? "," : "");
    j += "{\"path\":" + q(f.path) + ",\"focalPx\":" + n(f.focalPx) + ",\"yaw\":" + n(f.yawDeg) + ",\"pitch\":" + n(f.pitchDeg) +
         ",\"roll\":" + n(f.rollDeg) + ",\"inliers\":" + std::to_string(f.inliers) + "}";
  }
  j += "],\"warnings\":[";
  for (std::size_t i = 0; i < r.warnings.size(); ++i) j += (i ? "," : "") + q(r.warnings[i]);
  return j + "]}";
}

std::string focusReportJson(const FocusReport& r) {
  std::string j = "{\"kind\":\"focus\",\"base\":" + std::to_string(r.baseIndex) +
    ",\"framesUsed\":" + std::to_string(r.framesUsed) + ",\"canvas\":[" + std::to_string(r.canvasWidth) + "," +
    std::to_string(r.canvasHeight) + "],\"maxValue\":" + n(r.maxValue) + ",\"seconds\":{\"load\":" + n(r.secLoad) +
    ",\"align\":" + n(r.secAlign) + ",\"merge\":" + n(r.secMerge) + "},\"frames\":[";
  for (std::size_t i = 0; i < r.frames.size(); ++i) {
    const auto& f = r.frames[i];
    j += (i ? "," : "");
    j += "{\"path\":" + q(f.path) + ",\"aligned\":" + (f.aligned ? "true" : "false") +
      ",\"alignScore\":" + n(f.alignScore) + ",\"shiftPx\":" + n(f.shiftPx) + ",\"validFraction\":" + n(f.validFraction) + "}";
  }
  j += "],\"warnings\":[";
  for (std::size_t i = 0; i < r.warnings.size(); ++i) j += (i ? "," : "") + q(r.warnings[i]);
  return j + "]}";
}

}  // namespace

// ---------------------------------------------------------------------------------------------------------
// HDR merge, panorama, detection, Motion Photo
// ---------------------------------------------------------------------------------------------------------
int32_t dapple_progress_to_cell(float fraction, const char* stage, void* user) {
  auto* cell = static_cast<DappleProgressCell*>(user);
  if (!cell) return 0;
  static const char* const kStages[] = {"", "load", "align", "deghost", "merge", "features", "match",
                                        "estimate", "warp", "seams", "blend", "crop", "detect", "done"};
  int32_t code = 14;
  if (stage)
    for (int32_t i = 1; i < 14; ++i)
      if (std::strcmp(stage, kStages[i]) == 0) code = i;
  atomicStore(cell->stage, code);
  atomicStore(cell->fraction, fraction);
  return 0;
}

float dapple_progress_cell_fraction(const DappleProgressCell* cell) {
  return cell ? atomicLoad(cell->fraction) : 0.f;
}

int32_t dapple_progress_cell_stage(const DappleProgressCell* cell) {
  return cell ? atomicLoad(cell->stage) : 0;
}

void dapple_progress_cell_set_fraction(DappleProgressCell* cell, float fraction) {
  if (cell) atomicStore(cell->fraction, fraction);
}

int32_t dapple_cancel_flag_load(const volatile int32_t* flag) {
  return flag ? atomicLoad(*flag) : 0;
}

void dapple_cancel_flag_store(volatile int32_t* flag, int32_t value) {
  if (flag) atomicStore(*flag, value);
}

int32_t dapple_merge_available(void) { return guarded([&]() -> int32_t { return mergeAvailable() ? 1 : 0; }, 0); }

DappleSession* dapple_session_open_merged(const char* const* paths, int32_t count, const char* kind, const char* options_json,
                                          DappleProgressFn progress, void* user, const volatile int32_t* cancel_flag,
                                          char** report_json_out) {
  if (report_json_out) *report_json_out = nullptr;
  return guarded(
      [&]() -> DappleSession* {
        if (!paths || count < 2) {
          setError("merge needs at least two files");
          return nullptr;
        }
        const std::string k = kind ? kind : "";
        const std::string opts = options_json ? options_json : "";
        const auto files = toPaths(paths, count);
        const MergeControl ctl = makeControl(progress, user, cancel_flag);
        std::unique_ptr<DappleSession> session;
#ifdef DAPPLE_HAVE_GPU
        // Match ordinary opens without changing validation errors or creating a device.
        const bool validMerge = (k == "hdr" && count <= 9) || k == "focus" || (k == "pano" && count <= 20);
        if(validMerge)dapple::engine::gpu::installProvider();
        if (validMerge && (qualityOf(opts) == DecodeQuality::Full || int(jsonlite::number(opts, "longEdge", 0)) > 2048))
          dapple::demosaic::installGpuBackend();
#endif
        if (k == "hdr") {
          HdrOptions o;
          o.baseIndex = int(jsonlite::number(opts, "base", -1));
          o.deghost = deghostFromString(jsonlite::text(opts, "deghost", "mid"));
          o.align = jsonlite::boolean(opts, "align", true);
          o.quality = qualityOf(opts);
          o.longEdge = int(jsonlite::number(opts, "longEdge", 0));
          auto r = mergeutil::mergeHdrSource(files,o,ctl);
          if (!r) {
            setError(r.error().message);
            return nullptr;
          }
          if (report_json_out) *report_json_out = dupString(hdrReportJson(r->report));
          auto adopted=adoptMergeSource(std::move(r->source));
          if(!adopted){setError(adopted.error().message);return nullptr;}session=std::move(*adopted);
        } else if (k == "focus") {
          FocusOptions o;
          o.baseIndex = int(jsonlite::number(opts, "base", -1));
          o.align = jsonlite::boolean(opts, "align", true);
          o.quality = qualityOf(opts);
          o.longEdge = int(jsonlite::number(opts, "longEdge", 0));
          auto r = mergeutil::mergeFocusSource(files,o,ctl);
          if (!r) { setError(r.error().message); return nullptr; }
          if (report_json_out) *report_json_out = dupString(focusReportJson(r->report));
          auto adopted=adoptMergeSource(std::move(r->source));
          if(!adopted){setError(adopted.error().message);return nullptr;}session=std::move(*adopted);
        } else if (k == "pano") {
          PanoOptions o;
          o.projection = panoProjectionFromString(jsonlite::text(opts, "projection", "cyl"));
          o.crop = jsonlite::boolean(opts, "crop", true);
          o.fill = jsonlite::boolean(opts, "fill", false);
          o.baseIndex = int(jsonlite::number(opts, "base", -1));
          o.exposureCompensation = jsonlite::boolean(opts, "exposureComp", true);
          o.quality = qualityOf(opts);
          o.longEdge = int(jsonlite::number(opts, "longEdge", 0));
          auto r = mergeutil::stitchPanoramaSource(files,o,ctl);
          if (!r) {
            setError(r.error().message);
            return nullptr;
          }
          if (report_json_out) *report_json_out = dupString(panoReportJson(r->report));
          auto adopted=adoptMergeSource(std::move(r->source));
          if(!adopted){setError(adopted.error().message);return nullptr;}session=std::move(*adopted);
        } else {
          setError("unknown merge kind '" + k + "' (expected \"hdr\", \"focus\" or \"pano\")");
          return nullptr;
        }
        session->cameraOwned = dapple::effectiveCamera(cameras(), session->source.meta);
        session->camera = &session->cameraOwned;
        return session.release();
      },
      nullptr);
}

int32_t dapple_session_save_linear(DappleSession* session, const char* out_path, const char* format) {
  return guarded(
      [&]() -> int32_t {
        if (!session) {
          setError("null session");
          return DAPPLE_ERROR;
        }
        const std::string f = format ? format : "dng";
        if (f!="dng" && f!="tiff" && f!="tif") {
          setError("unknown format '"+f+"' (expected dng or tiff)");return DAPPLE_ERROR;
        }
        std::shared_ptr<engine::SourceStore> store;
        {
          std::lock_guard<std::recursive_mutex> sourceLock(session->lazyMtx);
          std::lock_guard<std::mutex> storeLock(session->storeMtx);
          store=session->store;
        }
        if (!store) {
          if (!ensureSource(session)) return DAPPLE_ERROR;
          std::lock_guard<std::recursive_mutex> sourceLock(session->lazyMtx);
          store=std::make_shared<engine::MemorySourceStore>(session->sourceOwned);
        }
        // Archive consumes bounded rows without changing editor source readiness,
        // identity or the live GPU lease. The same writer owns TIFF/DNG math.
        const auto ticket=session->engine.ticket();
        std::atomic<bool> callbackCancelled{false};
        MergeControl archive;
        archive.shouldCancel=[&]{return callbackCancelled.load(std::memory_order_relaxed)||
          session->engine.cancelCell()->load(std::memory_order_relaxed)!=ticket;};
        archive.progress=[&](float fraction,const char* stage){
          if(session->exportProgress&&session->exportProgress(fraction,stage,session->exportProgressUser)!=0)
            callbackCancelled.store(true,std::memory_order_relaxed);
        };
        std::function<Result<void>(int,const ImageF&)> retain;
#ifdef DAPPLE_HAVE_GPU
        std::shared_ptr<engine::gpu::merge::Plane> recovery;
        engine::SourceRange retainedRange{INFINITY,-INFINITY,0};
        if(store->canRetainArchive()&&!store->hasRecoveryBacking()){
          auto lease=store->deviceImage();
          if(!lease){setError("canonical device source unavailable before archive");return DAPPLE_ERROR;}
          auto plane=engine::gpu::merge::Plane::create(lease->context,store->width(),store->height(),store->sceneReferred(),store->transfers(),true);
          if(!plane){setError(plane.error().message);return DAPPLE_ERROR;}recovery=std::move(*plane);
          retain=[&](int y,const ImageF& rows)->Result<void>{
            for(float value:rows.data){if(!std::isfinite(value))return fail("non-finite recovery pixels");
              retainedRange.minimum=std::min(retainedRange.minimum,value);retainedRange.maximum=std::max(retainedRange.maximum,value);++retainedRange.finiteValues;}
            return recovery->writeRows(y,rows);
          };
        }
#endif
        auto r=writeLinearSource(*store,session->source.meta,toPath(out_path),f=="dng",0,archive,retain);
#ifdef DAPPLE_HAVE_GPU
        if(r&&recovery){
          auto backing=recovery->publish(session->source.meta,retainedRange);
          if(!backing)r=std::unexpected(backing.error());
          else r=store->setRecoveryBacking(std::move(*backing));
        }
#endif
        if (!r) {
          setError(r.error().message);
          return DAPPLE_ERROR;
        }
        return DAPPLE_OK;
      },
      DAPPLE_ERROR);
}

char* dapple_detect_sequences_json(const char* const* paths, int32_t count, const char* options_json, DappleProgressFn progress,
                                   void* user, const volatile int32_t* cancel_flag) {
  return guarded(
      [&]() -> char* {
        if (!paths || count < 0) {
          setError("bad arguments");
          return nullptr;
        }
        const std::string opts = options_json ? options_json : "";
        DetectOptions d;
        d.maxGapSeconds = jsonlite::number(opts, "maxGapSeconds", d.maxGapSeconds);
        d.panoGapSeconds = jsonlite::number(opts, "panoGapSeconds", d.panoGapSeconds);
        d.minEvStep = jsonlite::number(opts, "minEvStep", d.minEvStep);
        d.minEvSpread = jsonlite::number(opts, "minEvSpread", d.minEvSpread);
        d.verifyContent = jsonlite::boolean(opts, "verifyContent", true);
        const MergeControl ctl = makeControl(progress, user, cancel_flag);
        std::vector<FrameInfo> frames;
        std::vector<int> original;  // index into `paths` of each probed frame
        std::vector<int> unreadable;
        for (int32_t i = 0; i < count; ++i) {
          if (ctl.cancelled()) {
            setError("cancelled");
            return nullptr;
          }
          auto fi = probeFrame(toPath(paths[i]));
          if (fi) {
            frames.push_back(std::move(*fi));
            original.push_back(i);
          } else {
            unreadable.push_back(i);
          }
          ctl.report(0.5f * float(i + 1) / float(std::max<int32_t>(1, count)), "detect");
        }
        MergeControl inner = ctl;
        inner.progress = nullptr;
        const auto groups = detectSequences(frames, d, inner);
        ctl.report(1.f, "detect");
        std::string j = "{\"frames\":[";
        for (std::size_t i = 0; i < frames.size(); ++i) {
          const FrameInfo& f = frames[i];
          j += (i ? "," : "");
          j += "{\"index\":" + std::to_string(original[i]) + ",\"path\":" + q(pathToUtf8(f.path)) + ",\"timestamp\":" +
               std::to_string(f.meta.timestamp) + ",\"ev\":" + (f.exposureKnown ? n(f.exposureStops) : "null") + ",\"iso\":" + n(f.meta.iso) +
               ",\"shutter\":" + n(f.meta.shutterSeconds) + ",\"aperture\":" + n(f.meta.aperture) + ",\"focalLength\":" + n(f.meta.focalLengthMm) +
               ",\"sequence\":" +
               (f.hasSequence ? "{\"length\":" + std::to_string(f.sequenceLength) + ",\"number\":" + std::to_string(f.sequenceImageNumber) +
                                    ",\"file\":" + std::to_string(f.sequenceFileNumber) + ",\"releaseMode\":" + std::to_string(f.releaseMode) +
                                    ",\"focusPosition\":" + (f.focusPosition >= 0 ? std::to_string(f.focusPosition) : "null") + "}"
                              : std::string("null")) + "}";
        }
        j += "],\"groups\":[";
        for (std::size_t g = 0; g < groups.size(); ++g) {
          const auto& gr = groups[g];
          j += (g ? "," : "");
          j += std::string("{\"kind\":") + (gr.kind == SequenceGroup::Kind::Bracket ? "\"bracket\"" :
              gr.kind == SequenceGroup::Kind::Burst ? "\"burst\"" : gr.kind == SequenceGroup::Kind::Focus ? "\"focus\"" : "\"panorama\"") +
               ",\"expectedCount\":" + std::to_string(gr.expectedCount) +
               ",\"confidence\":" + n(gr.confidence) + ",\"reason\":" + q(gr.reason) + ",\"start\":" + std::to_string(gr.startTime) +
               ",\"end\":" + std::to_string(gr.endTime) + ",\"frames\":[";
          for (std::size_t i = 0; i < gr.indices.size(); ++i)
            j += (i ? "," : "") + std::string("{\"index\":") + std::to_string(original[gr.indices[i]]) + ",\"path\":" + q(gr.paths[i]) +
                 ",\"evStep\":" + n(gr.evSteps[i]) + "}";
          j += "]}";
        }
        j += "],\"unreadable\":[";
        for (std::size_t i = 0; i < unreadable.size(); ++i) j += (i ? "," : "") + std::to_string(unreadable[i]);
        j += "]}";
        return dupString(j);
      },
      nullptr);
}
