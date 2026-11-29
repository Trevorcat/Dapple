// GPU engine tests (ctest "engine.gpu_*"): HAL + scheduler + the O(1) box filter + submission splitting + engine selection.
//   dapple_gpu_engine_tests [hal] [box] [sched] [select] [external] [probe] [concurrency] [bench-box]
// Exit code 77 = no Vulkan device. Env: DAPPLE_GPU_SOFTWARE=1 accepts SwiftShader.
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

#include "dapple/camera.h"
#include "dapple/edit_params.h"
#include "engine/nodes/point/point.h"
#include "engine/exec/engine_session.h"
#include "engine/exec/gpu_executor.h"
#include "engine/exec/gpu_runtime.h"
#include "engine/hal/select.h"
#include "gpu_rig.h"
#include "engine/nodes/gpu_common.h"
#include "engine/nodes/gpu_nodes.h"
#include "parity.h"

#include "../../test_tmp.h"  // every platform (the Android build of this binary failed without it)
#if defined(_WIN32)
#include <stdlib.h>
static void setEnv(const char* k, const char* v) { _putenv_s(k, v); }
static void unsetEnv(const char* k) { _putenv((std::string(k) + "=").c_str()); }
#else
static void setEnv(const char* k, const char* v) { setenv(k, v, 1); }
static void unsetEnv(const char* k) { unsetenv(k); }
#endif

using namespace dapple;
namespace eg = dapple::engine::gpu;

