// Uses the actual registered reconstruction backend and normal render Context.
// A model/driver key is not sufficient: compare actual HAL object identities.
#include <cmath>
#include <cstdio>
#include <string>
#include <vector>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <thread>
#include "dapple/camera.h"
#include "engine/exec/engine_session.h"
#include "engine/nodes/point/point.h"
#include "engine/exec/gpu_executor.h"
#include "engine/exec/gpu_runtime.h"
#include "engine/nodes/demosaic/demosaic_backend.h"
#include "engine/nodes/demosaic/demosaic.h"

namespace {
int checks = 0, failures = 0;
void check(bool ok, const char* what) {
  ++checks;
  if (!ok) { ++failures; std::fprintf(stderr, "FAIL %s\n", what); }
}
const void* deviceOf(const std::shared_ptr<dapple::engine::gpu::Context>& context) {
  namespace gpu = dapple::engine::gpu;
  gpu::DeviceTurn turn(context->gate(), gpu::DeviceGate::Prio::Background, "identity test");
  return &context->core().dev();
}
}

namespace {
namespace gpu = dapple::engine::gpu;
namespace dm = dapple::demosaic;
using Context = std::shared_ptr<gpu::Context>;

struct Sensor {
  std::vector<std::uint16_t> raw;
  float black = 512;
  dm::Desc desc;
  Sensor(int w, int h, dm::Cfa cfa) : raw(std::size_t(w) * h) {
    desc.cfa = cfa; desc.period = cfa == dm::Cfa::Bayer ? 2 : 6;
    desc.width = w; desc.height = h; desc.data = raw.data(); desc.black = &black;
    desc.invSpan = 1.f / (16383.f - black);
    const char* xt[6] = {"GBGGRG", "RGRBGB", "GBGGRG", "GRGGBG", "BGBRGR", "GRGGBG"};
    for (int y = 0; y < desc.period; ++y) for (int x = 0; x < desc.period; ++x) {
      const int color = cfa == dm::Cfa::Bayer ? ((x == 0 && y == 0) ? 0 : (x == 1 && y == 1) ? 2 : 1)
                                             : xt[y][x] == 'R' ? 0 : xt[y][x] == 'G' ? 1 : 2;
      desc.cfa3[y * desc.period + x] = desc.cfa4[y * desc.period + x] = std::uint8_t(color);
    }
    for (int y = 0; y < h; ++y) for (int x = 0; x < w; ++x)
      raw[std::size_t(y) * w + x] = std::uint16_t(4000 + (x * 19 + y * 11) % 3000);
  }
};

struct InteractiveFrame {
  dapple::SourceImage source;
  dapple::CameraRegistry cameras = dapple::CameraRegistry::withBuiltins();
  dapple::EditParams params;
  std::unique_ptr<dapple::engine::MemorySourceStore> store;
  std::unique_ptr<dapple::engine::IGpuExecutor> executor;
  dapple::engine::EngineSession session;
  explicit InteractiveFrame(const Context& context) {
    source.linear = dapple::ImageF(96, 72);
    std::fill(source.linear.data.begin(), source.linear.data.end(), .25f);
    store = std::make_unique<dapple::engine::MemorySourceStore>(source);
    executor = context->createExecutor();
    session.useGpuExecutor(executor.get(), true);
  }
  bool render() {
    params.exposure += .01f;
    const auto& camera = cameras.resolve("", "");
    auto point = dapple::engine::point::resolve(params, camera, nullptr);
    dapple::engine::FrameJob job{params, point, source, nullptr, camera, nullptr, {}, {}, {}};
    job.request.bakeSize = 33; job.request.interactive = true;
    job.fastOptions.spatial = dapple::SpatialQuality::Interactive;
    job.store = store.get();
    job.source = dapple::engine::frameSourceSpec(*store, job.source.workingWidth, job.source.workingHeight,
                                         job.source.region, job.hostWorking != nullptr, job.source.analysisEdge);
    dapple::engine::FrameResult result;
    const bool ok = session.renderFrame(job, result) && result.rgba && result.executor != "cpu";
    std::printf("INTERACTIVE executor=%s size=%dx%d error=%s\n", result.executor.c_str(), result.w, result.h, result.error.c_str());
    std::free(result.rgba);
    return ok;
  }
};

template<class Predicate> bool boundedWait(Predicate predicate) {
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(15);
  while (!predicate()) {
    if (std::chrono::steady_clock::now() >= deadline) return false;
    std::this_thread::yield();
  }
  return true;
}

void testPriority(const Context& context, dm::GpuBackend& backend) {
  std::string why;
  Sensor sensor(1152, 1152, dm::Cfa::Bayer);  // nine Android tiles, not a one-tile completion race
  std::vector<float> output(sensor.raw.size() * 3, -1);
  check(backend.available(why), "priority test backend warm");
  InteractiveFrame frame(context);
  check(frame.render(), "interactive render warmed through actual EngineSession GPU path");
  std::atomic<int> sequence{0}; int reconstructionOrder = 0, interactiveOrder = 0;
  bool reconstructionOk = false, interactiveOk = false;
  std::atomic<bool> reconstructionStarted{false};
  auto blocker = std::make_unique<gpu::DeviceTurn>(context->gate(), gpu::DeviceGate::Prio::Background, "test occupied device");
  std::thread background([&] {
    reconstructionStarted = true;
    reconstructionOk = backend.run(sensor.desc, {0, 0, 1152, 1152}, output.data(), 1152 * 3, why);
    reconstructionOrder = ++sequence;
  });
  check(boundedWait([&] { return reconstructionStarted.load(); }), "background reconstruction started");
  std::thread interactive([&] { interactiveOk = frame.render(); interactiveOrder = ++sequence; });
  const bool waiting = boundedWait([&] { return context->gate().interactiveWaiting(); });
  blocker.reset();  // always release, even if the bounded observation failed
  interactive.join(); background.join();
  check(waiting, "actual EngineSession interactive frame queued on the shared gate");
  check(interactiveOk && reconstructionOk, "render and multi-tile reconstruction both complete");
  check(interactiveOrder < reconstructionOrder, "interactive frame finishes before the whole reconstruction");
  check(std::all_of(output.begin(), output.end(), [](float v) { return std::isfinite(v) && v >= 0; }), "concurrent reconstruction pixels valid");
  std::printf("PRIORITY interactive=%d reconstruction=%d queued=%d error=%s\n", interactiveOrder, reconstructionOrder, int(waiting), why.c_str());
}

void testRuntimePixels(const Context& context, dm::GpuBackend& backend) {
  std::string why;
  for (auto cfa : {dm::Cfa::Bayer, dm::Cfa::XTrans}) {
    Sensor sensor(198, 186, cfa);
    for (bool half : {false, true, false}) {
      if (half && cfa != dm::Cfa::XTrans) continue;
      sensor.desc.half = half;
      const int w = half ? 99 : 198, h = half ? 93 : 186;
      std::vector<float> actual(std::size_t(w) * h * 3), reference(actual.size());
      dm::demosaic(sensor.desc, {0, 0, w, h}, reference.data(), w * 3);
      check(backend.run(sensor.desc, {0, 0, w, h}, actual.data(), w * 3, why), "runtime full/half reconstruction succeeds");
      double maximum = 0;
      for (std::size_t i = 0; i < actual.size(); ++i) maximum = std::max(maximum, std::abs(double(actual[i]) - reference[i]));
      check(maximum < 2e-3, "runtime FP16 output preserves existing half GPU max-error budget");
      const dm::Rect roi{13, 17, w - 11, h - 9};
      std::vector<float> region(std::size_t(roi.w()) * roi.h() * 3);
      check(backend.run(sensor.desc, roi, region.data(), roi.w() * 3, why), "runtime region reconstruction succeeds");
      bool same = true;
      for (int y = 0; y < roi.h(); ++y)
        same &= std::memcmp(region.data() + std::size_t(y) * roi.w() * 3,
                            actual.data() + (std::size_t(y + roi.y0) * w + roi.x0) * 3, std::size_t(roi.w()) * 3 * sizeof(float)) == 0;
      check(same, "runtime region pixels exactly match the full result");
      std::printf("RUNTIME_PIXELS cfa=%d half=%d maxAbs=%.17g regionSame=%d\n", int(cfa), int(half), maximum, int(same));
    }
  }
  const auto epoch = context->epoch(); const auto* device = deviceOf(context);
  gpu::setRuntimeEnabled(0);
  check(!backend.available(why), "runtime off disables an already warm reconstruction backend");
  backend.trim();
  check(backend.deviceIdentityForTest() == nullptr, "runtime-off trim clears only node state");
  gpu::setRuntimeEnabled(1);
  check(backend.available(why), "runtime can re-enable reconstruction after trim");
  check(context->epoch() == epoch && deviceOf(context) == device, "off/trim/on preserves shared render device and epoch");
}

struct Boundary {
  std::mutex mutex; std::condition_variable cv;
  int hits = 0; bool released = false, timedOut = false;
};
std::atomic<Boundary*> observedBoundary{nullptr};
void tileObserver() {
  auto* boundary = observedBoundary.load();
  if (!boundary) return;
  std::unique_lock<std::mutex> lock(boundary->mutex);
  if (++boundary->hits != 1) return;
  boundary->cv.notify_all();
  if (!boundary->cv.wait_for(lock, std::chrono::seconds(30), [&] { return boundary->released; })) boundary->timedOut = true;
}

void testEpoch(const Context& context, dm::GpuBackend& backend) {
  Sensor sensor(1152, 1152, dm::Cfa::Bayer);
  std::vector<float> output(sensor.raw.size() * 3, -1);
  std::string why; check(backend.available(why), "epoch test backend ready");
  const auto epoch = context->epoch();
  Boundary boundary;
  observedBoundary = &boundary; dm::setTileBoundaryHookForTest(tileObserver);
  bool reconstructed = false, reached = false, rebuilt = false;
  std::string rebuildError;
  std::thread reconstruction([&] { reconstructed = backend.run(sensor.desc, {0, 0, 1152, 1152}, output.data(), 1152 * 3, why); });
  std::thread rebuilder([&] {
    {
      std::unique_lock<std::mutex> lock(boundary.mutex);
      reached = boundary.cv.wait_for(lock, std::chrono::seconds(15), [&] { return boundary.hits > 0; });
    }
    // This is another thread, never recursive backend access or a nested turn.
    if (reached) rebuilt = context->rebuild(rebuildError);
    {
      std::lock_guard<std::mutex> lock(boundary.mutex); boundary.released = true;
    }
    boundary.cv.notify_all();
  });
  rebuilder.join(); reconstruction.join();
  dm::setTileBoundaryHookForTest(nullptr); observedBoundary = nullptr;
  check(reached && !boundary.timedOut, "submitted first tile reaches an unheld-turn observer");
  check(rebuilt && context->epoch() > epoch, "another thread rebuilds shared Context between tiles");
  check(!reconstructed && why.find("generation changed") != std::string::npos, "old-generation reconstruction is rejected");
  check(boundary.hits == 1, "no second old-generation tile was submitted");
  check(backend.deviceIdentityForTest() == nullptr, "old-owner node cleaned after readback readers joined");
  Sensor retry(96, 96, dm::Cfa::Bayer); std::vector<float> retried(96 * 96 * 3);
  std::string retryError;
  check(backend.available(retryError) && backend.run(retry.desc, {0, 0, 96, 96}, retried.data(), 96 * 3, retryError), "new-generation retry succeeds");
  check(backend.deviceIdentityForTest() == deviceOf(context), "retry uses current render HAL instance");
  std::printf("EPOCH old=%llu new=%llu hits=%d rejected=%d rebuild=%d error=%s rebuildError=%s retryError=%s\n",
              static_cast<unsigned long long>(epoch), static_cast<unsigned long long>(context->epoch()), boundary.hits,
              int(!reconstructed), int(rebuilt), why.c_str(), rebuildError.c_str(), retryError.c_str());
}
}

