// Standalone static CAPI + core + GPU executable. Import the existing scene
// generators and quality metrics verbatim, without invoking the old test main.
#define main legacy_merge_suite_main
#include "../../merge_tests.cpp"
#undef main

#include "capi/session.h"
#include "engine/exec/gpu_executor.h"
#include "engine/nodes/merge/merge_gpu.h"
#include "engine/nodes/merge/hdr_gpu.h"
#include "engine/nodes/merge/source_gpu.h"
#include "engine/exec/gpu_runtime.h"
#include "src/support/json_lite.h"
#include "parity.h"

namespace {
using Session = std::unique_ptr<DappleSession, decltype(&dapple_session_close)>;
struct Frame {
  DappleImage value{};
  ~Frame() { dapple_free_image(&value); }
};
bool render(DappleSession* session, Frame& output) {
  DappleFrameRequest request{};
  request.size = sizeof request;
  request.long_edge = 384;
  auto before = engine::gpuCounters().frames;
  auto status = dapple_session_render_frame(session, "{}", nullptr, &request, &output.value, nullptr);
  CHECK(status == DAPPLE_OK && output.value.rgba);
  CHECK(engine::gpuCounters().frames == before + 1);
  return status == DAPPLE_OK && output.value.rgba;
}
void compareFrames(const Frame& a, const Frame& b) {
  CHECK(a.value.width == b.value.width && a.value.height == b.value.height);
  if (a.value.width != b.value.width || a.value.height != b.value.height) return;
  auto diff = gpu::compareRgba8(a.value.rgba, b.value.rgba, std::size_t(a.value.width) * a.value.height);
  std::printf("MERGE_RGBA mean=%.12g p99=%.12g max=%.12g\n", diff.mean, diff.p99, diff.max);
  CHECK(diff.mean <= .5 && diff.p99 <= 2);
}

void compareLinear(const ImageF& a, const ImageF& b, bool fusion) {
  CHECK(a.width == b.width && a.height == b.height && a.data.size() == b.data.size());
  if (a.data.size() != b.data.size()) return;
  double peak = 0, sum = 0, gammaError = 0;
  std::size_t worst = 0, overGate = 0;
  for (std::size_t i = 0; i < a.data.size(); ++i) {
    if (!std::isfinite(a.data[i]) || !std::isfinite(b.data[i])) {
      CHECK(false);
      return;
    }
    double d = double(a.data[i]) - b.data[i];
    if (std::abs(d) > peak) {
      peak = std::abs(d);
      worst = i;
    }
    if (std::abs(d) > 2e-6)
      ++overGate;
    sum += d * d;
    gammaError +=
        std::abs(std::pow(std::clamp(a.data[i], 0.f, 1.f), 1. / 2.2) - std::pow(std::clamp(b.data[i], 0.f, 1.f), 1. / 2.2));
  }
  std::printf("MERGE_FLOAT %dx%d max=%.12g rms=%.12g gammaMAE=%.12g\n", a.width, a.height, peak, std::sqrt(sum / a.data.size()),
              gammaError / a.data.size());
  if (fusion && !a.data.empty())
    std::printf("MERTENS_PEAK x=%zu y=%zu ch=%zu actual=%.12g reference=%.12g aboveGate=%zu/%zu\n", (worst / 3) % a.width,
                (worst / 3) / a.width, worst % 3, double(a.data[worst]), double(b.data[worst]), overGate, a.data.size());
  if (fusion)
    CHECK(peak <= 2e-6);  // Original testJpegHdrReference full-float envelope.
}

template <class Oracle, class Quality>
void consumer(const fs::path& dir, const char* label, const char* kind, const char* options, const std::vector<fs::path>& paths,
              bool scene, Oracle oracle, Quality quality) {
  std::vector<std::string> names;
  std::vector<const char*> ptrs;
  for (const auto& p : paths) names.push_back(pathToUtf8(p));
  for (const auto& s : names) ptrs.push_back(s.c_str());
  ProgressLog progress;
  char* rawReport = nullptr;
  cv::setRNGSeed(20261129);
  auto start = std::chrono::steady_clock::now();
  auto before = engine::gpu::merge::counters();
  Session session(
      dapple_session_open_merged(ptrs.data(), int(paths.size()), kind, options, progressCb, &progress, nullptr, &rawReport),
      dapple_session_close);
  std::unique_ptr<char, decltype(&dapple_free_string)> owner(rawReport, dapple_free_string);
  std::printf("MERGE_CONSUMER %s %.4fs report=%s error=%s\n", label,
              std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count(), rawReport ? rawReport : "",
              dapple_last_error());
  CHECK(session && rawReport);
  if (!session || !rawReport) return;
  auto after = engine::gpu::merge::counters();
  CHECK(after.passes > before.passes && after.submits > before.submits);
  const std::string report(rawReport);
  CHECK(progress.monotonic && progress.last > .99f);
  for (const auto& p : paths) CHECK(report.find(pathToUtf8(p.filename())) != std::string::npos);
  if (std::string(kind) == "hdr") {
    CHECK(jsonlite::number(report, "base", -1) == 1);
    CHECK(jsonlite::boolean(report, "fusion", scene) == !scene);
  } else {
    CHECK(jsonlite::number(report, "framesUsed", 0) == double(paths.size()));
    CHECK(report.find("\"used\":[0,1,2]") != std::string::npos);
  }
  auto store = session->store;
  CHECK(store && session->storeSourcePending && session->deviceSourceBacked && session->source.linear.empty());
  if (!store) return;
  auto lease = store->deviceImage();
  auto counts = session->sourceTransfers;
  CHECK(lease && counts && store->transfers() == counts);
  if (!lease || !counts) return;
  CHECK(lease->completed->load() && lease->sceneReferred == scene && store->sceneReferred() == scene &&
        session->source.sceneReferred == scene);
  CHECK(store->width() == lease->width && store->height() == lease->height);
  CHECK(counts->hostMaterializations == 0 && counts->sourceReadbacks == 0 && counts->spillWrites == 0);
  const auto uploads = counts->sourceUploads.load();
  const auto mosaics = counts->mosaicUploads.load();
  const auto frameReads = counts->finalReadbacks.load();
  Frame initial, again;
  if (!render(session.get(), initial)) return;
  CHECK(counts->finalReadbacks == frameReads + 1);
  const auto file = dir / (std::string(label) + "-archive.dng");
  const auto archive = counts->archiveReadbacks.load();
  const auto bytes = counts->archiveReadbackBytes.load();
  CHECK(dapple_session_save_linear(session.get(), pathToUtf8(file).c_str(), "dng") == DAPPLE_OK && fs::exists(file));
  CHECK(counts->archiveReadbacks > archive && counts->archiveReadbackBytes > bytes);
  CHECK(capi::sourceStoreShared(session.get()) == store && store->deviceImage() == lease && session->source.linear.empty());
  if (!render(session.get(), again)) return;
  CHECK(counts->finalReadbacks == frameReads + 2 && counts->sourceUploads == uploads && counts->mosaicUploads == mosaics);
  CHECK(counts->sourceReadbacks == 0 && counts->hostMaterializations == 0 && store->deviceImage() == lease);
  compareFrames(initial, again);
  cv::setRNGSeed(20261129);
  auto cpu = oracle();
  CHECK(cpu.has_value());
  if (!cpu) return;
  CHECK(cpu->image.sceneReferred == scene && cpu->image.linear.width == store->width() &&
        cpu->image.linear.height == store->height());
  CHECK(capi::ensureSource(session.get()));
  CHECK(counts->hostMaterializations == 1 && store->deviceImage() == lease);
  const auto& actual = session->source.linear;
  if (actual.empty()) return;
  compareLinear(actual, cpu->image.linear, !scene && !jsonlite::boolean(options,"align",true));
  quality(actual, cpu->report, report);
  Session reference(new DappleSession, dapple_session_close);
  reference->source = std::move(cpu->image);
  reference->cameraOwned = effectiveCamera(capi::cameras(), reference->source.meta);
  reference->camera = &reference->cameraOwned;
  Frame expected;
  if (render(reference.get(), expected)) compareFrames(initial, expected);
}

// Prepare fixed geometry once, then feed identical RGB into both complete
// fusion implementations. Registration/warping have separate quality gates.
void fixedGeometryFusion(const std::vector<fs::path>& files) {
  namespace m=engine::gpu::merge;
  auto registry=DecoderRegistry::withBuiltins();
  std::vector<std::shared_ptr<SourceImage>> decoded;
  for(const auto& file:files) {
    auto codec=registry.find(file); CHECK(codec); if(!codec)return;
    auto result=codec->decode(file,DecodeOptions{DecodeQuality::Full});
    CHECK(result.has_value());if(!result)return;
    decoded.push_back(std::make_shared<SourceImage>(std::move(*result)));
  }
  const int w=decoded[1]->linear.width,h=decoded[1]->linear.height;
  std::vector<mergeutil::HdrFrame> frames;
  std::vector<SourceImage> prewarped;
  for(std::size_t i=0;i<decoded.size();++i) {
    mergeutil::Source source;
    source.host=decoded[i];source.metadata=decoded[i]->meta;source.sceneReferred=false;
    source.pixels=engine::gpu::hostWindowSource(decoded[i]);
    mergeutil::HdrFrame frame{source,w,h,{}};
    auto image=*decoded[i]; image.sceneReferred=false;
    if(i!=1) {
      const double sign=i==0?1.:-1.;
      frame.warp=mergeutil::HdrHomography{1.0002,.00031,sign*3.981,-.00017,.99991,sign*-1.953,
                                          sign*.0000013,sign*-.0000071,1.};
      cv::Mat linear(h,w,CV_32FC3,decoded[i]->linear.data.data()),warped,mask;
      cv::Mat H(3,3,CV_64F,frame.warp->data());
      cv::warpPerspective(linear,warped,H,{w,h},cv::INTER_LANCZOS4|cv::WARP_INVERSE_MAP,cv::BORDER_CONSTANT);
      cv::max(warped,0,warped);
      cv::Mat ones(h,w,CV_8U,cv::Scalar(255));
      cv::warpPerspective(ones,mask,H,{w,h},cv::INTER_LINEAR|cv::WARP_INVERSE_MAP,cv::BORDER_CONSTANT);
      cv::erode(mask,mask,cv::Mat(),cv::Point(-1,-1),2);
      cv::Mat base(h,w,CV_32FC3,decoded[1]->linear.data.data());
      base.copyTo(warped,mask!=255);
      std::copy_n(warped.ptr<float>(),image.linear.data.size(),image.linear.data.begin());
    }
    // Geometry is prepared once and shared verbatim by both fusion executors.
    // Independent GPU warping/registration is covered by the end-to-end gates.
    auto aligned=std::make_shared<SourceImage>(image);
    source.host=aligned;source.metadata=aligned->meta;
    source.pixels=engine::gpu::hostWindowSource(aligned);
    frames.push_back({std::move(source),w,h,{}});prewarped.push_back(std::move(image));
  }
  HdrOptions options;options.align=false;options.baseIndex=1;options.deghost=Deghost::Off;
  auto cpu=mergeHdrImages(prewarped,options);CHECK(cpu.has_value());if(!cpu)return;
  auto pixels=m::makeHdrPixels({});CHECK(bool(pixels));if(!pixels)return;
  bool fused=false;
#if defined(__aarch64__) || defined(_M_ARM64)
  fused=true;
#elif defined(CV_CPU_AVX2) && defined(CV_CPU_FMA3)
  fused=cv::checkHardwareSupport(CV_CPU_AVX2)&&cv::checkHardwareSupport(CV_CPU_FMA3);
#endif
  pixels->begin(frames[1],1,false,true,fused);
  for(const auto& frame:frames)pixels->mertens(frame,true);
  for(const auto& frame:frames)pixels->mertens(frame,false);
  double maximum=0;auto result=pixels->finish(maximum);
  auto actual=result.pixels->materializeHost();CHECK(actual.has_value());if(!actual)return;
  std::puts("FIXED_GEOMETRY_FUSION");
  compareLinear((*actual)->linear,cpu->image.linear,true);
}
void registrationQuality(const fs::path&) {
  auto inputs=makeHdrCase(proceduralScene(640,480),false,19);
  std::vector<mergeutil::Source> sources;
  for(auto& frame:inputs.frames) {
    frame.sceneReferred=false;frame.meta.iso=0;frame.meta.aperture=0;frame.meta.shutterSeconds=0;
    auto host=std::make_shared<SourceImage>(frame);
    sources.push_back({engine::gpu::hostWindowSource(host),host->meta,false,host});
  }
  HdrOptions options;options.baseIndex=1;options.align=true;
  engine::gpu::merge::installHdrBackend();
  auto result=mergeutil::mergeHdrSources(sources,options,{});CHECK(result.has_value());if(!result)return;
  CHECK(bool(result->source.pixels->deviceImage()));
  for(int i:{0,2}) {
    const auto& frame=result->report.frames[i];const auto truth=expectedShift(inputs.M[i],640,480);
    std::printf("REGISTRATION frame=%d score=%.12g shift=%.12g truth=%.12g\n",i,frame.alignScore,frame.shiftPx,truth);
    CHECK(frame.aligned);CHECK(frame.alignScore>=.3);CHECK(std::abs(frame.shiftPx-truth)<.5);
  }
}
void hdrConsumers(const fs::path& dir) {
  HdrCase inputs = makeHdrCase(proceduralScene(960, 720), true, 11);
  for (bool fusion : {false, true}) {
    std::vector<fs::path> files;
    for (std::size_t i = 0; i < inputs.frames.size(); ++i) {
      auto p = dir / ("input-" + std::to_string(i) + (fusion ? ".jpg" : ".dng"));
      if (fusion)
        saveGamma(inputs.frames[i].linear, p);
      else
        CHECK(writeLinearDng(inputs.frames[i], p, 1.f).has_value());
      files.push_back(p);
    }
    if(fusion) fixedGeometryFusion(files);
    HdrOptions options;
    options.baseIndex = 1;
    options.align = true;
    options.quality = DecodeQuality::Full;
    options.deghost = Deghost::Mid;
    for (int pass = 0; pass < (fusion ? 2 : 1); ++pass) {
      options.align = pass == 0;
      const char* label = fusion ? (options.align ? "mertens" : "mertens-no-align") : "linear";
      const char* recipe = options.align ? R"({"base":1,"align":true,"quality":"full","deghost":"mid"})"
                                         : R"({"base":1,"align":false,"quality":"full","deghost":"mid"})";
      consumer(
          dir, label, "hdr", recipe, files, !fusion, [&] { return mergeHdr(files, options); },
          [&](const ImageF& actual, const HdrReport& report, const std::string&) {
            CHECK(report.frames.size() == files.size() && report.exposureFusion == fusion);
            for (std::size_t i = 0; i < report.frames.size(); ++i) {
              const auto& f = report.frames[i];
              std::printf(
                  "CPU_HDR_FRAME mode=%s frame=%zu method=%.17g aligned=%d score=%.17g shift=%.17g evUsed=%.17g evExif=%.17g "
                  "ghost=%.17g\n",
                  label, i, double(f.alignMethod), int(f.aligned), f.alignScore, f.shiftPx, f.evUsed, f.evExif, f.ghostFraction);
            }
            CHECK(actual.width == 960 && actual.height == 720);
            if (!fusion) {
              const auto stats = scoreHdr(inputs, actual);
              CHECK_LT(stats.mid, .12);
              CHECK_LT(stats.patch, .12);
              if (stats.nH > 500) {
                CHECK_LT(stats.highlight, .2);
                CHECK_LT(stats.highlight * 2., stats.baseHighlight);
              }
              if (stats.nS > 500)
                CHECK_LT(stats.shadow, stats.baseShadow * .95);
            }
          });
    }
  }
}
void panoConsumer(const fs::path& dir) {
  bool real = false;
  auto world = loadPanoScene(3900, real);
  if (world.height > world.width) {
    ImageF rotated(world.height, world.width);
    for (int y = 0; y < world.height; ++y)
      for (int x = 0; x < world.width; ++x) std::copy_n(world.row(y) + 3 * x, 3, rotated.row(world.width - 1 - x) + 3 * y);
    world = std::move(rotated);
  }
  const std::vector<Cam> cameras{{-12, .5, .3}, {0, -.4, -.2}, {12, .4, .4}};
  const int w = 1200, h = 800;
  const double hfov = 40;
  auto data = makePanoCase(world, w, h, hfov, cameras, true);
  std::vector<fs::path> files;
  for (std::size_t i = 0; i < data.frames.size(); ++i) {
    auto path = dir / ("view-" + std::to_string(i) + ".dng");
    CHECK(writeLinearDng(data.frames[i], path, 1.f).has_value());
    files.push_back(path);
  }
  PanoOptions opt;
  opt.projection = PanoProjection::Spherical;
  opt.crop = false;
  opt.fill = false;
  opt.quality = DecodeQuality::Full;
  consumer(
      dir, "pano", "pano", R"({"projection":"sph","crop":false,"fill":false,"quality":"full"})", files, true,
      [&] { return stitchPanorama(files, opt); },
      [&](const ImageF& actual, const PanoReport& cpu, const std::string& report) {
        CHECK(checkPanoMapping(cpu, cameras.size()));
        CHECK(cpu.frames.size() == 3 && cpu.usedIndices == std::vector<int>({0, 1, 2}));
        if (cpu.frames.size() != 3) return;
        const auto focal = jsonlite::number(report, "focalPx", 0), yaw = jsonlite::number(report, "yaw", 1e6);
        CHECK_LT(std::abs(yaw), 1e-6);
        const double reg = std::min(1., std::sqrt(.6e6 / (w * h))), native = focal / reg;
        CHECK_LT(std::abs(native / ((w * .5) / std::tan(hfov * .5 * CV_PI / 180)) - 1), .025);
        const double scale = native * CV_PI / 180 / (double(world.width) / data.worldAngle);
        if (!(scale > 0)) {
          CHECK(false);
          return;
        }
        cv::Mat reference, refGray, gray;
        cv::resize(cv::Mat(world.height, world.width, CV_32FC3, world.data.data()), reference, {}, scale, scale,
                   scale < 1 ? cv::INTER_AREA : cv::INTER_CUBIC);
        cv::cvtColor(reference, refGray, cv::COLOR_RGB2GRAY);
        cv::cvtColor(cv::Mat(actual.height, actual.width, CV_32FC3, const_cast<float*>(actual.data.data())), gray,
                     cv::COLOR_RGB2GRAY);
        cv::Rect patch(actual.width / 5, 0, actual.width * 6 / 10, std::min(actual.height * 4 / 10, reference.rows - 20));
        patch.y = (actual.height - patch.height) / 2;
        cv::Mat scores;
        cv::matchTemplate(refGray, gray(patch), scores, cv::TM_CCOEFF_NORMED);
        cv::Point best;
        double ncc;
        cv::minMaxLoc(scores, nullptr, &ncc, nullptr, &best);
        CHECK(ncc > .85);
        // sub-pixel refinement via parabola on the correlation peak
        auto at = [&](int x, int y) {
          return double(scores.at<float>(std::clamp(y, 0, scores.rows - 1), std::clamp(x, 0, scores.cols - 1)));
        };
        const double sx = 0.5 * (at(best.x - 1, best.y) - at(best.x + 1, best.y)) /
                          (at(best.x - 1, best.y) - 2 * at(best.x, best.y) + at(best.x + 1, best.y) + 1e-12);
        const double sy = 0.5 * (at(best.x, best.y - 1) - at(best.x, best.y + 1)) /
                          (at(best.x, best.y - 1) - 2 * at(best.x, best.y) + at(best.x, best.y + 1) + 1e-12);
        const double offx = best.x + sx - patch.x, offy = best.y + sy - patch.y;
        std::printf("    ground-truth match: NCC %.4f  pano->world offset (%.2f, %.2f)  scale %.4f\n", ncc, offx, offy, scale);
        CHECK(ncc > 0.85);  // NCC against the known world; scene dependent (0.90 on the rawsamples ILCE-7M4 frame)

        // error map with the known alignment (integer offset), in gamma space
        const int ox = int(std::lround(offx)), oy = int(std::lround(offy));
        std::vector<double> colErr(actual.width, 0), colN(actual.width, 0);
        double eAll = 0, nAll = 0;
        for (int y = 0; y < actual.height; ++y)
          for (int x = 0; x < actual.width; ++x) {
            const int wx = x + ox, wy = y + oy;
            const float* p = actual.row(y) + 3 * x;
            if (wx < 0 || wy < 0 || wx >= reference.cols || wy >= reference.rows) continue;
            if (p[0] + p[1] + p[2] <= 0.f) continue;  // outside the stitched area
            const float* q = reference.ptr<float>(wy) + 3 * wx;
            double e = 0;
            for (int ch = 0; ch < 3; ++ch)
              e += std::fabs(std::pow(std::clamp(p[ch], 0.f, 1.f), 1 / 2.2f) - std::pow(std::clamp(q[ch], 0.f, 1.f), 1 / 2.2f));
            e /= 3;
            colErr[x] += e;
            colN[x] += 1;
            eAll += e;
            nAll += 1;
          }
        // coverage: how many frames cover a column (from the known geometry): lon of column -> yaw ranges
        // pano x = native * lon(rad) + const; the world x of column = x + ox -> lon = (wx - world_cx) / scale_ppd
        const double pxPerDeg = native * CV_PI / 180.0;
        auto lonOfColumn = [&](int x) { return ((x + ox) - reference.cols * 0.5) / pxPerDeg; };
        double eOv = 0, nOv = 0, eSingle = 0, nSingle = 0;
        for (int x = 0; x < actual.width; ++x) {
          if (colN[x] < 50) continue;
          const double lon = lonOfColumn(x);
          int cover = 0;
          for (int index : cpu.usedIndices)
            if (std::fabs(lon - cameras[index].yaw) < hfov * 0.5 - 2.5) ++cover;
          if (cover >= 2) {
            eOv += colErr[x];
            nOv += colN[x];
          } else if (cover == 1) {
            eSingle += colErr[x];
            nSingle += colN[x];
          }
        }
        const double mAll = nAll ? eAll / nAll : 1, mOv = nOv ? eOv / nOv : 1, mSingle = nSingle ? eSingle / nSingle : 1;
        std::printf(
            "    mean |error| (gamma domain, 0..1): all %.4f  single-coverage %.4f  overlaps(seams) %.4f  -> overlap/single "
            "%.2f\n",
            mAll, mSingle, mOv, mOv / std::max(1e-9, mSingle));
        CHECK_LT(mAll, 0.03);
        CHECK_LT(mOv / std::max(1e-9, mSingle), 1.6);
      });
}
}  // namespace
int main(int argc, char** argv) {
  const auto dir = (argc > 1 ? fs::path(argv[1]) : outDir()) /
                   ("gpu-consumers-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
  fs::create_directories(dir);
  CHECK(dapple_gpu_set_enabled(1) == 1);
  try {
    registrationQuality(dir);
    if(argc>2&&std::string(argv[2])=="--registration"){dapple_memory_trim(2);std::printf("REGISTRATION %d checks %d failures\n",g_checks,g_failures);return g_failures?1:0;}
    hdrConsumers(dir);
    panoConsumer(dir);
  } catch (const std::exception& e) {
    std::fprintf(stderr, "MERGE_CONSUMER exception: %s\n", e.what());
    ++g_failures;
  }
  dapple_memory_trim(2);
  std::printf("MERGE_CONSUMERS %d checks %d failures\n", g_checks, g_failures);
  return g_failures ? 1 : 0;
}