namespace {
int g_fail = 0;
#define CHECK(cond, ...)                                           \
  do {                                                             \
    if (!(cond)) {                                                 \
      std::printf("  FAIL %s:%d: %s  ", __FILE__, __LINE__, #cond); \
      std::printf(__VA_ARGS__);                                    \
      std::printf("\n");                                           \
      ++g_fail;                                                    \
    }                                                              \
  } while (0)

float h16(float x) {  // round to the nearest fp16 value (RNE), as common.glsl h16()
  std::uint32_t u;
  std::memcpy(&u, &x, 4);
  u += 0xFFFu + ((u >> 13) & 1u);
  u &= ~0x1FFFu;
  std::memcpy(&x, &u, 4);
  return x;
}

std::unique_ptr<eg::Core> makeCore(const hal::DeviceOptions& o0, std::string& err) {
  hal::DeviceOptions o = o0;
  if (const char* v = std::getenv("DAPPLE_GPU_SOFTWARE")) o.allowSoftware = v[0] == '1';
  hal::Selection sel = hal::selectDevice(o);  // Vulkan -> GLES 3.1, or DAPPLE_GPU_API=vk|gles
  if (!sel.device) {
    for (const hal::Attempt& a : sel.attempts) err += (err.empty() ? "" : "; ") + a.detail;
    if (err.empty()) err = "no device";
    return nullptr;
  }
  return eg::Core::adopt(std::move(sel.device), err);
}

std::vector<float> randomRgb(int w, int h, unsigned seed) {
  std::vector<float> v(std::size_t(w) * h * 3);
  unsigned s = seed;
  for (std::size_t i = 0; i < v.size(); ++i) {
    s = s * 1664525u + 1013904223u;
    const float n = float((s >> 8) & 0xFFFF) / 65535.f;
    const std::size_t px = i / 3;
    const float smooth = 0.5f + 0.4f * std::sin(float(px % std::size_t(w)) * 0.013f + float(i % 3)) * std::cos(float(px / std::size_t(w)) * 0.021f);
    v[i] = std::clamp(0.7f * smooth + 0.3f * n, 0.f, 1.f);
  }
  return v;
}

// H then V box of the luma of the fp16-rounded input, replicated edges, double precision.
std::vector<double> cpuBox2D(const std::vector<float>& rgb, int w, int h, int R) {
  std::vector<double> y(std::size_t(w) * h), t(y.size());
  for (std::size_t i = 0; i < y.size(); ++i)
    y[i] = double(h16(rgb[3 * i])) * 0.2126729 + double(h16(rgb[3 * i + 1])) * 0.7151522 + double(h16(rgb[3 * i + 2])) * 0.0721750;
  for (int j = 0; j < h; ++j)
    for (int i = 0; i < w; ++i) {
      double s = 0;
      for (int k = -R; k <= R; ++k) s += y[std::size_t(j) * w + std::clamp(i + k, 0, w - 1)];
      t[std::size_t(j) * w + i] = s / (2 * R + 1);
    }
  for (int j = 0; j < h; ++j)
    for (int i = 0; i < w; ++i) {
      double s = 0;
      for (int k = -R; k <= R; ++k) s += t[std::size_t(std::clamp(j + k, 0, h - 1)) * w + i];
      y[std::size_t(j) * w + i] = s / (2 * R + 1);
    }
  return y;
}

struct BoxRun {
  std::vector<float> out;
  double gpuMsH = 0, gpuMsV = 0;
  hal::SubmitStats st;
  bool ok = false;
};

// luma -> box H -> box V on the GPU through GpuRecorder::sep (kinds 0 and 3), with the given scan threshold.
BoxRun gpuBox2D(eg::Core& core, const std::vector<float>& rgb, int w, int h, int R, int scanMin, bool readOut = true) {
  BoxRun r;
  hal::Device& dev = core.dev();
  hal::ImageH in;
  std::string err;
  if (dev.createImage({hal::Format::RGBA16F, std::uint32_t(w), std::uint32_t(h), 1}, &in) != hal::Status::Ok) return r;
  if (!core.uploadRgbF32(rgb.data(), std::size_t(w) * 3, w, h, in, 0, 0, err)) {
    std::printf("  upload failed: %s\n", err.c_str());
    dev.destroy(in);
    return r;
  }
  auto cl = dev.begin();
  eg::GpuGraph g(dev, core.pool());
  eg::GpuRecorder rec(dev, g, err);
  rec.weights = core.slot(cl->slot()).weights;
  rec.boxScanMin = scanMin;
  rec.W = w;
  rec.H_ = h;
  const eg::H hin = g.external(in);
  const eg::H t = rec.sep(0, hin, w, h, 0, 0, {R, 0, 0, 0}, eg::kR32);
  const eg::H o = t < 0 ? -1 : rec.sep(3, t, w, h, 1, 0, {R, 0, 0, 0}, eg::kR32);
  if (o < 0) {
    std::printf("  record failed: %s\n", err.c_str());
    dev.destroy(in);
    return r;
  }
  if (readOut) {
    core.ensureReadback(cl->slot(), std::size_t(w) * h * 4, err);
    g.copyImageToBuffer(o, core.slot(cl->slot()).readback, 0, 0, std::uint32_t(w), std::uint32_t(h));
  }
  hal::FenceH f;
  if (eg::runGraph(dev, g, *cl, &f, err) != hal::Status::Ok || dev.wait(f, 60ull * 1000 * 1000 * 1000) != hal::Status::Ok) {
    std::printf("  submit failed: %s\n", err.c_str());
    dev.destroy(in);
    return r;
  }
  r.st = dev.stats(f);
  int seen = 0;
  for (const auto& p : dev.passTimes(f))
    if (p.name == "boxscan" || p.name == "box") (seen++ == 0 ? r.gpuMsH : r.gpuMsV) += p.ms;
  if (readOut) {
    r.out.resize(std::size_t(w) * h);
    std::memcpy(r.out.data(), core.slot(cl->slot()).readback.mapped, r.out.size() * 4);
  }
  dev.waitIdle();
  dev.destroy(in);
  r.ok = true;
  return r;
}

// ---------------------------------------------------------------------------------------------------- tests ---
int testHal() {
  std::printf("== HAL: device, buffers, images, convert + readback ==\n");
  std::string err;
  auto core = makeCore({}, err);
  if (!core) {
    std::printf("  no device: %s\n", err.c_str());
    return 77;
  }
  hal::Device& dev = core->dev();
  const auto& c = dev.caps();
  std::printf("  %s  api %d  key %s  unified %d  timestamps %d\n", c.name.c_str(), int(c.api), c.key().c_str(), int(c.unifiedMemory), int(c.timestamps));
  for (hal::Format f : {hal::Format::RGBA16F, hal::Format::RGBA32F, hal::Format::R32F, hal::Format::RGBA8})
    CHECK(c.format[int(f)].sampled && c.format[int(f)].storageWrite, "format %d caps", int(f));
  CHECK(c.maxImage2D >= 4096 && c.maxSharedBytes >= 16384, "limits");
  // fp16 roundtrip: float RGB -> RGBA16F (convert pass) -> readback; the stored value is h16(x)
  const int w = 37, h = 19;
  const std::vector<float> rgb = randomRgb(w, h, 7);
  hal::ImageH im16;
  CHECK(dev.createImage({hal::Format::RGBA16F, w, h, 1}, &im16) == hal::Status::Ok, "image16");
  CHECK(core->uploadRgbF32(rgb.data(), std::size_t(w) * 3, w, h, im16, 0, 0, err), "upload: %s", err.c_str());
  // unknown shader / bad signature are reported, not crashed
  hal::PipelineH p;
  CHECK(dev.createPipeline({"no_such_shader", {}, ""}, &p) == hal::Status::Unsupported, "unknown shader");
  CHECK(dev.createPipeline({"down", {}, "II"}, &p) == hal::Status::InvalidArgument, "bad signature");
  CHECK(dev.createPipeline({"down", {{0, 0}}, "SI"}, &p) == hal::Status::Ok && p.bindings && std::strcmp(p.bindings, "SI") == 0, "pipeline");
  {
    auto cl = dev.begin();
    CHECK(core->ensureReadback(cl->slot(), std::size_t(w) * h * 8, err), "readback");
    eg::GpuGraph g(dev, core->pool());
    g.copyImageToBuffer(g.external(im16), core->slot(cl->slot()).readback, 0, 0, w, h);
    hal::FenceH f;
    CHECK(eg::runGraph(dev, g, *cl, &f, err) == hal::Status::Ok, "%s", err.c_str());
    CHECK(dev.wait(f, 30ull * 1000 * 1000 * 1000) == hal::Status::Ok, "wait");
    const auto* hp = static_cast<const std::uint16_t*>(core->slot(cl->slot()).readback.mapped);
    auto half2f = [](std::uint16_t hv) {
      const std::uint32_t s = (hv >> 15) & 1, e = (hv >> 10) & 31, m = hv & 1023;
      float v = e == 0 ? std::ldexp(float(m), -24) : std::ldexp(float(m | 1024), int(e) - 25);
      return s ? -v : v;
    };
    double worst = 0;
    for (int i = 0; i < w * h; ++i)
      for (int k = 0; k < 3; ++k) worst = std::max(worst, double(std::fabs(half2f(hp[4 * i + k]) - h16(rgb[3 * i + k]))));
    std::printf("  fp16 roundtrip max |gpu - h16(x)| = %.3g\n", worst);
    CHECK(worst == 0.0, "the GPU store must equal the explicit round-to-nearest-even");
  }
  dev.destroy(im16);
  // GpuImpl table: every main node has an implementation, the shaders it names exist
  using engine::NodeType;
  for (NodeType t : {NodeType::Geometry, NodeType::Gain, NodeType::ToneColour, NodeType::Vignette, NodeType::NRLuma, NodeType::NRChroma, NodeType::Dehaze,
                     NodeType::Detail, NodeType::Resize, NodeType::Grain, NodeType::Pack8}) {
    const auto* impl = eg::gpuImplFor(t);
    CHECK(impl != nullptr, "node %d has no GpuImpl", int(t));
  }
  int built = 0;
  for (const char* n : eg::allShaderNames()) {
    hal::PipelineH q;
    const hal::Status s = dev.createPipeline({n, {}, ""}, &q);
    CHECK(s == hal::Status::Ok, "pipeline %s: %s", n, dev.lastError().c_str());
    built += s == hal::Status::Ok;
  }
  std::printf("  %d shader pipelines built, %zu in the GpuImpl table\n", built, eg::allShaderNames().size());
  return 0;
}

int testBox() {
  std::printf("== box filter: running-sum scan vs direct sum vs double precision CPU reference ==\n");
  std::string err;
  auto core = makeCore({}, err);
  if (!core) return 77;
  std::printf("  %-10s %-3s  %-26s %-26s %s\n", "size", "R", "scan max / mean abs err", "direct max / mean abs err", "scan-vs-direct max");
  for (auto [w, h] : {std::pair{1531, 517}, std::pair{700, 1300}, std::pair{97, 61}})
    for (int R : {1, 5, 12, 30, 64}) {
      const auto rgb = randomRgb(w, h, unsigned(w * 31 + R));
      const auto ref = cpuBox2D(rgb, w, h, R);
      const BoxRun scan = gpuBox2D(*core, rgb, w, h, R, 1), direct = gpuBox2D(*core, rgb, w, h, R, 0);
      CHECK(scan.ok && direct.ok, "run");
      if (!scan.ok || !direct.ok) continue;
      auto stat = [&](const std::vector<float>& o, double& mx, double& mean) {
        mx = mean = 0;
        for (std::size_t i = 0; i < ref.size(); ++i) {
          const double e = std::fabs(double(o[i]) - ref[i]);
          mx = std::max(mx, e);
          mean += e;
        }
        mean /= double(ref.size());
      };
      double sm, sa, dm, da, sd = 0;
      stat(scan.out, sm, sa);
      stat(direct.out, dm, da);
      for (std::size_t i = 0; i < ref.size(); ++i) sd = std::max(sd, double(std::fabs(scan.out[i] - direct.out[i])));
      std::printf("  %4dx%-4d %3d      %9.3g / %-9.3g       %9.3g / %-9.3g     %.3g\n", w, h, R, sm, sa, dm, da, sd);
      // two passes of quantisation (7.6e-6 each, averaged) on top of the fp32 error of the direct path
      CHECK(sm <= 3e-5, "scan max error %.3g", sm);
      CHECK(dm <= 2e-6, "direct max error %.3g", dm);
    }
  // tile invariance: a window of the picture processed alone (halo included) equals the same pixels of the whole picture,
  // bit for bit, because integer sums do not depend on where a segment starts.
  {
    const int w = 1531, h = 517, R = 40;
    const auto rgb = randomRgb(w, h, 99);
    const BoxRun whole = gpuBox2D(*core, rgb, w, h, R, 1);
    const int x0 = 301, y0 = 77, tw = 600, th = 300, halo = 2 * R + 8;
    const int ax = std::max(0, x0 - halo), ay = std::max(0, y0 - halo), bx = std::min(w, x0 + tw + halo), by = std::min(h, y0 + th + halo);
    std::vector<float> sub(std::size_t(bx - ax) * (by - ay) * 3);
    for (int y = ay; y < by; ++y)
      std::memcpy(&sub[std::size_t(y - ay) * (bx - ax) * 3], &rgb[(std::size_t(y) * w + ax) * 3], std::size_t(bx - ax) * 12);
    const BoxRun part = gpuBox2D(*core, sub, bx - ax, by - ay, R, 1);
    long diff = 0;
    for (int y = y0; y < y0 + th; ++y)
      for (int x = x0; x < x0 + tw; ++x)
        if (part.out[std::size_t(y - ay) * (bx - ax) + (x - ax)] != whole.out[std::size_t(y) * w + x]) ++diff;
    std::printf("  tile invariance (window with halo vs whole picture): %ld differing pixels of %d\n", diff, tw * th);
    CHECK(diff == 0, "scan box is not tile invariant");
  }
  return 0;
}

int testSched() {
  std::printf("== scheduler: layering, barrier count, steady state, submission splitting ==\n");
  std::string err;
  auto record = [&](eg::Core& core, int R, std::vector<float>* out, hal::SubmitStats* st, std::size_t* pooled) {
    hal::Device& dev = core.dev();
    const int w = 640, h = 480;
    const auto rgb = randomRgb(w, h, 5);
    hal::ImageH in;
    dev.createImage({hal::Format::RGBA16F, w, h, 1}, &in);
    core.uploadRgbF32(rgb.data(), std::size_t(w) * 3, w, h, in, 0, 0, err);
    auto cl = dev.begin();
    eg::GpuGraph g(dev, core.pool());
    eg::GpuRecorder rec(dev, g, err);
    rec.weights = core.slot(cl->slot()).weights;
    rec.boxScanMin = 0;  // direct sums: two passes per chain, deterministic count
    rec.W = w;
    rec.H_ = h;
    const eg::H hin = g.external(in);
    // two independent chains (H box, V box) of the same input at two radii: 2 levels, 1 barrier between them
    const eg::H a1 = rec.sep(0, hin, w, h, 0, 0, {R, 0, 0, 0}, eg::kR32), a2 = rec.sep(3, a1, w, h, 1, 0, {R, 0, 0, 0}, eg::kR32);
    const eg::H b1 = rec.sep(0, hin, w, h, 0, 0, {R + 3, 0, 0, 0}, eg::kR32), b2 = rec.sep(3, b1, w, h, 1, 0, {R + 3, 0, 0, 0}, eg::kR32);
    (void)b2;
    core.ensureReadback(cl->slot(), std::size_t(w) * h * 8, err);
    g.copyImageToBuffer(a2, core.slot(cl->slot()).readback, 0, 0, w, h);
    hal::FenceH f;
    const hal::Status s = eg::runGraph(dev, g, *cl, &f, err);
    CHECK(s == hal::Status::Ok, "%s", err.c_str());
    CHECK(dev.wait(f, 30ull * 1000 * 1000 * 1000) == hal::Status::Ok, "wait");
    *st = dev.stats(f);
    out->resize(std::size_t(w) * h);
    std::memcpy(out->data(), core.slot(cl->slot()).readback.mapped, out->size() * 4);
    *pooled = core.pool().pooledBytes();
    dev.waitIdle();
    dev.destroy(in);
  };
  std::vector<float> ref, split, o3;
  hal::SubmitStats st1, st2, st3;
  std::size_t pooled1 = 0, pooled2 = 0, pooled3 = 0;
  {
    auto core = makeCore({}, err);
    if (!core) return 77;
    record(*core, 20, &ref, &st1, &pooled1);
    record(*core, 20, &o3, &st3, &pooled3);
    std::printf("  4 box passes + readback: %d passes, %d barriers, %d submissions\n", st1.passes, st1.barriers, st1.parts);
    CHECK(st1.passes == 5, "passes %d", st1.passes);
    // initial + one between the two levels + the host-visibility barrier of the readback
    CHECK(st1.barriers <= 3, "barriers %d (layering should need initial + 1 per level boundary + host)", st1.barriers);
    CHECK(pooled1 == pooled3 && pooled1 > 0, "pool grew in steady state: %zu -> %zu", pooled1, pooled3);
    CHECK(ref == o3, "second run differs");
  }
  {
    setEnv("DAPPLE_GPU_SPLIT_GROUPS", "1");  // every pass becomes its own submission
    auto core = makeCore({}, err);
    unsetEnv("DAPPLE_GPU_SPLIT_GROUPS");
    if (!core) return 77;
    record(*core, 20, &split, &st2, &pooled2);
    std::printf("  with splitting: %d submissions for %d passes, results identical: %s\n", st2.parts, st2.passes, split == ref ? "yes" : "NO");
    CHECK(st2.parts >= 4, "expected the frame to be cut into several submissions, got %d", st2.parts);
    CHECK(split == ref, "split submission changed the result");
  }
  return 0;
}

// Selection policy of EngineSession (docs 5.9) with injected failures, including a real device rebuild. Runs last: it ends in
// the sticky-CPU state of the process.
int testSelect() {
  std::printf("== engine selection: unsupported / transient (retry once) / device lost (rebuild once) / second loss (next backend, then CPU) ==\n");
  eg::installProvider();
  eg::setRuntimeEnabled(1);
  std::string why;
  if (!eg::sharedContext(&why)) {
    std::printf("  no GPU backend: %s\n", why.c_str());
    return 77;
  }
  const SourceImage src = gpu::makeTestImage(320, 240);
  const auto cams = CameraRegistry::withBuiltins();
  EditParams p;
  p.exposure = 0.3f;
  p.nrLuma = 20;
  engine::point::Params r = engine::point::resolve(p, cams.resolve("", ""), nullptr);
  FastOptions fo;
  fo.spatial = SpatialQuality::Full;
  engine::MemorySourceStore store(src);
  engine::EngineSession es;
  std::string exec;
  bool sinkFrame=false;int sinkCalls=0;
  auto call = [&]() -> bool {
    engine::FrameJob job{p, r, src, nullptr, cams.resolve("", ""), nullptr, {}, {}, {}};
    job.request.bakeSize = 33;
    job.fastOptions = fo;
    job.store = &store;
    job.source = engine::frameSourceSpec(store, job.source.workingWidth, job.source.workingHeight,
                                         job.source.region, job.hostWorking != nullptr, job.source.analysisEdge);
    if(sinkFrame)job.outputTarget.sink=[&](int,int,int,int,const std::uint8_t*,std::size_t){++sinkCalls;return true;};
    engine::FrameResult res;
    const bool ok = es.renderFrame(job, res);
    exec = res.executor;
    std::free(res.rgba);
    return ok;
  };
  auto json = [] { return eg::statusJson(); };
  CHECK(call() && exec != "cpu" && !exec.empty(), "first frame on the GPU (ran on '%s')", exec.c_str());
  std::printf("  first frame: %s\n", exec.c_str());
  auto expectCpu = [&](engine::GpuFailure f, int count, const char* what) {
    es.injectGpuFailure(f, count);
    CHECK(call(), "%s: the frame must still be rendered", what);
    CHECK(exec == "cpu", "%s: the frame must go to the CPU (ran on '%s')", what, exec.c_str());
    const std::string j = json();
    const auto k = j.find("\"frames\"");
    std::printf("  %-12s -> CPU for this frame; %s\n", what, k == std::string::npos ? j.c_str() : j.c_str() + k);
  };
  auto expectFailure=[&](engine::GpuFailure failure,int count,const char* what){
    sinkFrame=true;sinkCalls=0;
    es.injectGpuFailure(failure,count);
    CHECK(!call(),"%s must fail the current frame",what);
    CHECK(exec.empty(),"%s must not select a CPU re-render",what);
    CHECK(sinkCalls==0,"%s must not emit a CPU replacement to the external sink",what);
    sinkFrame=false;
  };
  expectCpu(engine::GpuFailure::Unsupported, 1, "unsupported");
  CHECK(call() && exec != "cpu", "GPU still used after an unsupported plan (ran on '%s')", exec.c_str());
  // a transient failure is retried once on the GPU (device copies released first): one failure is invisible, two fail the current frame
  es.injectGpuFailure(engine::GpuFailure::Transient, 1);
  CHECK(call() && exec != "cpu", "one transient failure: the retry runs on the GPU (ran on '%s')", exec.c_str());
  expectFailure(engine::GpuFailure::Transient, 1, "transient sink");
  es.injectGpuFailure(engine::GpuFailure::Transient,2);
  CHECK(!call()&&exec.empty(),"two whole-frame GPU failures terminate without CPU replay");
  CHECK(call() && exec != "cpu", "GPU still used after a transient error (ran on '%s')", exec.c_str());
  expectFailure(engine::GpuFailure::DeviceLost, 1, "device lost");
  CHECK(json().find("\"rebuilds\":1") != std::string::npos, "device rebuilt once: %s", json().c_str());
  CHECK(call() && exec != "cpu", "GPU in use again after the rebuild (resident data re-uploaded; ran on '%s')", exec.c_str());
  expectFailure(engine::GpuFailure::DeviceLost, 1, "second loss");
  // second loss: this API is given up. With another backend available (GLES 3.1 behind Vulkan) it takes over, else the process
  // stays on the CPU.
  const bool another = call() && exec != "cpu";
  std::printf("  after the second loss: %s\n", another ? exec.c_str() : "cpu");
  if (!another) CHECK(json().find("\"available\":false") != std::string::npos, "status: %s", json().c_str());
  std::printf("  final status: %s\n", json().c_str());
  return 0;
}

// Zero-readback seam (docs/engine/present.md): a frame is rendered into an image that belongs to someone else, with the
// acquire / render-finished semaphores the presenter hands over. The "presenter" here is the test: an RGBA8 image of the same
// device (stand-in for a swapchain image: same format, TRANSFER_DST usage), raw Vulkan semaphores created through the
// native handles, and a read back of the external image compared with the normal readback path (0 differing bytes).
int testExternal() {
  std::printf("== zero-readback seam: native handles, frame into an externally owned image, semaphores ==\n");
  eg::ContextOptions o;
  o.device.presentExtensions = true;
  o.api = "vulkan";
  o.selfTest = false;
  if (const char* v = std::getenv("DAPPLE_GPU_SOFTWARE")) o.device.allowSoftware = v[0] == '1';
  std::string err;
  std::shared_ptr<eg::Context> ctx = eg::Context::create(o, err);
  if (!ctx) {
    std::printf("  no Vulkan device: %s\n", err.c_str());
    return 77;
  }
  hal::NativeHandles nh;
  CHECK(ctx->nativeHandles(&nh), "native handles");
  std::printf("  device %s, queue family %u, VK_KHR_swapchain enabled: %s, caps.surfacePresent %d, caps.externalImageWrite %d\n", ctx->caps().name.c_str(),
              nh.queueFamily, nh.swapchainEnabled ? "yes" : "no (extension not offered by this implementation)", int(ctx->caps().surfacePresent),
              int(ctx->caps().externalImageWrite));
  CHECK(nh.device && nh.queue && nh.instance && nh.getInstanceProcAddr, "handles are filled");
  const SourceImage src = gpu::makeTestImage(320, 240);
  const auto cams = CameraRegistry::withBuiltins();
  EditParams p;
  p.exposure = 0.3f;
  p.nrLuma = 30;
  p.dehaze = 20;
  p.clarity = 25;
  p.sharpen = 50;
  p.grain = 20;
  engine::point::Params r = engine::point::resolve(p, cams.resolve("", ""), nullptr);
  FastOptions fo;
  fo.spatial = SpatialQuality::Full;
  gpu::Rig rig(ctx, src, cams.resolve("", ""));
  int w = 0, h = 0;
  std::uint8_t* ref = rig.render(p, r, src, fo, 33, w, h, nullptr, err);
  CHECK(ref != nullptr, "readback frame: %s", err.c_str());
  if (!ref) return 0;
  hal::Device& dev = ctx->core().dev();
  hal::ImageH ext, blank;
  CHECK(dev.createImage({hal::Format::RGBA8, std::uint32_t(w), std::uint32_t(h), 1}, &ext) == hal::Status::Ok, "external image");
  CHECK(dev.createImage({hal::Format::RGBA8, 4, 4, 1}, &blank) == hal::Status::Ok, "blank image");
  void* vkImage = nullptr;
  CHECK(dev.nativeImage(ext, &vkImage) && vkImage, "VkImage of the stand-in");
  {  // bring the stand-in into GENERAL (what the HAL tracks) before the presenter-style use
    auto cl = dev.begin();
    eg::GpuGraph g(dev, ctx->core().pool());
    g.copyImage(g.external(blank), g.external(ext), 4, 4);
    std::string e;
    CHECK(eg::runGraph(dev, g, *cl, nullptr, e) == hal::Status::Ok, "init: %s", e.c_str());
    dev.waitAll();
  }

  // raw Vulkan through the native handles: two binary semaphores, signalled / waited by empty submissions on the shared queue
  using GetProc = void* (*)(void*, const char*);
  auto gipa = reinterpret_cast<GetProc>(nh.getInstanceProcAddr);
  auto gdpa = reinterpret_cast<GetProc>(gipa(nh.instance, "vkGetDeviceProcAddr"));
  struct SemInfo {
    int sType;
    const void* pNext;
    unsigned flags;
  };
  struct SubInfo {
    int sType;
    const void* pNext;
    unsigned nWait;
    const unsigned long long* pWait;
    const unsigned* pStage;
    unsigned nCmd;
    const void* pCmd;
    unsigned nSig;
    const unsigned long long* pSig;
  };
  using CreateSem = int (*)(void*, const SemInfo*, const void*, unsigned long long*);
  using DestroySem = void (*)(void*, unsigned long long, const void*);
  using Submit = int (*)(void*, unsigned, const SubInfo*, unsigned long long);
  using Idle = int (*)(void*);
  auto createSem = reinterpret_cast<CreateSem>(gdpa(nh.device, "vkCreateSemaphore"));
  auto destroySem = reinterpret_cast<DestroySem>(gdpa(nh.device, "vkDestroySemaphore"));
  auto submit = reinterpret_cast<Submit>(gdpa(nh.device, "vkQueueSubmit"));
  auto idle = reinterpret_cast<Idle>(gdpa(nh.device, "vkQueueWaitIdle"));
  CHECK(createSem && destroySem && submit && idle, "device functions through the native handles");
  unsigned long long acquire = 0, finished = 0;
  const SemInfo si{9, nullptr, 0};
  CHECK(createSem(nh.device, &si, nullptr, &acquire) == 0 && createSem(nh.device, &si, nullptr, &finished) == 0, "semaphores");
  const SubInfo sigAcquire{4, nullptr, 0, nullptr, nullptr, 0, nullptr, 1, &acquire};
  CHECK(submit(nh.queue, 1, &sigAcquire, 0) == 0, "signal the acquire semaphore");

  hal::ExternalImage ei;
  ei.handle = vkImage;
  ei.fmt = hal::Format::RGBA8;
  ei.w = std::uint32_t(w);
  ei.h = std::uint32_t(h);
  ei.layoutIn = 1;   // VK_IMAGE_LAYOUT_GENERAL
  ei.layoutOut = 1;  // (a swapchain image would leave in PRESENT_SRC_KHR = 1000001002)
  ei.waitSemaphore = acquire;
  ei.signalSemaphore = finished;
  int w2 = 0, h2 = 0;
  const bool did = rig.renderTo(ei, p, r, src, fo, 33, w2, h2, err);
  CHECK(did, "frame into the external image: %s", err.c_str());
  const unsigned stage = 0x1000;  // TRANSFER
  const SubInfo waitFinished{4, nullptr, 1, &finished, &stage, 0, nullptr, 0, nullptr};
  CHECK(submit(nh.queue, 1, &waitFinished, 0) == 0, "wait for the render-finished semaphore");
  CHECK(idle(nh.queue) == 0, "queue idle (the chain acquire -> copy -> finished completed)");
  dev.waitAll();

  // read the stand-in back through the HAL and compare with the readback path
  std::vector<std::uint8_t> got(std::size_t(w) * h * 4, 0);
  {
    auto cl = dev.begin();
    if (!ctx->core().ensureReadback(cl->slot(), got.size(), err)) CHECK(false, "readback buffer: %s", err.c_str());
    eg::GpuGraph g(dev, ctx->core().pool());
    g.copyImageToBuffer(g.external(ext), ctx->core().slot(cl->slot()).readback, 0, 0, std::uint32_t(w), std::uint32_t(h));
    hal::FenceH f;
    CHECK(eg::runGraph(dev, g, *cl, &f, err) == hal::Status::Ok && dev.wait(f, 30ull * 1000 * 1000 * 1000) == hal::Status::Ok, "read back: %s", err.c_str());
    std::memcpy(got.data(), ctx->core().slot(cl->slot()).readback.mapped, got.size());
  }
  std::size_t diff = 0;
  for (std::size_t i = 0; i < got.size(); ++i) diff += got[i] != ref[i];
  std::printf("  external image vs readback frame: %dx%d, %zu differing bytes of %zu\n", w, h, diff, got.size());
  CHECK(diff == 0 && w2 == w && h2 == h, "the external image must be bit-identical to the readback frame");
  std::free(ref);
  dev.waitIdle();
  destroySem(nh.device, acquire, nullptr);
  destroySem(nh.device, finished, nullptr);
  dev.destroy(ext);
  dev.destroy(blank);
  return 0;
}

// Several sessions on one device at the same time (pipeline-architecture.md section 52): every result equals the single-threaded result of the
// same request, and an interactive frame waits for about one tile of a running tiled export, not for the whole export.
//   phase 1 (latency): a tiled export loops on one thread; another thread renders small interactive frames and measures each frame's wall
//                      time while the export runs, against the frame alone and the export's time per tile.
//   phase 2 (stress):  4 threads, separate sessions: interactive frames, background whole frames (thumbnail-like), a tiled export, a streamed
//                      tiled export (source uploaded per tile); every result is compared byte for byte with its single-threaded reference.
// DAPPLE_CONC_ITERS overrides the interactive frame count of phase 2 (default 300).
int testConcurrency() {
  std::printf("== concurrent sessions: bit-identical results, interactive latency under a tiled export ==\n");
  eg::ContextOptions o;
  o.selfTest = false;
  if (const char* v = std::getenv("DAPPLE_GPU_SOFTWARE")) o.device.allowSoftware = v[0] == '1';
  std::string err;
  std::shared_ptr<eg::Context> ctx = eg::Context::create(o, err);
  if (!ctx) {
    std::printf("  no GPU device: %s\n", err.c_str());
    return 77;
  }
  std::printf("  device: %s (%s)\n", ctx->caps().name.c_str(), hal::apiName(ctx->api()));
  const auto cams = CameraRegistry::withBuiltins();
  const CameraProfile& cam = cams.resolve("", "");
  using Clk = std::chrono::steady_clock;
  auto ms = [](Clk::time_point a, Clk::time_point b) { return std::chrono::duration<double, std::milli>(b - a).count(); };

  // the requests: an interactive drag frame, a background whole frame, a tiled export (resident) and a streamed tiled export
  const SourceImage small = gpu::makeTestImage(320, 240), mid = gpu::makeTestImage(640, 480), big = gpu::makeTestImage(1600, 1200);
  EditParams pi;
  pi.exposure = 0.3f;
  pi.contrast = 15;
  pi.sharpen = 40;
  EditParams pb;
  pb.exposure = -0.2f;
  pb.nrLuma = 20;
  pb.dehaze = 15;
  pb.clarity = 20;
  EditParams pe;
  pe.exposure = 0.1f;
  pe.clarity = 25;
  pe.sharpen = 30;
  pe.vignette = -20;
  engine::point::Params ri = engine::point::resolve(pi, cam, nullptr), rb = engine::point::resolve(pb, cam, nullptr), re = engine::point::resolve(pe, cam, nullptr),
                        rs = engine::point::resolve(pe, cam, nullptr);
  struct Out {
    std::vector<std::uint8_t> px;
    int w = 0, h = 0;
    bool ok = false;
  };
  auto frame = [&](gpu::Rig& rig, const EditParams& p, engine::point::Params& r, const SourceImage& s, bool interactive) {
    engine::FrameJob job{p, r, s, nullptr, cam, nullptr, {}, {}, {}};
    job.request.bakeSize = 33;
    job.request.interactive = interactive;
    job.fastOptions.spatial = interactive ? SpatialQuality::Interactive : SpatialQuality::Full;
    job.store = &rig.store;
    job.source = engine::frameSourceSpec(rig.store, job.source.workingWidth, job.source.workingHeight,
                                         job.source.region, job.hostWorking != nullptr, job.source.analysisEdge);
    engine::FrameResult res;
    Out o;
    o.ok = rig.es.renderFrame(job, res) && res.rgba && res.executor != "cpu";
    if (res.rgba) o.px.assign(res.rgba, res.rgba + std::size_t(res.w) * res.h * 4), o.w = res.w, o.h = res.h;
    std::free(res.rgba);
    return o;
  };
  const int tile = 256;
  auto exportTiled = [&](gpu::Rig& rig, engine::point::Params& r, bool stream, engine::GpuStats* st) {
    Out o;
    std::string e;
    o.ok = rig.exportTiled(
        pe, r, big, 0, 33, tile, stream, 0.f,
        [&](int w, int h) {
          o.w = w, o.h = h;
          o.px.assign(std::size_t(w) * h * 4, 0);
        },
        [&](int x, int y, int w, int h, const std::uint8_t* px, std::size_t stride) {
          for (int j = 0; j < h; ++j) std::memcpy(&o.px[(std::size_t(y + j) * o.w + x) * 4], px + std::size_t(j) * stride, std::size_t(w) * 4);
          return true;
        },
        st, e);
    if (!o.ok) std::printf("  export failed: %s\n", e.c_str());
    return o;
  };
  auto same = [](const Out& a, const Out& b) { return a.ok && b.ok && a.w == b.w && a.h == b.h && a.px == b.px; };

  gpu::Rig rigI(ctx, small, cam), rigB(ctx, mid, cam), rigE(ctx, big, cam), rigS(ctx, big, cam);
  // single-threaded references (the second call: warm caches, the steady state the threads see)
  frame(rigI, pi, ri, small, true);
  const Out refI = frame(rigI, pi, ri, small, true);
  frame(rigB, pb, rb, mid, false);
  const Out refB = frame(rigB, pb, rb, mid, false);
  engine::GpuStats est;
  exportTiled(rigE, re, false, &est);
  const auto te0 = Clk::now();
  const Out refE = exportTiled(rigE, re, false, &est);
  const double exportMs = ms(te0, Clk::now());
  const Out refS = exportTiled(rigS, rs, true, nullptr);
  CHECK(refI.ok && refB.ok && refE.ok && refS.ok, "single-threaded references on the GPU");
  if (!(refI.ok && refB.ok && refE.ok && refS.ok)) return 0;
  const int tiles = std::max(1, est.tiles);
  const double tileMs = exportMs / tiles;
  std::vector<double> alone;
  for (int i = 0; i < 15; ++i) {
    const auto t = Clk::now();
    frame(rigI, pi, ri, small, true);
    alone.push_back(ms(t, Clk::now()));
  }
  std::sort(alone.begin(), alone.end());
  const double aloneMs = alone[alone.size() / 2];
  std::printf("  alone: interactive frame %.2f ms (median), export %.1f ms over %d tiles = %.2f ms per tile\n", aloneMs, exportMs, tiles, tileMs);

  // ---- phase 1: interactive frames while a tiled export runs ----
  {
    std::atomic<bool> stop{false}, exporting{false};
    std::atomic<int> exportBad{0}, exportsDone{0};
    std::thread ex([&] {
      while (!stop.load()) {
        exporting.store(true);
        const Out o = exportTiled(rigE, re, false, nullptr);
        exportBad += !same(o, refE);
        ++exportsDone;
      }
      exporting.store(false);
    });
    while (!exporting.load()) std::this_thread::sleep_for(std::chrono::milliseconds(1));
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
    std::vector<double> lat;
    int bad = 0;
    const auto t0 = Clk::now();
    while (lat.size() < 60 && ms(t0, Clk::now()) < 120000) {
      const auto t = Clk::now();
      const Out o = frame(rigI, pi, ri, small, true);
      lat.push_back(ms(t, Clk::now()));
      bad += !same(o, refI);
      std::this_thread::sleep_for(std::chrono::milliseconds(3));  // a drag: frames with a short gap
    }
    stop.store(true);
    ex.join();
    std::sort(lat.begin(), lat.end());
    const double med = lat[lat.size() / 2], p95 = lat[std::size_t(double(lat.size() - 1) * 0.95)], mx = lat.back();
    std::printf("  LATENCY interactive under export: median %.2f ms, p95 %.2f ms, max %.2f ms (alone %.2f ms, tile %.2f ms, export %.1f ms; %d exports ran)\n", med,
                p95, mx, aloneMs, tileMs, exportMs, exportsDone.load());
    CHECK(bad == 0 && exportBad.load() == 0, "phase 1: %d interactive and %d export results differ from the single-threaded ones", bad, exportBad.load());
    // the bound: the frame itself (twice: its host work runs beside the export's), the tile in flight on the GPU, the one being recorded and
    // the one waited for, plus 3 ms of scheduling noise. Before section 52 the frame waited for the rest of the whole export.
    const double bound = 2.0 * aloneMs + 3.0 * tileMs + 3.0;
    CHECK(p95 <= bound, "p95 latency %.2f ms above about one tile (bound %.2f ms; export %.1f ms)", p95, bound, exportMs);
  }

  // ---- phase 1b: the app's streamed export (capi/stream.cpp): its source store demosaics a band of the picture when the walk reaches a new row
  // of tiles (BandSource::rows, ~100-140 ms on the Redmi for a 61 MP picture). That host work must not hold the device: before the fix the
  // read ran inside the tile's turn and a drag frame waited for it (Note10+: one 275-346 ms `upload` per export). Here a store over the same
  // pixels sleeps 120 ms per new row of tiles; the worst interactive frame stays within the phase-1 bound.
  {
    struct BandLikeStore final : engine::SourceStore {
      engine::SourceStore& in;
      int lastY = -1;
      explicit BandLikeStore(engine::SourceStore& s) : in(s) {}
      int width() const override { return in.width(); }
      int height() const override { return in.height(); }
      bool sceneReferred() const override { return in.sceneReferred(); }
      std::uint64_t identity() const override { return in.identity() ^ 0x5a5a5a5a00000000ull; }
      const float* window(int x0, int y0, int w, int h, std::size_t& pitch) override {
        if (y0 != lastY) std::this_thread::sleep_for(std::chrono::milliseconds(120));  // "demosaics the next band"
        lastY = y0;
        return in.window(x0, y0, w, h, pitch);
      }
    } slow(rigS.store);
    rigS.exportStore = &slow;
    std::atomic<bool> stop{false}, exporting{false};
    std::atomic<int> exportBad{0}, exportsDone{0};
    std::thread ex([&] {
      while (!stop.load()) {
        exporting.store(true);
        exportBad += !same(exportTiled(rigS, rs, true, nullptr), refS);
        ++exportsDone;
      }
    });
    while (!exporting.load()) std::this_thread::sleep_for(std::chrono::milliseconds(1));
    std::vector<double> lat;
    int bad = 0;
    const auto t0 = Clk::now();
    while ((lat.size() < 80 || exportsDone.load() < 1) && ms(t0, Clk::now()) < 120000) {
      const auto t = Clk::now();
      const Out o = frame(rigI, pi, ri, small, true);
      lat.push_back(ms(t, Clk::now()));
      bad += !same(o, refI);
      std::this_thread::sleep_for(std::chrono::milliseconds(3));
    }
    stop.store(true);
    ex.join();
    rigS.exportStore = nullptr;
    std::sort(lat.begin(), lat.end());
    const double mx = lat.back(), p95 = lat[std::size_t(double(lat.size() - 1) * 0.95)];
    std::printf("  LATENCY interactive under a streamed export with band reads: median %.2f ms, p95 %.2f ms, max %.2f ms over %zu frames (%d exports)\n",
                lat[lat.size() / 2], p95, mx, lat.size(), exportsDone.load());
    CHECK(bad == 0 && exportBad.load() == 0, "phase 1b: %d interactive and %d export results differ", bad, exportBad.load());
    const double bound = 2.0 * aloneMs + 3.0 * tileMs + 3.0 + 20.0;  // the phase-1 bound + 20 ms of scheduling noise for a single worst frame
    CHECK(mx <= bound, "worst interactive frame %.2f ms under a streamed export: it waited for the export's source read (bound %.2f ms, band read 120 ms)", mx, bound);
  }

  // ---- phase 2: 4 threads, 4 sessions, results compared with the references ----
  {
    int iters = 300;
    if (const char* v = std::getenv("DAPPLE_CONC_ITERS")) iters = std::max(1, std::atoi(v));
    std::atomic<bool> stop{false};
    std::atomic<int> badI{0}, badB{0}, badE{0}, badS{0}, nB{0}, nE{0}, nS{0};
    std::thread tb([&] {
      while (!stop.load()) badB += !same(frame(rigB, pb, rb, mid, false), refB), ++nB;
    });
    std::thread te([&] {
      while (!stop.load()) badE += !same(exportTiled(rigE, re, false, nullptr), refE), ++nE;
    });
    std::thread ts([&] {
      while (!stop.load()) badS += !same(exportTiled(rigS, rs, true, nullptr), refS), ++nS;
    });
    for (int i = 0; i < iters; ++i) badI += !same(frame(rigI, pi, ri, small, true), refI);
    stop.store(true);
    tb.join();
    te.join();
    ts.join();
    std::printf("  STRESS %d interactive, %d background, %d tiled exports, %d streamed exports: %d / %d / %d / %d differ\n", iters, nB.load(), nE.load(), nS.load(),
                badI.load(), badB.load(), badE.load(), badS.load());
    CHECK(badI.load() == 0 && badB.load() == 0 && badE.load() == 0 && badS.load() == 0, "every concurrent result equals its single-threaded reference");
    CHECK(nE.load() > 0 && nS.load() > 0 && nB.load() > 0, "every thread ran");
  }
  return 0;
}

int benchBox() {
  std::printf("== box microbench: 6000x4000 plane, GPU ms per pass (median of 5) ==\n");
  std::string err;
  hal::DeviceOptions o;
  o.profile = true;
  auto core = makeCore(o, err);
  if (!core) return 77;
  const int w = 6000, h = 4000;
  std::vector<float> rgb(std::size_t(w) * h * 3);
  for (std::size_t i = 0; i < rgb.size(); ++i) rgb[i] = float(((i * 2654435761u) >> 8) & 0xFFFF) / 65535.f;
  std::printf("  %4s  %-22s %-22s\n", "R", "direct H / V (ms)", "scan H / V (ms)");
  for (int R : {2, 4, 8, 12, 16, 24, 32, 48, 64}) {
    double dH[5], dV[5], sH[5], sV[5];
    for (int it = 0; it < 5; ++it) {
      const BoxRun d = gpuBox2D(*core, rgb, w, h, R, 0, false), s = gpuBox2D(*core, rgb, w, h, R, 1, false);
      dH[it] = d.gpuMsH, dV[it] = d.gpuMsV, sH[it] = s.gpuMsH, sV[it] = s.gpuMsV;
    }
    auto med = [](double* a) {
      std::sort(a, a + 5);
      return a[2];
    };
    std::printf("  %4d  %8.3f / %-8.3f     %8.3f / %-8.3f\n", R, med(dH), med(dV), med(sH), med(sV));
  }
  return 0;
}

}  // namespace

// ---- the default-on probe (gpu_runtime.h): self-test off the frame thread, persisted verdicts, crash marker, kill switch ----------------------------
// A child process (probe-child <dir>) is one app start: configure -> warm-up -> wait -> one frame -> status JSON on stdout. The parent runs several of them against
// the same directory, because the provider is a process-wide singleton and the marker / verdict handling happens at its first selection.
std::string slurp(const std::filesystem::path& p) {
  std::ifstream in(p, std::ios::binary);
  std::stringstream ss;
  ss << in.rdbuf();
  return ss.str();
}

int probeChild(const std::string& dir) {
  eg::configure(dir, "testapp+1", "testfp");
  eg::setRuntimeEnabled(-1);  // environment decides (DAPPLE_GPU=auto / 0)
  const auto t0 = std::chrono::steady_clock::now();
  eg::startWarmup();
  const double startMs = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
  std::string st = eg::statusJson();
  bool probing = st.find("\"state\":\"probing\"") != std::string::npos || st.find("\"state\":\"ready\"") != std::string::npos;
  // frames during the probe are CPU frames and never wait for it
  const SourceImage src = gpu::makeTestImage(160, 120);
  const auto cams = CameraRegistry::withBuiltins();
  EditParams p;
  p.exposure = 0.3f;
  engine::MemorySourceStore store(src);
  engine::EngineSession es;
  std::string firstExec, firstWhy;
  {
    engine::point::Params r = engine::point::resolve(p, cams.resolve("", ""), nullptr);
    engine::FrameJob job{p, r, src, nullptr, cams.resolve("", ""), nullptr, {}, {}, {}};
    job.request.bakeSize = 33;
    job.store = &store;
    job.source = engine::frameSourceSpec(store, job.source.workingWidth, job.source.workingHeight,
                                         job.source.region, job.hostWorking != nullptr, job.source.analysisEdge);
    engine::FrameResult res;
    if (es.renderFrame(job, res)) {
      firstExec = res.executor;
      firstWhy = res.why;
      std::free(res.rgba);
    }
  }
  for (int i = 0; i < 1800; ++i) {  // up to 3 minutes
    st = eg::statusJson();
    if (st.find("\"state\":\"probing\"") == std::string::npos) break;
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
  }
  std::string lastExec;
  {
    engine::point::Params r = engine::point::resolve(p, cams.resolve("", ""), nullptr);
    engine::FrameJob job{p, r, src, nullptr, cams.resolve("", ""), nullptr, {}, {}, {}};
    job.request.bakeSize = 33;
    job.store = &store;
    job.source = engine::frameSourceSpec(store, job.source.workingWidth, job.source.workingHeight,
                                         job.source.region, job.hostWorking != nullptr, job.source.analysisEdge);
    engine::FrameResult res;
    if (es.renderFrame(job, res)) {
      lastExec = res.executor;
      std::free(res.rgba);
    }
  }
  st = eg::statusJson();
  std::printf("startWarmupMs=%.1f probing_or_ready_at_start=%d firstExec=%s firstWhy=[%s] lastExec=%s\nSTATUS %s\n", startMs, probing ? 1 : 0, firstExec.c_str(),
              firstWhy.c_str(), lastExec.c_str(), st.c_str());
  return 0;
}

int testDefaultProbe(const char* argv0) {
  std::printf("== default-on GPU: background probe, persisted verdicts, crash marker, kill switch ==\n");
  namespace fs = std::filesystem;
  const fs::path dir = fs::temp_directory_path() / ("dapple_gpu_probe_" + testUniqueTag());
  fs::create_directories(dir);
  const fs::path out = dir / "child.out";
  auto child = [&](const char* gpuEnv, const char* api) -> std::string {
    setEnv("DAPPLE_GPU", gpuEnv);
    if (api) setEnv("DAPPLE_GPU_API", api);
    else unsetEnv("DAPPLE_GPU_API");
#if defined(_WIN32)
    const char* wrap = "\"";  // cmd.exe /c strips the outer pair of quotes
#else
    const char* wrap = "";
#endif
    const std::string cmd = std::string(wrap) + "\"" + argv0 + "\" probe-child \"" + (dir / "state").string() + "\" > \"" + out.string() + "\" 2>&1" + wrap;
    const int rc = std::system(cmd.c_str());
    std::string s = slurp(out);
    std::printf("  [%s%s%s] rc=%d: %s", gpuEnv, api ? " api=" : "", api ? api : "", rc, s.substr(0, s.find("STATUS")).c_str());
    return rc == 0 ? s : std::string();
  };
  auto has = [](const std::string& s, const char* sub) { return s.find(sub) != std::string::npos; };
  auto cleanup = [&] {
    std::error_code ec;
    fs::remove_all(dir, ec);
  };
  const fs::path verdicts = dir / "state" / "gpu_selftest.v1", marker = dir / "state" / "gpu_selftest.running";

  std::string a = child("auto", nullptr);
  CHECK(!a.empty(), "child 1 ran");
  if (a.empty()) return cleanup(), 0;
  if (!has(a, "\"state\":\"ready\"")) {
    std::printf("  no GPU backend passed here (%s)\n", a.c_str());
    return cleanup(), 77;
  }
  const bool vk = has(a, "\"api\":\"vulkan\"");
  const std::string api = vk ? "vulkan" : "gles";
  CHECK(!has(a, "lastExec=cpu") && !has(a, "lastExec=\n"), "after the probe frames run on the GPU: %s", a.substr(0, 300).c_str());
  CHECK(has(a, "probing_or_ready_at_start=1"), "startWarmup returned with the probe running or done");
  CHECK(fs::exists(verdicts) && has(slurp(verdicts), "\tpass\t"), "the verdict was persisted");
  CHECK(!fs::exists(marker), "the in-progress marker is cleared after the test");
  CHECK(!has(a, "cached pass"), "first start runs the self-test");

  std::string b = child("auto", nullptr);
  CHECK(has(b, "\"state\":\"ready\"") && has(b, "cached pass"), "second start takes the persisted verdict: %s", b.substr(b.find("STATUS"), 400).c_str());

  // a start that died inside the self-test leaves the marker: that API is failed for this fingerprint + app version, not tried again
  {
    std::ofstream m(marker, std::ios::trunc);
    m << "testfp\ttestapp+1\t" << api << "\n";
  }
  std::string c = child("auto", nullptr);
  CHECK(!c.empty(), "child after a crash marker ran");
  CHECK(!fs::exists(marker), "the marker is consumed");
  CHECK(has(slurp(verdicts), (api + "\t*\tfail").c_str()), "the crash is recorded as a failed verdict for %s", api.c_str());
  CHECK(has(c, "crashed or hung") || (has(c, "\"state\":\"ready\"") && !has(c, ("\"api\":\"" + std::string(vk ? "vulkan" : "gles31") + "\"").c_str())),
        "that API is skipped (failed, or another API took over): %s", c.substr(c.find("STATUS"), 500).c_str());
  // a marker of another OS build / app version is no verdict for this one
  {
    std::ofstream m(marker, std::ios::trunc);
    m << "otherfp\ttestapp+1\t" << api << "\n";
  }
  fs::remove(verdicts);
  std::string d = child("auto", nullptr);
  CHECK(has(d, "\"state\":\"ready\""), "a marker of another fingerprint is ignored: %s", d.substr(d.find("STATUS"), 300).c_str());
  // the developer switch
  std::string e = child("0", nullptr);
  CHECK(has(e, "\"mode\":\"off\"") && has(e, "\"enabled\":false") && has(e, "lastExec=cpu"), "DAPPLE_GPU=0: CPU frames, no probe: %s", e.substr(e.find("STATUS"), 300).c_str());
  CHECK(has(e, "developer switch"), "the CPU frame says why");
  unsetEnv("DAPPLE_GPU");
  cleanup();
  return 0;
}

int main(int argc, char** argv) {
  if (argc >= 3 && std::strcmp(argv[1], "probe-child") == 0) return probeChild(argv[2]);
  std::vector<std::string> want(argv + 1, argv + argc);
  auto on = [&](const char* n) { return want.empty() ? std::strcmp(n, "bench-box") != 0 : std::find(want.begin(), want.end(), n) != want.end(); };
  int rc = 0;
  auto run = [&](const char* n, int (*f)()) {
    if (!on(n)) return;
    const int r = f();
    if (r == 77) rc = rc ? rc : 77;
  };
  run("hal", testHal);
  run("box", testBox);
  run("sched", testSched);
  run("bench-box", benchBox);
  run("external", testExternal);
  run("select", testSelect);
  run("concurrency", testConcurrency);
  if (on("probe")) {
    const int r = testDefaultProbe(argv[0]);
    if (r == 77) rc = rc ? rc : 77;
  }
  if (g_fail) {
    std::printf("\nFAILED (%d failures)\n", g_fail);
    return 1;
  }
  std::printf("\nPASSED (0 failures)\n");
  return rc;
}
