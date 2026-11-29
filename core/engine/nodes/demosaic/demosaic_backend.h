#pragma once
// Seam between the decoder (dapple_core) and the GPU Demosaic runner (dapple_gpu, optional library): the decoder asks for a GPU demosaic of a
// rectangle, the GPU library installs the implementation (demosaic::installGpuBackend(), called by the C API next to gpu::installProvider()).
// Without a backend, with the GPU runtime switch off, or when the device fails, the decoder runs the CPU node.
#include <cstddef>
#include <string>

#include "engine/nodes/demosaic/demosaic.h"
#include "engine/exec/source_store.h"

namespace dapple::demosaic {

class GpuBackend {
 public:
  virtual ~GpuBackend() = default;
  // True when the GPU may be used now (runtime switch on and a device usable). `why` says why not.
  virtual bool available(std::string& why) = 0;
  // Whether the GPU is the faster node for this work on this device (measured once per device, see demosaic_gpu.cpp; separately for a whole frame and for a
  // region). The decoder runs the CPU node when this says no: the slower node is never used. Default: yes.
  virtual bool prefer(const Desc& d, Rect roi, std::string& why) { (void)d, (void)roi, (void)why; return true; }
  // Demosaic `roi` into out (interleaved float RGB). False = failed / unavailable: the caller falls back to the CPU node.
  virtual bool run(const Desc& d, Rect roi, float* out, std::size_t strideFloats, std::string& why) = 0;
  // Memory (pipeline-architecture.md 42.9): gives the backend's device and its tile buffers back (created again on the next run). Waits for a run in
  // flight. True when something was released.
  virtual bool trim() { return false; }
  // Internal diagnostic identity only; never initializes a device.
  virtual const void* deviceIdentityForTest() { return nullptr; }
  // Resident output has a distinct policy domain: host-output timing/verdicts
  // include full readback and cannot decide this path. Null preserves CPU fallback.
  virtual std::unique_ptr<engine::SourceStore> deviceSource(const Desc&, Rect, const ShotMetadata&, bool,
                                                           std::string&) { return {}; }
  // Caller-owned, unpublished destination (one job's bounded reusable tile).
  // No allocation/readback; the caller retains the target throughout the job.
  virtual bool deviceInto(const Desc&, Rect, const engine::DeviceImageLease&, std::string&) { return false; }
};

void setGpuBackend(GpuBackend* b);
GpuBackend* gpuBackend();

#ifdef DAPPLE_HAVE_GPU
// Defined in dapple_gpu (demosaic_gpu.cpp): creates the backend (own device, created on first use) and registers it. Idempotent.
void installGpuBackend();
// Tests: called by the verdict probe once it has judged the conditions it starts under, before it times anything (null = none).
void setProbeStartHookForTest(void (*hook)());
// Called after a submitted tile's readback invalidation, outside the device turn.
// Observers must not recursively call the serialized reconstruction backend.
void setTileBoundaryHookForTest(void (*hook)());
#endif

}  // namespace dapple::demosaic
