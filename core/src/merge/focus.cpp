// Streaming local-focus fusion in linear ProPhoto. Only the sharpness/registration guide is
// nonlinear gray; RGB Laplacian bands retain negative gamut coordinates and RAW headroom.
#include "dapple/merge.h"
#include "src/support/file_util.h"
#include "merge_internal.h"
#include "merge_source.h"
#include <atomic>
#include "src/pipeline/frame_prefetch.h"
#include "src/pipeline/export_stream.h"

#include <cmath>
#include <limits>
#include <stdexcept>

#ifdef DAPPLE_HAVE_OPENCV
#include <opencv2/imgproc.hpp>
#include <opencv2/video/tracking.hpp>
#endif

namespace dapple {
namespace {
using Clock = std::chrono::steady_clock;
using Loader = std::function<Result<SourceImage>(int)>;
using Estimator = std::function<std::size_t(int)>;
std::atomic<mergeutil::FocusImageOpsFactory> imageOpsFactory{nullptr};
struct FocusWork { SourceImage image; FocusReport report; mergeutil::Source device; };
// These failures originate and are caught in this translation unit; they do not depend on
// std::runtime_error RTTI crossing a statically linked Android C++ runtime boundary.
struct FocusCancelled {};
struct FocusFailure { std::string message; };

void check(const MergeControl& ctl) { if (ctl.cancelled()) throw FocusCancelled{}; }

#ifdef DAPPLE_HAVE_OPENCV
void stage(const MergeControl& ctl, float fraction, const char* name) { ctl.report(fraction, name); check(ctl); }
void validate(const SourceImage& image) {
  const auto& im = image.linear;
  if (im.width < 2 || im.height < 2 || im.data.size() != std::size_t(im.width) * std::size_t(im.height) * 3)
    throw FocusFailure{"Focus input has invalid dimensions or pixel storage"};
  for (float v : im.data) if (!std::isfinite(v)) throw FocusFailure{"Focus input contains non-finite colors"};
}

cv::Mat gray(const ImageF& image) {
  cv::Mat out(image.height, image.width, CV_32F);
  parallelRows(image.height, [&](int y) {
    const float* s = image.row(y);
    float* d = out.ptr<float>(y);
    for (int x = 0; x < image.width; ++x) {
      const double Y = .2880402 * s[3 * x] + .7118741 * s[3 * x + 1] + .0000857 * s[3 * x + 2];
      d[x] = float(std::log1p(std::max(0.0, Y)));
    }
  });
  return out;
}

cv::Mat registrationGray(const cv::Mat& full) {
  cv::Mat small;
  const double scale = std::min(1.0, 1024.0 / std::max(full.cols, full.rows));
  if (scale < 1) cv::resize(full, small, cv::Size(), scale, scale, cv::INTER_AREA);
  else small = full.clone();
  cv::GaussianBlur(small, small, cv::Size(5, 5), 1.0);
  return small;
}

cv::Mat align(const cv::Mat& base,const cv::Mat& frame,int w,int h,FocusFrameReport& report,
              const std::function<Result<double>(std::array<float,6>&)>& deviceSolve={}) {
  cv::Scalar meanA, stdA, meanB, stdB;
  cv::meanStdDev(base, meanA, stdA); cv::meanStdDev(frame, meanB, stdB);
  cv::Mat A = cv::Mat::eye(2, 3, CV_32F);
  if (cv::norm(base, frame, cv::NORM_INF) < 1e-6 || (stdA[0] < 1e-8 && stdB[0] < 1e-8)) return A;
  if (stdA[0] < 1e-8 || stdB[0] < 1e-8) throw FocusFailure{"one registration frame has no usable structure"};
  // Coarse-to-fine affine registration includes translation and focus-breathing scale.
  if(deviceSolve){
    std::array<float,6> matrix{1,0,0,0,1,0};
    auto score=deviceSolve(matrix);if(!score)throw FocusFailure{score.error().message};
    report.alignScore=*score;std::copy(matrix.begin(),matrix.end(),A.ptr<float>());
  }else{
  double previousScale = 1;
  for (double scale : {.25, .5, 1.0}) {
    if (std::min(base.cols, base.rows) * scale < 24) continue;
    cv::Mat a, b;
    cv::resize(base, a, cv::Size(), scale, scale, cv::INTER_AREA);
    cv::resize(frame, b, a.size(), 0, 0, cv::INTER_AREA);
    A.at<float>(0, 2) *= float(scale / previousScale);
    A.at<float>(1, 2) *= float(scale / previousScale);
    report.alignScore = cv::findTransformECC(a, b, A, cv::MOTION_AFFINE,
      cv::TermCriteria(cv::TermCriteria::COUNT | cv::TermCriteria::EPS, 100, 1e-6), cv::noArray(), 5);
    previousScale = scale;
  }
  if (previousScale != 1) {
    A.at<float>(0, 2) /= float(previousScale);
    A.at<float>(1, 2) /= float(previousScale);
  }
  }
  if (!cv::checkRange(A) || report.alignScore < .5) throw FocusFailure{"affine registration did not converge reliably"};
  const double det = A.at<float>(0, 0) * A.at<float>(1, 1) - A.at<float>(0, 1) * A.at<float>(1, 0);
  if (det < .64 || det > 1.44 || std::abs(A.at<float>(0, 1)) > .25 || std::abs(A.at<float>(1, 0)) > .25)
    throw FocusFailure{"affine registration has implausible scale/shear"};
  const double sx = double(w) / base.cols, sy = double(h) / base.rows;
  A.at<float>(0, 1) *= float(sx / sy); A.at<float>(1, 0) *= float(sy / sx);
  A.at<float>(0, 2) *= float(sx); A.at<float>(1, 2) *= float(sy);
  double shift = 0;
  for (const auto& p : {cv::Point2d(0, 0), cv::Point2d(w - 1, 0), cv::Point2d(0, h - 1), cv::Point2d(w - 1, h - 1)}) {
    const double x = A.at<float>(0, 0) * p.x + A.at<float>(0, 1) * p.y + A.at<float>(0, 2);
    const double y = A.at<float>(1, 0) * p.x + A.at<float>(1, 1) * p.y + A.at<float>(1, 2);
    shift += std::hypot(x - p.x, y - p.y) * .25;
  }
  if (shift > .25 * std::max(w, h)) throw FocusFailure{"affine registration exceeds a quarter of the canvas"};
  report.shiftPx = shift; report.aligned = shift > .02;
  return A;
}

cv::Mat sharpness(const cv::Mat& guide, bool base) {
  cv::Mat lap, dx, dy, gradient, energy;
  cv::Laplacian(guide, lap, CV_32F, 3);
  cv::Sobel(guide, dx, CV_32F, 1, 0, 3); cv::Sobel(guide, dy, CV_32F, 0, 1, 3);
  cv::magnitude(dx, dy, gradient);
  energy = cv::abs(lap) + gradient * .25f;
  cv::GaussianBlur(energy, energy, cv::Size(0, 0), 2.0);
  for (int y = 0; y < energy.rows; ++y) {
    float* p = energy.ptr<float>(y);
    for (int x = 0; x < energy.cols; ++x) {
      const double e = std::max(0.f, p[x]);
      const float weight = float(e * e * e * e);
      p[x] = base ? std::max(1e-30f, weight) : weight;
    }
  }
  return energy;
}

struct Accum { cv::Mat color, weight; };

// Accumulate without modifying source RGB; optionally release the consumed frame after level 0.
void accumulate(ImageF& frame, cv::Mat weights, cv::Mat valid, std::vector<Accum>& sum,
                const std::vector<cv::Size>& sizes, const MergeControl& ctl, bool consumePixels) {
  cv::Mat current = mergeutil::asMat(frame);
  for (std::size_t level = 0; level < sizes.size(); ++level) {
    check(ctl);
    cv::Mat next, expanded;
    if (level + 1 < sizes.size()) {
      cv::pyrDown(current, next, sizes[level + 1]);
      cv::pyrUp(next, expanded, current.size());
    }
    auto& dst = sum[level];
    for (int y = 0; y < current.rows; ++y) {
      if ((y & 63) == 0) check(ctl);
      const float* s = current.ptr<float>(y);
      const float* e = expanded.empty() ? nullptr : expanded.ptr<float>(y);
      const float* w = weights.ptr<float>(y);
      const float* m = valid.ptr<float>(y);
      float* d = dst.color.ptr<float>(y); float* den = dst.weight.ptr<float>(y);
      for (int x = 0; x < current.cols; ++x) {
        const float weight = w[x] * m[x];
        den[x] += weight;
        for (int c = 0; c < 3; ++c) {
          const int i = 3 * x + c;
          const float lap = e ? s[i] - e[i] : s[i];
          d[i] += weight * lap;
        }
      }
    }
    if (level + 1 < sizes.size()) {
      cv::Mat nextWeights, nextValid;
      cv::pyrDown(weights, nextWeights, sizes[level + 1]);
      cv::pyrDown(valid, nextValid, sizes[level + 1]);
      current = std::move(next); weights = std::move(nextWeights); valid = std::move(nextValid);
      if (level == 0 && consumePixels) frame = ImageF();
    }
  }
}

Result<FocusWork> engine(int count, const std::vector<std::string>& names, const Loader& load,
                           const FocusOptions& opt, const MergeControl& ctl, const Estimator& estimate,
                           mergeutil::FocusImageOps* imageOps, const std::vector<std::filesystem::path>* files,
                           const std::vector<mergeutil::Source>* sources) {
  if (count < 2) return fail("Focus stacking needs at least two frames");
  if (opt.baseIndex < -1 || opt.baseIndex >= count) return fail("Focus base index is outside the input list");
  if (opt.longEdge < 0) return fail("Focus longEdge must be non-negative");
  check(ctl);
  const int baseIndex = opt.baseIndex < 0 ? count / 2 : opt.baseIndex;
  stage(ctl, 0, "load");
  auto inputLoader=imageOps&&files?mergeutil::makeSourceLoader():nullptr;
  if (imageOps&&files&&!inputLoader) return fail("GPU merge input loader is unavailable");
  if(inputLoader)inputLoader->setConsumerReserve([&](int width,int height){return imageOps->inputReserve(width,height);});
  auto start = Clock::now();
  SourceImage base;
  mergeutil::Source baseDevice;
  auto loadDevice = [&](int i) -> Result<mergeutil::Source> {
    if(sources)return (*sources)[std::size_t(i)];
    DecodeOptions decode; decode.quality=opt.quality;decode.wantLongEdge=opt.longEdge;decode.computeExposureAnchor=i==baseIndex;
    auto prepared=inputLoader->prepare((*files)[std::size_t(i)],decode,ctl,false);
    if (!prepared) return std::unexpected(prepared.error());
    return inputLoader->complete(*prepared,decode,ctl);
  };
  auto prepareDevice = [&](int i) -> Result<mergeutil::PreparedInput> {
    DecodeOptions decode;decode.quality=opt.quality;decode.wantLongEdge=opt.longEdge;decode.computeExposureAnchor=i==baseIndex;
    return inputLoader->prepare((*files)[std::size_t(i)],decode,ctl,true);
  };
  if (imageOps) {
    auto loaded=loadDevice(baseIndex);if(!loaded)return std::unexpected(loaded.error());baseDevice=std::move(*loaded);
    if(!baseDevice.pixels||baseDevice.pixels->width()<2||baseDevice.pixels->height()<2)return fail("Focus input has invalid dimensions or pixel storage");
  } else {
    auto loaded=load(baseIndex);if(!loaded)return std::unexpected(loaded.error());base=std::move(*loaded);validate(base);
  }
  FocusWork result;
  auto& report = result.report;
  report.baseIndex = baseIndex; report.framesUsed = count;
  report.canvasWidth = imageOps?baseDevice.pixels->width():base.linear.width; report.canvasHeight = imageOps?baseDevice.pixels->height():base.linear.height;
  report.secLoad = mergeutil::secondsSince(start);
  report.frames.resize(count);
  for (int i = 0; i < count; ++i) report.frames[i].path = names[i];
  const int w = report.canvasWidth, h = report.canvasHeight;
  std::shared_ptr<const engine::DeviceImageLease> registrationLease,baseRegistrationLease;
  auto registrationOf = [&](const mergeutil::Source& source) -> Result<cv::Mat> {
    auto guide=imageOps->registration(source,ctl);if(!guide)return std::unexpected(guide.error());
    if(guide->width<=0||guide->height<=0||guide->pixels.size()!=std::size_t(guide->width)*guide->height)return fail("Focus registration guide is invalid");
    registrationLease=guide->device;
    return cv::Mat(guide->height,guide->width,CV_32F,guide->pixels.data()).clone();
  };
  cv::Mat baseGuide = imageOps ? cv::Mat() : gray(base.linear);
  cv::Mat registration;
  if(opt.align){
    if(imageOps){auto guide=registrationOf(baseDevice);if(!guide)return std::unexpected(guide.error());registration=std::move(*guide);baseRegistrationLease=registrationLease;}
    else registration=registrationGray(baseGuide);
  }
  std::vector<cv::Size> sizes{cv::Size(w, h)};
  while (std::min(sizes.back().width, sizes.back().height) > 24 && sizes.size() < 9)
    sizes.emplace_back((sizes.back().width + 1) / 2, (sizes.back().height + 1) / 2);
  std::vector<Accum> sums;
  if(imageOps){
    std::vector<std::pair<int,int>> extents;for(const auto size:sizes)extents.emplace_back(size.width,size.height);
    auto initialized=imageOps->initialize(baseDevice,extents,ctl);if(!initialized)return std::unexpected(initialized.error());
  } else for (const auto size : sizes) sums.push_back({cv::Mat::zeros(size, CV_32FC3), cv::Mat::zeros(size, CV_32F)});
  const std::size_t maxBytes = std::numeric_limits<std::size_t>::max();
  const bool pixelsKnown = std::size_t(w) <= maxBytes / std::size_t(h);
  const std::size_t pixels = pixelsKnown ? std::size_t(w) * std::size_t(h) : 0;
  const bool reserveKnown = pixelsKnown && pixels <= maxBytes / 28;
  const std::size_t foregroundReserve = reserveKnown ? pixels * 28 : 0;
  mergeutil::FramePrefetch prefetch(load, [&] { return ctl.cancelled(); }, {}, !imageOps && bool(estimate) && reserveKnown);
  mergeutil::BasicFramePrefetch<mergeutil::PreparedInput> devicePrefetch(prepareDevice,[&]{return ctl.cancelled();},{},imageOps&&files);
  auto queueNext = [&](int after) {
    if(imageOps){
      // Off bypasses even probe/admission, preserving the serial control.
      if(!devicePrefetch.enabled())return;
      int next=after+1;if(next==baseIndex)++next;if(next>=count)return;
      DecodeOptions decode;decode.quality=opt.quality;decode.wantLongEdge=opt.longEdge;decode.computeExposureAnchor=false;
      const auto peak=inputLoader->preparationPeak((*files)[std::size_t(next)],decode);
      if(peak)(void)devicePrefetch.queue(next,peak,imageOps->futureScratchReserve());
      return;
    }
    // Off and in-memory paths perform no speculative probe or admission work.
    if (!prefetch.enabled() || !estimate) return;
    int next = after + 1;
    if (next == baseIndex) ++next;
    if (next >= count) return;
    const std::size_t peak = estimate(next);
    if (peak) (void)prefetch.queue(next, peak, foregroundReserve);
  };
  stage(ctl, .08f, "merge");
  queueNext(-1);
  start = Clock::now();
  if(imageOps){auto accumulated=imageOps->accumulate(baseDevice,true,ctl);if(!accumulated)return std::unexpected(accumulated.error());}
  else accumulate(base.linear, sharpness(baseGuide, true), cv::Mat::ones(h, w, CV_32F), sums, sizes, ctl, false);
  baseGuide.release();
  report.secMerge += mergeutil::secondsSince(start);
  int done = 0;
  for (int i = 0; i < count; ++i) {
    if (i == baseIndex) continue;
    const float fraction = .12f + .72f * float(done) / float(count - 1);
    const float span = .72f / float(count - 1);
    stage(ctl, fraction, "load");
    start = Clock::now();
    const double workBefore = prefetch.stats().loaderWorkSeconds;
    SourceImage frame;mergeutil::Source frameDevice;
    if(imageOps){
      const double deviceWorkBefore=devicePrefetch.stats().loaderWorkSeconds;
      auto completionStart=start;
      if(devicePrefetch.enabled()){
        auto prepared=devicePrefetch.get(i);if(!prepared)return std::unexpected(prepared.error());completionStart=Clock::now();
        DecodeOptions decode;decode.quality=opt.quality;decode.wantLongEdge=opt.longEdge;decode.computeExposureAnchor=false;
        auto completed=inputLoader->complete(*prepared,decode,ctl);if(!completed)return std::unexpected(completed.error());frameDevice=std::move(*completed);
      }else{auto loaded=loadDevice(i);if(!loaded)return std::unexpected(loaded.error());frameDevice=std::move(*loaded);}
      if(!frameDevice.pixels||frameDevice.pixels->width()!=w||frameDevice.pixels->height()!=h)return fail("Focus inputs must have identical dimensions");
      if(frameDevice.sceneReferred!=baseDevice.sceneReferred)return fail("Focus inputs cannot mix scene-referred RAW and display-referred color");
      report.secLoad+=devicePrefetch.enabled()?devicePrefetch.stats().loaderWorkSeconds-deviceWorkBefore+mergeutil::secondsSince(completionStart):mergeutil::secondsSince(start);
    }else{
      auto loadedFrame = prefetch.enabled() ? prefetch.get(i) : load(i);
      const auto validationStart = prefetch.enabled() ? Clock::now() : start;
      if (!loadedFrame) return std::unexpected(loadedFrame.error());
      frame = std::move(*loadedFrame);validate(frame);
      if (frame.linear.width != w || frame.linear.height != h) return fail("Focus inputs must have identical dimensions");
      if (frame.sceneReferred != base.sceneReferred) return fail("Focus inputs cannot mix scene-referred RAW and display-referred color");
      report.secLoad += prefetch.enabled() ? prefetch.stats().loaderWorkSeconds - workBefore + mergeutil::secondsSince(validationStart)
                                           : mergeutil::secondsSince(start);
    }
    stage(ctl, fraction + span * .25f, "align");
    // Exact duplicate input contributes no information and must leave the base unchanged.
    bool duplicate=false;
    if(imageOps){auto same=imageOps->duplicate(frameDevice,ctl);if(!same)return std::unexpected(same.error());duplicate=*same;}
    else duplicate=cv::norm(mergeutil::asMat(base.linear),mergeutil::asMat(frame.linear),cv::NORM_INF)<1e-7;
    if(duplicate){++done;continue;}
    start = Clock::now();
    cv::Mat valid = imageOps?cv::Mat():cv::Mat::ones(h, w, CV_32F);
    queueNext(i);  // after align-stage cancellation, duplicate rejection, and validity allocation
    if (opt.align) {
      try {
        cv::Mat frameRegistration;
        if(imageOps){auto guide=registrationOf(frameDevice);if(!guide)return std::unexpected(guide.error());frameRegistration=std::move(*guide);}
        else frameRegistration=registrationGray(gray(frame.linear));
        std::function<Result<double>(std::array<float,6>&)> deviceSolve;
        if(imageOps&&baseRegistrationLease&&registrationLease&&mergeutil::deviceRegistrationAvailable())
          deviceSolve=[&](std::array<float,6>& affine){return mergeutil::registerAffine(baseRegistrationLease,registrationLease,affine,ctl);};
        const auto A=align(registration,frameRegistration,w,h,report.frames[i],deviceSolve);
        if (report.frames[i].aligned) {
          if(imageOps){
            std::array<float,6> inverse;for(int row=0;row<2;++row)for(int col=0;col<3;++col)inverse[std::size_t(row*3+col)]=A.at<float>(row,col);
            auto fraction=imageOps->align(frameDevice,inverse,ctl);if(!fraction)return std::unexpected(fraction.error());report.frames[i].validFraction=*fraction;
            if(report.frames[i].validFraction<.6)return fail("Focus alignment has too little valid overlap; use a tripod and disable alignment");
          }else{
          ImageF warpedImage(w, h);
          cv::Mat warped = mergeutil::asMat(warpedImage), mask;
          cv::warpAffine(mergeutil::asMat(frame.linear), warped, A, cv::Size(w, h), cv::INTER_LINEAR | cv::WARP_INVERSE_MAP, cv::BORDER_CONSTANT);
          cv::warpAffine(valid, mask, A, cv::Size(w, h), cv::INTER_LINEAR | cv::WARP_INVERSE_MAP, cv::BORDER_CONSTANT);
          cv::threshold(mask, mask, .999, 1, cv::THRESH_BINARY);
          cv::erode(mask, mask, cv::Mat::ones(3, 3, CV_8U));
          report.frames[i].validFraction = cv::mean(mask)[0];
          if (report.frames[i].validFraction < .6) return fail("Focus alignment has too little valid overlap; use a tripod and disable alignment");
          for (int y = 0; y < h; ++y) for (int x = 0; x < w; ++x)
            if (mask.at<float>(y, x) == 0) std::copy_n(base.linear.row(y) + 3 * x, 3, warped.ptr<float>(y) + 3 * x);
          frame.linear = std::move(warpedImage); valid = std::move(mask);
          }
        }
      } catch (const cv::Exception& e) {
        return fail("Could not align focus frame " + std::to_string(i) + ": " + e.what() + "; use a tripod and disable alignment");
      } catch (const FocusFailure& e) {
        return fail("Could not align focus frame " + std::to_string(i) + ": " + e.message + "; use a tripod and disable alignment");
      }
    }
    report.secAlign += mergeutil::secondsSince(start);
    stage(ctl, fraction + span * .5f, "merge");
    start = Clock::now();
    if(imageOps){auto accumulated=imageOps->accumulate(frameDevice,false,ctl);if(!accumulated)return std::unexpected(accumulated.error());}
    else {auto weights=sharpness(gray(frame.linear),false);weights=weights.mul(valid);accumulate(frame.linear,weights,valid,sums,sizes,ctl,true);}
    report.secMerge += mergeutil::secondsSince(start);
    ++done;
  }
  stage(ctl, .86f, "blend");
  start = Clock::now();
  cv::Mat rebuilt;
  for (int level = int(sizes.size()) - 1; level >= 0; --level) {
    if(imageOps){auto finished=imageOps->finishLevel(level,ctl);if(!finished)return std::unexpected(finished.error());}
    else {
    check(ctl);
    auto& sum = sums[std::size_t(level)];
    for (int y = 0; y < sum.color.rows; ++y) {
      float* p = sum.color.ptr<float>(y); const float* den = sum.weight.ptr<float>(y);
      for (int x = 0; x < sum.color.cols; ++x) {
        if (!(den[x] > 0) || !std::isfinite(den[x])) return fail("Focus weights are not finite and positive");
        for (int c = 0; c < 3; ++c) p[3 * x + c] /= den[x];
      }
    }
    if (rebuilt.empty()) rebuilt = std::move(sum.color);
    else {
      cv::Mat expanded;
      cv::pyrUp(rebuilt, expanded, sizes[std::size_t(level)]);
      cv::add(expanded, sum.color, expanded);
      rebuilt = std::move(expanded);
    }
    sum = Accum();
    }
    stage(ctl, .86f + .12f * float(sizes.size() - std::size_t(level)) / float(sizes.size()), "blend");
  }
  if(imageOps){auto finished=imageOps->finish(report.maxValue,ctl);if(!finished)return std::unexpected(finished.error());result.device=std::move(*finished);}
  else {
  result.image.meta = base.meta;
  result.image.sceneReferred = base.sceneReferred;
  result.image.linear = mergeutil::fromMat(rebuilt);
  for (float value : result.image.linear.data) {
    if (!std::isfinite(value)) return fail("Focus result contains non-finite colors");
    report.maxValue = std::max(report.maxValue, double(value));
  }
  }
  report.secMerge += mergeutil::secondsSince(start);
  stage(ctl, 1, "done");
  if (const char* timing = std::getenv("DAPPLE_PREFETCH_TIMING"); timing && std::strcmp(timing, "1") == 0) {
    const auto& s = imageOps?devicePrefetch.stats():prefetch.stats();
    std::fprintf(stderr, "dapple_prefetch prefetched=%llu sync=%llu budget=%llu slot=%llu launch=%llu work=%.6f block=%.6f\n",
                 static_cast<unsigned long long>(s.prefetched), static_cast<unsigned long long>(s.synchronous),
                 static_cast<unsigned long long>(s.budgetRejected), static_cast<unsigned long long>(s.slotBusy),
                 static_cast<unsigned long long>(s.launchRejected), s.loaderWorkSeconds, s.getBlockingSeconds);
  }
  return result;
}
#endif

Result<FocusWork> run(int count, const std::vector<std::string>& names, const Loader& loader,
                        const FocusOptions& options, const MergeControl& control, const Estimator& estimate = {},
                        mergeutil::FocusImageOps* imageOps=nullptr,const std::vector<std::filesystem::path>* files=nullptr,
                        const std::vector<mergeutil::Source>* sources=nullptr) {
#ifdef DAPPLE_HAVE_OPENCV
  try { return engine(count,names,loader,options,control,estimate,imageOps,files,sources); }
  catch (const FocusCancelled&) { return fail("cancelled"); }
  catch (const FocusFailure& e) { return fail(e.message); }
  catch (const cv::Exception& e) { return fail(std::string("OpenCV focus stacking failed: ") + e.what()); }
  catch (const std::exception& e) { return fail(std::string("Focus stacking failed: ") + e.what()); }
#else
  (void)count; (void)names; (void)loader; (void)options; (void)control; (void)estimate;
  return fail("Focus stacking is unavailable: this build has no OpenCV");
#endif
}
}  // namespace

Result<FocusResult> mergeFocus(const std::vector<std::filesystem::path>& files, const FocusOptions& options, const MergeControl& control) {
  std::vector<std::string> names;
  for (const auto& file : files) names.push_back(pathToUtf8(file));
  static const DecoderRegistry registry = DecoderRegistry::withBuiltins();
  const int baseIndex = options.baseIndex < 0 ? int(files.size()) / 2 : options.baseIndex;
  Loader loader = [&](int i) -> Result<SourceImage> {
    check(control);
    const auto* decoder = registry.find(files[std::size_t(i)]);
    if (!decoder) return fail("Unsupported focus input: " + names[std::size_t(i)]);
    DecodeOptions decode;
    decode.quality = options.quality; decode.wantLongEdge = options.longEdge;
    decode.computeExposureAnchor = i == baseIndex;
    auto result = decoder->decode(files[std::size_t(i)], decode);
    if (!result) return fail(names[std::size_t(i)] + ": " + result.error().message);
#ifdef DAPPLE_HAVE_OPENCV
    validate(*result);
#endif
    if (options.longEdge > 0) result->linear = resizeToLongEdge(result->linear, options.longEdge);
    return result;
  };
  Estimator estimate = [&](int i) -> std::size_t {
    try {
      const auto* decoder = registry.find(files[std::size_t(i)]);
      if (!decoder) return 0;
      const auto meta = decoder->probe(files[std::size_t(i)]);
      if (!meta || meta->sensorWidth <= 0 || meta->sensorHeight <= 0) return 0;
      const auto width = std::size_t(meta->sensorWidth), height = std::size_t(meta->sensorHeight);
      const auto limit = std::numeric_limits<std::size_t>::max();
      if (width > limit / height) return 0;
      const auto pixels = width * height;
      if (pixels > limit / 30 || double(pixels) * 30.0 >= double(limit)) return 0;
      return std::max(std::size_t(64) << 20, xstream::predictWholeDecodePeak(meta->sensorWidth, meta->sensorHeight));
    } catch (...) { return 0; }  // admission is advisory; original ordered loader reports any error
  };
  auto result=run(int(files.size()),names,loader,options,control,estimate);
  if(!result)return std::unexpected(result.error());
  return FocusResult{std::move(result->image),std::move(result->report)};
}

Result<FocusResult> mergeFocusImages(std::vector<SourceImage> frames, const FocusOptions& options, const MergeControl& control) {
  std::vector<std::string> names;
  for (std::size_t i = 0; i < frames.size(); ++i) names.push_back("frame" + std::to_string(i));
  Loader loader = [&](int i) -> Result<SourceImage> {
    SourceImage image = std::move(frames[std::size_t(i)]);
#ifdef DAPPLE_HAVE_OPENCV
    validate(image);
#endif
    if (options.longEdge > 0) image.linear = resizeToLongEdge(image.linear, options.longEdge);
    return image;
  };
  auto result=run(int(frames.size()),names,loader,options,control);
  if(!result)return std::unexpected(result.error());
  return FocusResult{std::move(result->image),std::move(result->report)};
}
namespace mergeutil {
void installFocusImageOpsFactory(FocusImageOpsFactory factory){imageOpsFactory.store(factory,std::memory_order_release);}
Result<SourceResult<FocusReport>> mergeFocusSource(const std::vector<std::filesystem::path>& files,const FocusOptions& options,const MergeControl& control){
  const auto factory=imageOpsFactory.load(std::memory_order_acquire);auto ops=factory?factory():nullptr;
  if(!ops){
    auto result=mergeFocus(files,options,control);if(!result)return std::unexpected(result.error());
    SourceResult<FocusReport> output;output.report=std::move(result->report);output.source.host=std::make_shared<SourceImage>(std::move(result->image));
    output.source.metadata=output.source.host->meta;output.source.sceneReferred=output.source.host->sceneReferred;
    output.source.pixels=std::make_shared<engine::MemorySourceStore>(output.source.host);return output;
  }
  std::vector<std::string> names;for(const auto& file:files)names.push_back(pathToUtf8(file));
  Loader noHost=[](int)->Result<SourceImage>{return fail("device focus unexpectedly requested a complete host input");};
  auto result=run(int(files.size()),names,noHost,options,control,{},ops.get(),&files);
  if(!result)return std::unexpected(result.error());
  return SourceResult<FocusReport>{std::move(result->device),std::move(result->report)};
}
Result<SourceResult<FocusReport>> mergeFocusSources(const std::vector<Source>& sources,const FocusOptions& options,const MergeControl& control){
  const auto factory=imageOpsFactory.load(std::memory_order_acquire);auto ops=factory?factory():nullptr;
  if(!ops)return fail("GPU focus source policy is unavailable");
  std::vector<std::string> names;for(std::size_t i=0;i<sources.size();++i)names.push_back("source:"+std::to_string(i));
  Loader noHost=[](int)->Result<SourceImage>{return fail("device focus unexpectedly requested a complete host input");};
  auto result=run(int(sources.size()),names,noHost,options,control,{},ops.get(),nullptr,&sources);
  if(!result)return std::unexpected(result.error());
  return SourceResult<FocusReport>{std::move(result->device),std::move(result->report)};
}
} // namespace mergeutil
}  // namespace dapple
