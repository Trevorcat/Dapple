#include "../../capi_frame.h"
#include "engine/exec/device_source.h"
#include "engine/exec/gpu_executor.h"
#include "engine/exec/gpu_runtime.h"
#include "engine/exec/engine_session.h"
#include "engine/nodes/demosaic/demosaic_gpu.h"
#include "engine/nodes/demosaic/demosaic_desc.h"
#include "engine/nodes/demosaic/demosaic_backend.h"
#include "engine/nodes/demosaic/demosaic_session.h"
#include "engine/nodes/point/point.h"
#include "engine/nodes/merge/merge_gpu.h"
#include "capi/session.h"
#include "parity.h"
#include "decoders/raw_preparation.h"
#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <cstdio>
#include <stdexcept>

namespace {
using namespace dapple;
namespace eg = engine::gpu;
namespace dm = demosaic;
int checks = 0, failures = 0;
void check(bool ok, const char* message) { ++checks; if (!ok) { ++failures; std::fprintf(stderr, "FAIL %s\n", message); } }
void environment(const char* name, const char* value) {
#ifdef _WIN32
  _putenv_s(name, value);
#else
  setenv(name, value, 1);
#endif
}
struct CpuOracle {
  dm::GpuBackend* saved = dm::gpuBackend();
  CpuOracle() { dm::setGpuBackend(nullptr); }
  ~CpuOracle() { dm::setGpuBackend(saved); }
};
LazyFull recipe(CfaKind cfa, int flip, bool dark) {
  auto m = std::make_shared<MosaicImage>();
  m->width = 198; m->height = 186; m->white = 16383; m->blackMin = 512; m->black = {512};
  m->cfa = cfa; m->period = cfa == CfaKind::Bayer ? 2 : 6; m->flip = flip;
  m->hasCrop = true; m->cropX = 13; m->cropY = 17; m->cropW = 163; m->cropH = 147;
  const char* xt[] = {"GBGGRG", "RGRBGB", "GBGGRG", "GRGGBG", "BGBRGR", "GRGGBG"};
  for (int y = 0; y < m->period; ++y) for (int x = 0; x < m->period; ++x)
    m->cfaIdx[y * m->period + x] = cfa == CfaKind::Bayer ? ((x == 0 && y == 0) ? 0 : (x == 1 && y == 1) ? 2 : 1)
                                                       : xt[y][x] == 'R' ? 0 : xt[y][x] == 'G' ? 1 : 2;
  m->data.resize(std::size_t(m->width) * m->height);
  for (int y = 0; y < m->height; ++y) for (int x = 0; x < m->width; ++x)
    m->data[std::size_t(y) * m->width + x] = std::uint16_t(dark ? 515 + (x + y) % 9 : 3000 + (x * 13 + y * 17) % 4000);
  LazyFull out; out.mosaic = m; out.meta.meta = m->meta;
  dm::orientedSize(*m, &out.width, &out.height);
  return out;
}

struct Frame {
  std::shared_ptr<eg::Context> context;
  CameraRegistry cameras = CameraRegistry::withBuiltins();
  std::unique_ptr<engine::IGpuExecutor> executor;
  engine::EngineSession session;
  Frame(std::shared_ptr<eg::Context> ctx) : context(std::move(ctx)), executor(context->createExecutor()) {
    session.useGpuExecutor(executor.get(), false);
  }
  bool render(engine::SourceStore& store, const SourceImage& guide, engine::FrameResult& result) {
    EditParams params;
    const auto& camera = cameras.resolve("", "");
    auto point = engine::point::resolve(params, camera, nullptr);
    engine::point::setToneProxy(point, &guide);
    engine::FrameJob job{params, point, guide, &guide, camera, nullptr, {}, {}, {}};
    job.store=&store;job.hostWorking=nullptr;job.tableGuide=&guide;
    job.workingWidth=store.width();job.workingHeight=store.height();
    job.request.bakeSize = 33; job.fastOptions.spatial = SpatialQuality::Off;
    return session.renderFrame(job, result);
  }
};

struct FailureExecutor final : engine::IGpuExecutor {
  const hal::DeviceCaps& capabilities; engine::Status status;
  FailureExecutor(const hal::DeviceCaps& caps, engine::Status s) : capabilities(caps), status(s) {}
  hal::Api api() const override { return capabilities.api; }
  const hal::DeviceCaps& caps() const override { return capabilities; }
  engine::Status run(const engine::GpuRun&, engine::GpuOut& out) override {
    out.failure = status == engine::Status::Unsupported ? engine::GpuFailure::Unsupported : engine::GpuFailure::Transient;
    out.reason = status == engine::Status::Cancelled ? engine::GpuReason::Cancelled : engine::GpuReason::FrameUnsupported;
    out.error = "injected source contract outcome"; return status;
  }
  void injectFailure(engine::GpuFailure, int) override {}
  void release() override {}
};

void canonicalTests(const std::shared_ptr<eg::Context>& context) {
  for (auto cfa : {CfaKind::Bayer, CfaKind::XTrans}) for (int flip : {0, 3, 5, 6}) for (bool dark : {false, true}) {
    const auto source = recipe(cfa, flip, dark);
    auto produced = eg::canonicalDeviceSource(source);
    check(bool(produced), "canonical GPU source produced from the same LazyFull recipe");
    if (!produced) { std::fprintf(stderr, "%s\n", produced.error().message.c_str()); continue; }
    auto store = *produced; auto lease = store->deviceImage(); auto counters = store->transfers();
    check(lease->context.get() == context.get() && lease->epoch == context->epoch(), "canonical source uses the shared runtime owner/generation");
    check(store->width() == source.width && store->height() == source.height, "crop/orientation logical dimensions");
    check(counters->hostMaterializations == 0 && counters->sourceReadbacks == 0, "canonical finish only reads scalar samples, not full RGB");
    auto guide = store->guide(64); check(bool(guide), "bounded GPU box guide");
    if (!guide) continue;
    Frame frame(context); engine::FrameResult result;
    check(frame.render(*store, **guide, result), "EngineSession adopts canonical GPU source");
    check(result.rgba && result.w == source.width && result.h == source.height && result.executor != "cpu", "real GPU output uses full source extent, not guide extent");
    check(counters->sourceUploads == 0 && counters->sourceReadbacks == 0 && counters->hostMaterializations == 0, "producer-to-render has no RGB readback/reupload/window callback");
    check(counters->finalReadbacks == 1, "necessary final RGBA output readback counted separately");
    // Read the GPU image explicitly for the oracle, never the canonical store's
    // CPU reconstruction callback (which would accidentally compare CPU to CPU).
    eg::DeviceSourceStore oracle(lease, source.meta.meta);
    std::size_t pitch = 0; const float* pixels = oracle.window(0, 0, source.width, source.height, pitch);
    SourceImage reference;
    { CpuOracle cpu; reference = materializeFull(source); }
    check(pixels != nullptr, "explicit GPU-image oracle materializes actual device pixels");
    double maximum = 0;
    if (pixels) for (std::size_t i = 0; i < reference.linear.data.size(); ++i) maximum = std::max(maximum, std::abs(double(pixels[i]) - reference.linear.data[i]));
    check(pixels && maximum < 2e-3, "canonical crop/orientation/shadow floor retain existing demosaic absolute-error budget");
    auto windowed = eg::canonicalWindowSource(source);
    check(bool(windowed), "same canonical recipe supports bounded GPU windows");
    if (windowed) {
      auto allocated = eg::allocateDeviceImage(context,64,64,hal::Format::RGBA32F,true,(*windowed)->transfers());
      check(bool(allocated), "private reusable tile allocation");
      if (allocated) {
        std::shared_ptr<const engine::DeviceImageLease> target = std::move(*allocated);
        for (int iteration=0;iteration<3;++iteration) {
          auto tile = (*windowed)->deviceWindowInto(19,23,47,33,target);
          check(bool(tile), "off-origin canonical device window into existing target");
          if (!tile) { std::fprintf(stderr,"WINDOW %s\n",tile.error().message.c_str());break; }
          check(!(*windowed)->deviceWindowInto(19,23,47,33,target), "borrowed tile cannot be refilled before its reader releases ownership");
          auto actual = eg::merge::download(*tile);
          check(bool(actual), "explicit bounded window GPU oracle readback"); double windowError=0;
          if (actual) for (int y=0;y<33;++y) for(int x=0;x<47;++x) for(int c=0;c<3;++c)
            windowError=std::max(windowError,std::abs(double((*actual)[(std::size_t(y)*47+x)*3+c])-reference.linear.row(y+23)[(x+19)*3+c]));
          check(actual && windowError<2e-3, "window crop/orientation/global-shadow decision matches full canonical reference");
          if (iteration==0) std::printf("WINDOW cfa=%d flip=%d dark=%d maxAbs=%.12g allocations=%llu\n",int(cfa),flip,int(dark),windowError,
            static_cast<unsigned long long>((*windowed)->transfers()->imageAllocations.load()));
        }
        const auto allocations=(*windowed)->transfers()->imageAllocations.load();
        for(int iteration=0;iteration<3;++iteration) {
          auto tile=(*windowed)->deviceWindowInto(19,23,47,33,target);
          check(bool(tile), "steady-state canonical GPU window reuse");
        }
        check((*windowed)->transfers()->imageAllocations.load()==allocations,"same-size windows do not allocate/drain a fresh GPU image each iteration");
      }
    }
    engine::MemorySourceStore cpuStore(reference); Frame cpuFrame(context); engine::FrameResult cpuResult;
    check(cpuFrame.render(cpuStore, **guide, cpuResult), "legacy CPU-source GPU render reference");
    if (result.rgba && cpuResult.rgba && result.w == cpuResult.w && result.h == cpuResult.h) {
      const auto difference = gpu::compareRgba8(result.rgba, cpuResult.rgba, std::size_t(result.w) * result.h);
      check(difference.mean <= .5 && difference.p99 <= 2.0, "final RGBA retains existing GPU parity precision");
    } else check(false, "render reference output dimensions");
    if (pixels) {
      SourceImage actual; actual.linear = ImageF(source.width, source.height);
      std::copy_n(pixels, actual.linear.data.size(), actual.linear.data.begin());
      const auto box = resizeToLongEdge(actual.linear, 64);
      double error = 0; for (std::size_t i = 0; i < box.data.size(); ++i) error = std::max(error, std::abs(double(box.data[i]) - (*guide)->linear.data[i]));
      check(error < 2e-6, "guide uses exact fractional box footprints, FP32 tolerance");
    }
    std::printf("CANONICAL cfa=%d flip=%d dark=%d maxAbs=%.12g mosaicUploads=%llu scalarBytes=%llu guideBytes=%llu\n", int(cfa), flip, int(dark), maximum,
                static_cast<unsigned long long>(counters->mosaicUploads.load()), static_cast<unsigned long long>(counters->scalarReadbackBytes.load()),
                static_cast<unsigned long long>(counters->guideReadbackBytes.load()));
    std::free(result.rgba); std::free(cpuResult.rgba);
  }
}

void contractTests(const std::shared_ptr<eg::Context>& context) {
  bool rejected = false;
  try { eg::DeviceSourceStore invalid({}, {}); } catch (const std::invalid_argument&) { rejected = true; }
  check(rejected, "null lease rejected before dereference");
  auto pending = eg::allocateDeviceImage(context, 17, 19, hal::Format::RGBA32F, true);
  check(bool(pending), "unpublished allocation available"); rejected = false;
  if (pending) try { eg::DeviceSourceStore invalid(*pending, {}); } catch (const std::invalid_argument&) { rejected = true; }
  check(rejected, "allocation alone cannot publish an incomplete source");
  auto source = recipe(CfaKind::Bayer, 0, false);
  auto canonical = eg::canonicalDeviceSource(source); check(bool(canonical), "contract canonical fixture"); if (!canonical) return;
  auto store = *canonical; auto lease = store->deviceImage(); auto guide = store->guide(64); if (!guide) { check(false, "contract guide"); return; }
  auto stale = std::make_shared<engine::DeviceImageLease>(*lease); ++stale->epoch;
  eg::DeviceSourceStore staleStore(stale, {}); Frame frame(context); engine::FrameResult staleResult;
  check(!frame.render(staleStore, **guide, staleResult) && !staleResult.error.empty(), "stale lease without recoverable backing fails inside the frame executor");
  eg::ContextOptions options; options.selfTest = false; options.device.allowSoftware = true;
  std::string foreignError; auto foreignContext = eg::Context::create(options, foreignError);
  check(bool(foreignContext), "independent explicit test Context for foreign ownership rejection");
  if (foreignContext) {
    auto foreign = std::make_shared<engine::DeviceImageLease>(*lease); foreign->context = foreignContext; foreign->epoch = foreignContext->epoch();
    eg::DeviceSourceStore foreignStore(foreign, {}); Frame receiver(context); engine::FrameResult result;
    check(!receiver.render(foreignStore, **guide, result) && !result.error.empty(), "foreign Context lease without a valid source binding is rejected");
  }
  for (auto status : {engine::Status::Unsupported, engine::Status::Cancelled, engine::Status::OutOfMemory}) {
    Frame injected(context); FailureExecutor failure(context->caps(), status); injected.session.useGpuExecutor(&failure, false);
    engine::FrameResult result; const bool ok = injected.render(*store, **guide, result);
    if(status==engine::Status::Unsupported){
      check(ok&&result.executor=="cpu"&&result.w==store->width()&&result.h==store->height(),"capability decline binds the same full source inside the frame engine");
    }else{
      check(!ok&&result.executor.empty()&&!result.error.empty(),"cancel/OOM terminate without a CPU re-render");
    }
    std::free(result.rgba);
  }
  environment("DAPPLE_DEMOSAIC_NODE", "cpu");
  std::string policyError; auto* backend = dm::gpuBackend();
  check(!backend->deviceSource(dm::makeDesc(*source.mosaic), {0, 0, 33, 27}, {}, false, policyError) &&
        policyError == "DAPPLE_DEMOSAIC_NODE=cpu", "global forced CPU override also governs resident reconstruction");
  environment("DAPPLE_DEMOSAIC_NODE", "auto");
}

void targetTests(const std::shared_ptr<eg::Context>& context) {
  for (auto cfa : {CfaKind::Bayer, CfaKind::XTrans}) {
    auto source = recipe(cfa, 0, false); auto desc = dm::makeDesc(*source.mosaic);
    desc.clampOut = false; desc.m[0] = -.4f; desc.m[4] = 6.f;
    const dm::Rect roi{13, 17, 46, 44};
    auto lease = eg::allocateDeviceImage(context, 40, 36, hal::Format::RGBA32F, true);
    check(bool(lease), "FP32 offset target allocation"); if (!lease) continue;
    std::string error; hal::Status result;
    {
      eg::DeviceTurn turn(context->gate(), eg::DeviceGate::Prio::Background, "explicit HAL target parity");
      auto& dev = context->core().dev(); auto node = dm::GpuDemosaic::create(dev, false, error);
      dm::GpuDemosaic::DeviceOutput target{(*lease)->image, &dev, 3, 5};
      auto invalid = target; invalid.owner = nullptr;
      check(node->run(desc, roi, nullptr, 0, 32, nullptr, &invalid) == hal::Status::InvalidArgument, "foreign target device rejected");
      invalid = target; invalid.image.fmt = hal::Format::RGBA16F;
      check(node->run(desc, roi, nullptr, 0, 32, nullptr, &invalid) == hal::Status::InvalidArgument, "mismatched FP16/FP32 target rejected");
      invalid = target; invalid.x = 39;
      check(node->run(desc, roi, nullptr, 0, 32, nullptr, &invalid) == hal::Status::InvalidArgument, "out-of-bounds target offset rejected");
      dm::GpuStats stats; result = node->run(desc, roi, nullptr, 0, 32, &stats, &target);
      check(stats.readbackCalls == 0 && stats.uploadCalls > 0, "device target does not schedule tile readback");
    }
    check(result == hal::Status::Ok && eg::completeDeviceImage(*lease), "odd-size offset target fully produced before publication");
    eg::DeviceSourceStore oracle(*lease, {}); std::size_t pitch = 0;
    auto pixels = oracle.window(0, 0, 40, 36, pitch);
    std::vector<float> reference(std::size_t(roi.w()) * roi.h() * 3);
    dm::demosaic(desc, roi, reference.data(), roi.w() * 3);
    bool negative = false, headroom = false; double maximum = 0;
    if (pixels) for (int y = 0; y < roi.h(); ++y) for (int x = 0; x < roi.w(); ++x) for (int c = 0; c < 3; ++c) {
      const float actual = pixels[(std::size_t(y + 5) * 40 + x + 3) * 3 + c];
      negative |= actual < 0; headroom |= actual > 1;
      maximum = std::max(maximum, std::abs(double(actual) - reference[(std::size_t(y) * roi.w() + x) * 3 + c]));
    }
    check(pixels && negative && headroom, "actual FP32 resident pixels preserve negative channels and highlight headroom");
    check(maximum < 2e-3, "offset GPU reconstruction retains CPU parity");
    std::printf("TARGET cfa=%d maxAbs=%.12g negative=%d headroom=%d\n", int(cfa), maximum, int(negative), int(headroom));
  }
}

void lifetimeTest(const std::shared_ptr<eg::Context>& context) {
  auto source = recipe(CfaKind::Bayer, 0, false); std::string why;
  auto producer = dm::gpuBackend()->deviceSource(dm::makeDesc(*source.mosaic), {0, 0, 96, 96}, {}, false, why);
  check(bool(producer), "lifetime producer"); if (!producer) return;
  auto lease = producer->deviceImage(); const auto id = lease->image.id;
  std::weak_ptr<const void> lifetime = lease->lifetime;
  auto borrower = std::make_unique<eg::DeviceSourceStore>(lease, ShotMetadata{});
  auto guide = borrower->guide(32); check(bool(guide), "lifetime guide"); if (!guide) return;
  producer.reset(); lease.reset();
  check(!lifetime.expired(), "borrower strongly holds image after producer/store release");
  auto frame = std::make_unique<Frame>(context); engine::FrameResult result;
  check(frame->render(*borrower, **guide, result), "borrower remains renderable after producer destruction"); std::free(result.rgba);
  borrower.reset(); check(!lifetime.expired(), "renderer adoption holds source lifetime independently of store");
  frame.reset(); check(lifetime.expired(), "last borrower releases image ownership");
  {
    eg::DeviceTurn turn(context->gate(), eg::DeviceGate::Prio::Background, "retirement contract");
    check(context->core().retiredImageCountForTest(id) == 1, "source image retired exactly once on original Core");
  }
  auto collectTrigger = eg::allocateDeviceImage(context, 1, 1, hal::Format::RGBA32F, true);
  check(bool(collectTrigger), "allocation drains previously retired source resources");
  {
    eg::DeviceTurn turn(context->gate(), eg::DeviceGate::Prio::Background, "retirement collection");
    check(context->core().retiredImageCountForTest(id) == 0, "deferred source retirement collected without editor-frame dependency");
  }
}
void genericReadiness(const std::shared_ptr<eg::Context>& context){
  const auto input=recipe(CfaKind::Bayer,0,false);auto produced=eg::canonicalDeviceSource(input);
  check(bool(produced),"generic merged-source readiness fixture");if(!produced)return;
  auto session=std::make_unique<DappleSession>();session->source.meta=input.meta.meta;session->source.sceneReferred=true;
  auto store=std::make_shared<eg::DeviceSourceStore>((*produced)->deviceImage(),input.meta.meta);
  check(store->attachHostBacking(session->sourceOwned),"merged source attaches the session's single immutable host backing owner");
  session->store=store;session->sourceTransfers=store->transfers();session->storeSourcePending=true;session->deviceSourceBacked=true;
  session->cameraOwned=effectiveCamera(capi::cameras(),session->source.meta);session->camera=&session->cameraOwned;
  const auto identity=store->identity();DappleFrameRequest request{};request.size=sizeof request;request.long_edge=64;
  DappleImage before{};check(dapple_session_render_frame(session.get(),"{}",nullptr,&request,&before,nullptr)==DAPPLE_OK&&before.rgba,
    "generic device source renders before any host preparation without LazyFull");
  check(store->transfers()->hostMaterializations==0&&session->source.linear.empty(),"generic device source does not download for first frame");
  DappleImage repeatBefore{};
  check(dapple_session_render_frame(session.get(),"{}",nullptr,&request,&repeatBefore,nullptr)==DAPPLE_OK&&repeatBefore.rgba,"generic source repeat before host readiness");
  check(capi::ensureSource(session.get()),"explicit archive/CPU boundary materializes generic source");
  check(!session->storeSourcePending&&session->deviceSourceBacked&&session->store.get()==store.get()&&store->identity()==identity,
    "host readiness retains original device store and identity");
  check(store->hostBacking().get()==session->sourceOwned.get()&&store->image()==&session->source&&
        store->image()->linear.data.data()==session->source.linear.data.data(),"session and store share one full RGB allocation");
  DappleImage after{};check(dapple_session_render_frame(session.get(),"{}",nullptr,&request,&after,nullptr)==DAPPLE_OK&&after.rgba,
    "resident frame remains available after archive host materialization");
  check(store->transfers()->hostMaterializations==1&&store->transfers()->sourceUploads==0&&store->transfers()->finalReadbacks==3,
    "archive materializes once without a later editor source reupload");
  if(before.rgba&&after.rgba&&before.width==after.width&&before.height==after.height){
    const auto difference=gpu::compareRgba8(before.rgba,after.rgba,std::size_t(before.width)*before.height);
    const auto baseline=gpu::compareRgba8(before.rgba,repeatBefore.rgba,std::size_t(before.width)*before.height);
    const auto repeat=gpu::compareRgba8(repeatBefore.rgba,after.rgba,std::size_t(before.width)*before.height);
    std::size_t changed=0;int maxByte=0;
    for(std::size_t i=0;i<std::size_t(before.width)*before.height*4;++i){const int delta=std::abs(int(before.rgba[i])-int(after.rgba[i]));changed+=delta!=0;maxByte=std::max(maxByte,delta);}
    std::printf("READINESS first_after mean=%.17g p99=%.17g max=%.17g rawChanged=%zu maxByte=%d baseline_repeat mean=%.17g p99=%.17g max=%.17g repeat_after mean=%.17g p99=%.17g max=%.17g\n",
      difference.mean,difference.p99,difference.max,changed,maxByte,baseline.mean,baseline.p99,baseline.max,repeat.mean,repeat.p99,repeat.max);
    // compareRgba8 reports the upper edge of a .001-wide percentile bin even
    // for identical pixels. Exact readiness identity is a byte-level contract.
    check(changed==0&&maxByte==0,"archive readiness does not change following editor pixels");
  }else check(false,"generic source frame identity comparison available");
  dapple_free_image(&before);dapple_free_image(&repeatBefore);dapple_free_image(&after);
}

void fileTests(int argc, char** argv) {
  for (int i = 1; i < argc; ++i) {
    if(auto layout=probeRawPreparation(argv[i]);layout)
      std::printf("RAW_LAYOUT %s scalar16=%d raw=%dx%d active=%dx%d rowBytes=%llu rawBytes=%llu copyBytes=%llu metaBytes=%llu planningPeak=%llu reason=%s\n",
        argv[i],int(layout->scalar16),layout->rawWidth,layout->rawHeight,layout->activeWidth,layout->activeHeight,
        (unsigned long long)layout->rowBytes,(unsigned long long)layout->rawAllocationBytes,(unsigned long long)layout->mosaicCopyBytes,
        (unsigned long long)layout->metadataBytes,(unsigned long long)layout->planningPeakBytes,layout->reason.c_str());
    DappleSession* session = dapple_session_open(argv[i], DAPPLE_QUALITY_FULL, 0);
    check(session != nullptr, "real public RAW FULL CAPI open"); if (!session) { std::fprintf(stderr, "%s\n", dapple_last_error()); continue; }
    auto store = std::dynamic_pointer_cast<eg::DeviceSourceStore>(session->store);
    const bool noCfa = session->source.meta.cfa == CfaKind::None;
    if (store) {
      check(session->source.linear.empty() && session->lazyOpen, "real Bayer/XTrans FULL path publishes device source, no fake CPU shape");
      auto counts = store->transfers(); DappleImage image{};
      DappleFrameRequest request{}; request.size = sizeof request; request.long_edge = 640;
      const auto framesBefore = engine::gpuCounters().frames;
      const auto rendered = dapple_session_render_frame(session, "{}", nullptr, &request, &image, nullptr);
      if (rendered != DAPPLE_OK) std::fprintf(stderr, "FILE frame failed %s: %s\n", argv[i], dapple_last_error());
      check(rendered == DAPPLE_OK, "real FULL RAW to interactive CAPI frame entry");
      check(image.rgba && std::max(image.width, image.height) == 640, "CAPI frame requested output extent");
      check(engine::gpuCounters().frames == framesBefore + 1, "real CAPI frame actually executed on GPU");
      check(counts->guideReadbacks > 0 && counts->finalReadbacks == 1, "resident frame consumed bounded guides and produced exactly one final readback");
      check(counts->hostMaterializations == 0 && counts->sourceReadbacks == 0 && counts->sourceUploads == 0, "real CAPI uses resident RGB without full host roundtrip");
      check(session->source.linear.empty() && session->lazyOpen, "CAPI frame retains lazy full source");
      auto context = eg::sharedContext(); auto lease = store->deviceImage();
      const void* device = nullptr;
      if (context) { eg::DeviceTurn turn(context->gate(), eg::DeviceGate::Prio::Background, "CAPI resident identity"); device = &context->core().dev(); }
      check(context && lease && lease->context == context && lease->epoch == context->epoch() &&
            dm::gpuBackend()->deviceIdentityForTest() == device, "real CAPI source and renderer share the same current Context and actual HAL device");
      char* json = dapple_session_info_json(session); std::printf("FILE %s %s\n", argv[i], json ? json : ""); dapple_free_string(json);
      // Compare against the ordinary, fully materialized frame path of this
      // same session. Its own requested-size source/proxy preparation remains
      // independent of the new resident guide implementation.
      const auto originalStore = session->store;
      const auto originalLease = originalStore->deviceImage();
      const auto readyFrames = engine::gpuCounters().frames;
      const bool materialized = capi::ensureSource(session);
      check(materialized && !session->lazyOpen && !session->source.linear.empty() &&
            session->store == originalStore && session->store->deviceImage() == originalLease &&
            session->source.linear.width == originalStore->width() && session->source.linear.height == originalStore->height(),
            "explicit readiness preserves the source store and lease while preparing genuine full host pixels");
      check(counts->hostMaterializations == 1, "only the explicit reference transition materializes full RGB once");
      const auto explicitReadbacks=counts->sourceReadbacks.load();
      DappleImage legacy{};
      const auto referenceStatus = dapple_session_render_frame(session, "{}", nullptr, &request, &legacy, nullptr);
      check(engine::gpuCounters().frames == readyFrames + 1 && counts->sourceUploads == 0 && counts->sourceReadbacks == explicitReadbacks,
            "frame after explicit readiness retains GPU source without full reupload");
      check(referenceStatus == DAPPLE_OK && legacy.rgba && image.rgba && legacy.width == image.width && legacy.height == image.height,
            "same real RAW ordinary frame reference has matching output extent");
      if (legacy.rgba && image.rgba && legacy.width == image.width && legacy.height == image.height) {
        const auto difference = gpu::compareRgba8(image.rgba, legacy.rgba, std::size_t(image.width) * image.height);
        std::printf("FILE_PARITY %s mean=%.12g p99=%.12g\n", argv[i], difference.mean, difference.p99);
        check(difference.mean <= .5 && difference.p99 <= 2.0, "real RAW resident frame retains existing ordinary frame GPU parity budget");
      } else check(false, "real RAW resident/reference pixel comparison is available");
      dapple_free_image(&legacy);
      dapple_free_image(&image);
      // The legacy render call is an export/stream workflow, separately tested;
      // it is not evidence that the interactive resident source was adopted.
      check(dappleTestFrame(session, "{}", nullptr, 640, &image) == DAPPLE_OK && image.rgba &&
            std::max(image.width, image.height) == 640, "legacy export entry remains independently usable");
      dapple_free_image(&image);
    }else{
      std::printf("FILE capability fallback cfa=%d noCFA=%d source=%s\n",int(session->source.meta.cfa),int(noCfa),argv[i]);
      DappleFrameRequest request{};request.size=sizeof request;request.long_edge=640;DappleImage actual{},reference{};
      const auto before=engine::gpuCounters().frames;
      check(dapple_session_render_frame(session,"{}",nullptr,&request,&actual,nullptr)==DAPPLE_OK&&actual.rgba,
        "no-CFA or legacy capability fallback still reaches the actual public frame entry");
      check(actual.rgba&&std::max(actual.width,actual.height)==640,"fallback public frame keeps requested dimensions");
      check(engine::gpuCounters().frames==before+1,"fallback source uses the existing runtime GPU renderer");
      // Same decoded source, explicit original CPU renderer oracle. This does
      // not claim that the format's unpack/color decoder itself is GPU work.
      dapple_gpu_set_enabled(0);
      const auto status=dapple_session_render_frame(session,"{}",nullptr,&request,&reference,nullptr);
      dapple_gpu_set_enabled(1);
      check(status==DAPPLE_OK&&reference.rgba&&actual.width==reference.width&&actual.height==reference.height,
        "fallback source remains usable by the ordinary CPU frame reference");
      if(actual.rgba&&reference.rgba&&actual.width==reference.width&&actual.height==reference.height){
        const auto difference=gpu::compareRgba8(actual.rgba,reference.rgba,std::size_t(actual.width)*actual.height);
        std::printf("FILE_FALLBACK_RGBA %s mean=%.12g p99=%.12g max=%.12g\n",argv[i],difference.mean,difference.p99,difference.max);
        check(difference.mean<=.5&&difference.p99<=2,"actual fallback frame preserves existing CPU/GPU RGBA parity limits");
      }
      char* json=dapple_session_info_json(session);std::printf("FILE %s %s\n",argv[i],json?json:"");dapple_free_string(json);
      dapple_free_image(&actual);dapple_free_image(&reference);
    }
    dapple_session_close(session);
    auto* reduced = dapple_session_open(argv[i], DAPPLE_QUALITY_FULL, 512);
    check(reduced != nullptr, "bounded FULL legacy open");
    if (reduced) {
      check(!std::dynamic_pointer_cast<eg::DeviceSourceStore>(reduced->store), "bounded FULL open does not silently become natural-size device source");
      DappleImage image{};
      check(dappleTestFrame(reduced, "{}", nullptr, 0, &image) == DAPPLE_OK && std::max(image.width, image.height) == 512,
            "FULL longEdge512 keeps original rq0 output extent");
      dapple_free_image(&image); dapple_session_close(reduced);
    }
  }
}
}

int main(int argc, char** argv) {
  environment("DAPPLE_GPU_WARM_OFF", "1");
  eg::setRuntimeEnabled(1); eg::installProvider(); dm::installGpuBackend();
  std::string why; auto context = eg::sharedContext(&why);
  if (!context) { std::printf("GPU unavailable: %s\n", why.c_str()); return 77; }
  if(argc>1&&std::strcmp(argv[1],"--readiness-only")==0)genericReadiness(context);
  else if(argc>1&&std::strcmp(argv[1],"--files-only")==0)fileTests(argc-1,argv+1);
  else {canonicalTests(context); contractTests(context); targetTests(context); lifetimeTest(context); genericReadiness(context); fileTests(argc, argv);}
  dm::gpuBackend()->trim();
  std::printf("%d checks, %d failures\n", checks, failures);
  return failures ? 1 : 0;
}
