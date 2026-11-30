#include "src/capi/frame_request_internal.h"

#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <limits>
#include <mutex>
#include <new>
#include <string>
#include <thread>
#include <utility>

#ifndef DAPPLE_QUALITY_FRAME_STANDALONE
#include "src/capi/session.h"

// Fail one allocation on the calling thread, after a fake backend has returned
// its pixels. This exercises the real handoff without a device or timing race.
static thread_local bool failNextAllocation = false;
void* operator new(std::size_t size) {
  if (std::exchange(failNextAllocation, false)) throw std::bad_alloc();
  if (void* memory = std::malloc(size ? size : 1)) return memory;
  throw std::bad_alloc();
}
void operator delete(void* memory) noexcept { std::free(memory); }
void operator delete(void* memory, std::size_t) noexcept { std::free(memory); }
#endif

namespace {

int failures = 0;
#define CHECK(condition) do { if (!(condition)) { \
  std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); ++failures; \
} } while (false)

void submissionExceptions() {
  capi::FrameSubmission submission;
  std::mutex mutex;
  std::condition_variable ready;
  bool done = true, stop = false;
  std::thread::id workerId;
  std::thread worker([&] {
    std::unique_lock lock(mutex);
    workerId = std::this_thread::get_id();
    for (;;) {
      ready.wait(lock, [&] { return stop || (submission.job && !done); });
      if (stop) break;
      lock.unlock();
      submission.execute();
      lock.lock();
      done = true;
      ready.notify_one();
    }
  });
  const auto callerId = std::this_thread::get_id();
  const auto run = [&](const std::function<void()>& job) {
    std::unique_lock lock(mutex);
    submission.error = nullptr;
    submission.job = &job;
    done = false;
    ready.notify_one();
    ready.wait(lock, [&] { return done; });
    submission.job = nullptr;
    submission.rethrow();
  };
  int completed = 0;
  for (int i = 0; i < 32; ++i) {
    bool caught = false;
    try {
      run([&] { CHECK(std::this_thread::get_id() == workerId); throw std::runtime_error("frame failure"); });
    } catch (const std::runtime_error& error) {
      caught = std::string(error.what()) == "frame failure";
      CHECK(std::this_thread::get_id() == callerId);
    }
    CHECK(caught);
    CHECK(!submission.job && !submission.error);
    caught = false;
    try {
      run([] { throw 73; });
    } catch (int value) {
      caught = value == 73;
    }
    CHECK(caught);
    CHECK(!submission.job && !submission.error);
    run([&] { ++completed; });
  }
  CHECK(completed == 32);
  {
    std::lock_guard lock(mutex);
    stop = true;
    ready.notify_one();
  }
  worker.join();
}

int oldRegionEdge(const DappleFrameRequest& rq, int own) {
  const float fraction = std::max(rq.region[2] - rq.region[0], rq.region[3] - rq.region[1]);
  const int need = int(std::ceil(float(std::max(1, rq.region_long_edge)) / std::max(fraction, 1e-3f) * 1.15f));
  return std::min(own, (need + 31) / 32 * 32);
}

void regionDimensions() {
  DappleFrameRequest request{};
  CHECK(!capi::frameRegionRequest(request, 6000).hasRegion);
  CHECK(capi::frameRegionRequest(request, 6000).sourceLongEdge == 6000);
  request.long_edge = 1024;
  CHECK(capi::frameRegionRequest(request, 6000).sourceLongEdge == 1024);
  request.long_edge = std::numeric_limits<int>::max();
  CHECK(capi::frameRegionRequest(request, 6000).sourceLongEdge == 6000);
  std::uint32_t state = 0x12345678;
  const auto random = [&] { state = state * 1664525u + 1013904223u; return state; };
  for (int i = 0; i < 200000; ++i) {
    const int own = 1 + int(random() % 20000u);
    const float x = float(random() % 900u) / 1000.f, y = float(random() % 900u) / 1000.f;
    const float x1 = x + (1.f - x) * float(1u + random() % 1000u) / 1000.f;
    const float y1 = y + (1.f - y) * float(1u + random() % 1000u) / 1000.f;
    request.region[0] = x; request.region[1] = y; request.region[2] = x1; request.region[3] = y1;
    request.region_long_edge = int(random() % 20000u) - 1;
    CHECK(capi::frameRegionRequest(request, own).sourceLongEdge == oldRegionEdge(request, own));
  }
  request.region[0] = request.region[1] = 0.f;
  request.region[2] = request.region[3] = 1.f;
  for (int edge = 1; edge < 4096; ++edge) {
    request.region_long_edge = edge;
    CHECK(capi::frameRegionRequest(request, 10000).sourceLongEdge == oldRegionEdge(request, 10000));
  }
  request.region_long_edge = std::numeric_limits<int>::max();
  bool oversized = false;
  try { (void)capi::frameRegionRequest(request, 6000); }
  catch (const std::invalid_argument&) { oversized = true; }
  CHECK(oversized);
  request.region_long_edge = 10000000;
  request.region[2] = request.region[3] = std::numeric_limits<float>::denorm_min();
  CHECK(capi::frameRegionRequest(request, 6000).sourceLongEdge == 6000);
  CHECK(capi::frameRegionRequest(request, std::numeric_limits<int>::max()).sourceLongEdge == std::numeric_limits<int>::max());
  request.region_long_edge = 1;
  CHECK(capi::frameRegionRequest(request, 6000).sourceLongEdge == oldRegionEdge(request, 6000));
  const float invalid[][4] = {
      {0.f, 0.f, std::numeric_limits<float>::quiet_NaN(), 1.f},
      {0.f, 0.f, 1.f, std::numeric_limits<float>::infinity()},
      {-0.1f, 0.f, 1.f, 1.f}, {0.f, 0.f, 1.1f, 1.f},
      {0.5f, 0.f, 0.5f, 1.f}, {0.8f, 0.f, 0.2f, 1.f},
      {0.f, 0.5f, 1.f, 0.5f}, {0.f, 0.8f, 1.f, 0.2f},
  };
  for (const auto& coordinates : invalid) {
    std::copy_n(coordinates, 4, request.region);
    bool caught = false;
    try { (void)capi::frameRegionRequest(request, 6000); }
    catch (const std::invalid_argument&) { caught = true; }
    CHECK(caught);
  }
}