int main(int argc, char** argv) {
  namespace gpu = dapple::engine::gpu;
  namespace dm = dapple::demosaic;
  gpu::installProvider();
  gpu::setRuntimeEnabled(0);
  dm::installGpuBackend();
  auto* backend = dm::gpuBackend();
  check(backend != nullptr, "runtime backend registered");
  if (!backend) return 1;
  std::string why;
  check(backend->deviceIdentityForTest() == nullptr, "diagnostic lookup does not initialize a device");
  check(!backend->available(why), "runtime-off reconstruction unavailable");
  check(backend->deviceIdentityForTest() == nullptr, "runtime-off creates no reconstruction device");
  check(!gpu::sharedContext(&why), "runtime-off creates no render Context");

  gpu::setRuntimeEnabled(1);
  auto context = gpu::sharedContext(&why);
  if (!context) {
    std::fprintf(stderr, "GPU unavailable: %s; runtime-off checks=%d failures=%d\n", why.c_str(), checks, failures);
    return failures ? 1 : 77;
  }
  const auto epoch = context->epoch();
  const void* device = deviceOf(context);
  check(backend->available(why), "registered reconstruction backend available");
  constexpr int size = 96;
  const float black = 512;
  std::vector<std::uint16_t> raw(size * size);
  for (int y = 0; y < size; ++y)
    for (int x = 0; x < size; ++x) raw[y * size + x] = std::uint16_t(4000 + x * 19 + y * 11);
  const char* xt[6] = {"GBGGRG", "RGRBGB", "GBGGRG", "GRGGBG", "BGBRGR", "GRGGBG"};
  for (auto cfa : {dm::Cfa::Bayer, dm::Cfa::XTrans}) {
    dm::Desc desc;
    desc.cfa = cfa;
    desc.period = cfa == dm::Cfa::Bayer ? 2 : 6;
    desc.width = desc.height = size;
    desc.data = raw.data();
    desc.black = &black;
    desc.invSpan = 1.f / (16383.f - black);
    for (int y = 0; y < desc.period; ++y)
      for (int x = 0; x < desc.period; ++x) {
        const int color = cfa == dm::Cfa::Bayer ? ((x == 0 && y == 0) ? 0 : (x == 1 && y == 1) ? 2 : 1)
                                               : xt[y][x] == 'R' ? 0 : xt[y][x] == 'G' ? 1 : 2;
        desc.cfa3[y * desc.period + x] = desc.cfa4[y * desc.period + x] = std::uint8_t(color);
      }
    std::vector<float> output(size * size * 3, -1);
    why.clear();
    const bool ok = backend->run(desc, {0, 0, size, size}, output.data(), size * 3, why);
    std::printf("CFA=%s renderDevice=%p backendDevice=%p epoch=%llu success=%d error=%s\n",
                cfa == dm::Cfa::Bayer ? "Bayer" : "XTrans", device, backend->deviceIdentityForTest(),
                static_cast<unsigned long long>(context->epoch()), int(ok), why.c_str());
    check(ok, "actual reconstruction completes");
    check(backend->deviceIdentityForTest() == device, "reconstruction uses the actual render HAL device instance");
    bool finite = true;
    for (float value : output) finite &= std::isfinite(value) && value >= 0;
    check(finite, "reconstruction produces finite nonnegative pixels");
  }
  backend->trim();
  check(backend->deviceIdentityForTest() == nullptr, "trim releases reconstruction-owned resources");
  auto after = gpu::sharedContext(&why);
  check(after.get() == context.get(), "trim preserves the shared render Context");
  check(after && after->epoch() == epoch, "trim preserves the render generation");
  check(after && deviceOf(after) == device, "trim preserves the actual shared render HAL device");
  if (argc > 1 && std::strcmp(argv[1], "--lifecycle") == 0) {
    testPriority(context, *backend);
    testRuntimePixels(context, *backend);
    testEpoch(context, *backend);
    backend->trim();
  }
  after.reset();
  context.reset();
  gpu::setRuntimeEnabled(0);
  std::printf("%d checks, %d failures\n", checks, failures);
  return failures ? 1 : 0;
}
