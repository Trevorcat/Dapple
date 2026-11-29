#include "session.h"

using namespace dapple;
using namespace capi;
namespace fs = std::filesystem;

namespace capi {

// ---- streaming export (docs/engine/pipeline-architecture.md section 42) -------------------------------------------------------------------
bool ensureSource(DappleSession* s) {
  if (!s || (!s->lazyOpen.load()&&!s->storeSourcePending.load())) return true;
  try {
    std::lock_guard<std::recursive_mutex> lk(s->lazyMtx);
    auto store=sourceStoreShared(s);
    if(!store){setError("session has no prepared canonical source");return false;}
    if(!store->attachHostBacking(s->sourceOwned)){
      setError("source cannot adopt the session's shared host backing");return false;
    }
    const auto t0=std::chrono::steady_clock::now();
    auto ready=store->materializeHost();
    if(!ready){setError(ready.error().message);return false;}
    const auto& backing=*ready;
    if(!backing||backing.get()!=s->sourceOwned.get()||backing->linear.width!=store->width()||
        backing->linear.height!=store->height()||backing->linear.data.size()!=std::size_t(store->width())*store->height()*3){
      setError("source has invalid shared host backing");return false;
    }
    for(float value:backing->linear.data)if(!std::isfinite(value)){setError("source contains non-finite colors");return false;}
    // Readiness changes pixels, not the store's identity or its resident lease.
    // Recipes captured by a device store own their input independently.
    s->storeSourcePending = false;
    s->lazy.reset(); s->lazyOpen = false;
    stageLog("session materialised %dx%d in %.0f ms (explicit whole-picture consumer)",
             s->source.linear.width, s->source.linear.height, msSince(t0));
    return true;
  } catch (const std::exception& e) {
    setError(std::string("exception: ") + e.what());
  } catch (...) {
    setError("unknown exception");
  }
  return false;
}

}  // namespace capi

namespace capi {

// The progress of an export (per band): false = the caller cancelled (dapple_session_set_export_progress).
bool exportProgressOk(DappleSession* s, float f) { return !s->exportProgress || s->exportProgress(std::clamp(f, 0.f, 1.f), "export", s->exportProgressUser) == 0; }

// 8-bit sRGB -> Display P3 on rows (srgb8ToDisplayP3 of the whole picture, band by band: a per-pixel table + matrix).
void srgb8RowsToDisplayP3(std::uint8_t* rgb, std::size_t pixels) {
  Image8 tmp;
  tmp.width = int(pixels), tmp.height = 1;
  tmp.data.assign(rgb, rgb + pixels * 3);
  srgb8ToDisplayP3(tmp);
  std::memcpy(rgb, tmp.data.data(), pixels * 3);
}

}  // namespace capi