#ifndef DAPPLE_QUALITY_FRAME_STANDALONE
class HandoffExecutor final : public dapple::engine::IGpuExecutor {
 public:
  enum class Failure { None, InRun, Handoff };
  dapple::hal::Api api() const override {
    if (produced && failure == Failure::Handoff) failNextAllocation = true;
    return dapple::hal::Api::Vulkan;
  }
  const dapple::hal::DeviceCaps& caps() const override { return caps_; }
  dapple::engine::Status run(const dapple::engine::GpuRun& run, dapple::engine::GpuOut& out) override {
    out.w = run.frame.geo.outW;
    out.h = run.frame.geo.outH;
    out.rgba = static_cast<std::uint8_t*>(std::malloc(std::size_t(out.w) * out.h * 4));
    if (!out.rgba) throw std::bad_alloc();
    std::fill_n(out.rgba, std::size_t(out.w) * out.h * 4, std::uint8_t{73});
    produced = true;
    ++runCalls;
    // Real readback publishes rgba before allocating its pass-time statistics.
    if (failure == Failure::InRun) throw std::bad_alloc();
    out.stats.passTimes.emplace_back("handoff", 0.0);
    return dapple::engine::Status::Ok;
  }
  void injectFailure(dapple::engine::GpuFailure, int) override {}
  void release() override {}
  Failure failure = Failure::Handoff;
  bool produced = false;
  int runCalls = 0;
 private:
  dapple::hal::DeviceCaps caps_{};
};

void engineExceptions() {
  using namespace dapple;
  using namespace dapple::engine;
  SourceImage source;
  source.sceneReferred = false;
  source.linear = ImageF(64, 48);
  std::fill(source.linear.data.begin(), source.linear.data.end(), 0.18f);
  const auto registry = CameraRegistry::withBuiltins();
  const auto& camera = registry.resolve("SONY", "ILCE-7M4");
  EditParams params;
  auto point = engine::point::resolve(params, camera, nullptr);
  EngineSession session;
  FrameJob job{params, point, source, nullptr, camera, nullptr};
  job.cpuOnly = true;
  job.request.exact = true;
  job.fastOptions.spatial = SpatialQuality::Off;
  for (int kind = 0; kind < 2; ++kind) {
    FrameResult failed;
    CHECK(session.renderFrame(job, failed));
    CHECK(failed.rgba && failed.w == 64 && failed.h == 48);
    // The public contract requires free(), not clearing the reusable result.
    std::free(failed.rgba);
    job.beforeExec = [kind] { if (kind == 0) throw std::runtime_error("beforeExec"); throw 73; };
    bool caught = false;
    try { (void)session.renderFrame(job, failed); }
    catch (const std::runtime_error& error) { caught = kind == 0 && std::string(error.what()) == "beforeExec"; }
    catch (int value) { caught = kind == 1 && value == 73; }
    CHECK(caught);
    CHECK(failed.rgba == nullptr);
    job.beforeExec = {};
    CHECK(session.renderFrame(job, failed));
    CHECK(failed.rgba && failed.w == 64 && failed.h == 48);
    std::free(failed.rgba);
  }
  EngineSession::ExactOptions options;
  options.spatial = false;
  options.beforeExec = [] { throw std::runtime_error("exact beforeExec"); };
  Image8 output;
  bool caught = false;
  try { (void)session.renderExact(params, point, source, options, output); }
  catch (const std::runtime_error&) { caught = true; }
  CHECK(caught);
  options.beforeExec = {};
  CHECK(session.renderExact(params, point, source, options, output));
  CHECK(output.width == 64 && output.height == 48 && output.data.size() == 64u * 48u * 3u);

  MemorySourceStore store(source);
  HandoffExecutor executor;
  EngineSession gpuSession;
  gpuSession.useGpuExecutor(&executor, true);
  FrameJob gpuJob{params, point, source, nullptr, camera, nullptr};
  gpuJob.store = &store;
  gpuJob.request.bakeSize = 17;
  for (const auto failure : {HandoffExecutor::Failure::InRun, HandoffExecutor::Failure::Handoff}) {
    executor.failure = failure;
    executor.produced = false;
    const int calls = executor.runCalls;
    FrameResult handoff;
    caught = false;
    try { (void)gpuSession.renderFrame(gpuJob, handoff); }
    catch (const std::bad_alloc&) { caught = true; }
    failNextAllocation = false;
    CHECK(caught && executor.produced);
    CHECK(executor.runCalls == calls + 1);
    CHECK(handoff.rgba == nullptr);
    // Keep an unfixed run from leaking a pointer exposed by this assertion.
    std::free(handoff.rgba);
    handoff.rgba = nullptr;
    executor.failure = HandoffExecutor::Failure::None;
    CHECK(gpuSession.renderFrame(gpuJob, handoff));
    CHECK(handoff.rgba && handoff.w == 64 && handoff.h == 48);
    CHECK(executor.runCalls == calls + 2);
    CHECK(!handoff.external);
    if (handoff.rgba) CHECK(handoff.rgba[0] == 73 && handoff.rgba[64u * 48u * 4u - 1] == 73);
    std::free(handoff.rgba);
  }
}

void callerErrorChannel() {
  auto source = std::make_shared<dapple::SourceImage>();
  source->sceneReferred = false;
  source->linear = dapple::ImageF(64, 48);
  std::fill(source->linear.data.begin(), source->linear.data.end(), 0.18f);
  DappleSession session(source);
  const auto registry = dapple::CameraRegistry::withBuiltins();
  session.cameraOwned = registry.resolve("SONY", "ILCE-7M4");
  session.camera = &session.cameraOwned;
  DappleFrameRequest request{};
  request.size = sizeof request;
  request.long_edge = 64;
  request.flags = DAPPLE_FRAME_EXACT | DAPPLE_FRAME_INTERACTIVE;
  auto& trace = dapple::ftrace::S();
  const bool traceWasOn = trace.on.exchange(true);
  dapple::ftrace::clear();
  request.region[2] = std::numeric_limits<float>::quiet_NaN();
  request.region[3] = 1.f;
  DappleImage output{};
  CHECK(dapple_session_render_frame(&session, "{}", nullptr, &request, &output, nullptr) == DAPPLE_ERROR);
  CHECK(std::string(dapple_last_error()).find("finite") != std::string::npos);
  CHECK(!output.rgba && output.width == 0 && output.height == 0);
  request.region[2] = request.region[3] = 1.f;
  request.region_long_edge = std::numeric_limits<int>::max();
  CHECK(dapple_session_render_frame(&session, "{}", nullptr, &request, &output, nullptr) == DAPPLE_ERROR);
  CHECK(std::string(dapple_last_error()).find("output extent") != std::string::npos);
  CHECK(!output.rgba && output.width == 0 && output.height == 0);
  std::fill_n(request.region, 4, 0.f);
  CHECK(dapple_session_render_frame(&session, "{}", nullptr, &request, &output, nullptr) == DAPPLE_OK);
  CHECK(output.rgba && output.width == 64 && output.height == 48);
  dapple_free_image(&output);
  {
    std::lock_guard lock(trace.m);
    CHECK(trace.recs.size() == 3);
    if (trace.recs.size() == 3) {
      CHECK(trace.recs[0].printKind == -1 && trace.recs[1].printKind == -1);
      CHECK(trace.recs[2].w == 64 && trace.recs[2].h == 48);
    }
  }
  trace.on.store(traceWasOn);
}
#endif

}  // namespace

int main(int argc, char** argv) {
  const std::string id = argc > 1 ? argv[1] : "all";
  if (id == "submission" || id == "all") submissionExceptions();
  if (id == "region" || id == "all") regionDimensions();
#ifndef DAPPLE_QUALITY_FRAME_STANDALONE
  if (id == "engine" || id == "all") engineExceptions();
  if (id == "caller" || id == "all") callerErrorChannel();
  if (id != "submission" && id != "region" && id != "engine" && id != "caller" && id != "all") return 2;
#else
  if (id != "submission" && id != "region" && id != "all") return 2;
#endif
  std::printf("quality_frame %s: %s\n", id.c_str(), failures ? "FAIL" : "PASS");
  return failures ? 1 : 0;
}
