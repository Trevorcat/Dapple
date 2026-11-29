// Panorama stitching on developed-linear float frames using OpenCV's
// stitching detail pipeline (Apache-2.0): AKAZE features -> pairwise matching
// -> homography + ray bundle adjustment -> wave correction -> projection
// (spherical / cylindrical / plane) -> graph-cut seams -> multi-band blending.
//
// Estimation runs on ~0.6 MP gamma-encoded copies; the blend runs on the
// linear float data (encoded to 13-bit gamma only inside the multi-band
// blender, whose pyramids are 16-bit integer) at full or reduced resolution.

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <numeric>
#include <array>
#include <atomic>
#include <fstream>
#include <limits>
#include <optional>

#include "dapple/merge.h"
#include "src/support/file_util.h"
#include "src/pipeline/frame_prefetch.h"
#include "dapple/mosaic.h"
#include "merge_internal.h"
#include "pano_cache_internal.h"
#include "pano_source.h"
#include "src/image/resize_rows.h"
#include "src/pipeline/export_stream.h"

#ifdef DAPPLE_HAVE_OPENCV
#include <opencv2/features2d.hpp>
#include <opencv2/imgproc.hpp>
#include <opencv2/photo.hpp>
#include <opencv2/stitching.hpp>
#include <opencv2/stitching/detail/autocalib.hpp>
#include <opencv2/stitching/detail/blenders.hpp>
#include <opencv2/stitching/detail/camera.hpp>
#include <opencv2/stitching/detail/exposure_compensate.hpp>
#include <opencv2/stitching/detail/matchers.hpp>
#include <opencv2/stitching/detail/motion_estimators.hpp>
#include <opencv2/stitching/detail/seam_finders.hpp>
#include <opencv2/stitching/detail/util.hpp>
#include <opencv2/stitching/detail/warpers.hpp>
#endif

namespace dapple {

using namespace mergeutil;
namespace {
std::atomic<PanoFactory> panoFactory{nullptr};
struct PanoRun : PanoResult {
  Source store;
};
}  // namespace
namespace { std::atomic<std::uint64_t> panoEvictions{0}, panoReloads{0}, panoFeatureProxyHits{0}, panoSeamProxyHits{0}; }
PanoCacheStats panoCacheStats() { return {panoEvictions.load(std::memory_order_relaxed), panoReloads.load(std::memory_order_relaxed), panoFeatureProxyHits.load(std::memory_order_relaxed), panoSeamProxyHits.load(std::memory_order_relaxed)}; }

const char* toString(PanoProjection p) {
  switch (p) {
    case PanoProjection::Spherical: return "sph";
    case PanoProjection::Cylindrical: return "cyl";
    case PanoProjection::Perspective: return "persp";
  }
  return "cyl";
}

PanoProjection panoProjectionFromString(const std::string& s, PanoProjection fallback) {
  if (s == "sph" || s == "spherical") return PanoProjection::Spherical;
  if (s == "cyl" || s == "cylindrical") return PanoProjection::Cylindrical;
  if (s == "persp" || s == "perspective" || s == "plane") return PanoProjection::Perspective;
  return fallback;
}

#ifndef DAPPLE_HAVE_OPENCV

Result<PanoResult> stitchPanoramaImages(std::vector<SourceImage>, const PanoOptions&, const MergeControl&) {
  return fail("Panorama stitching is not available: built without OpenCV (DAPPLE_WITH_OPENCV=OFF)");
}

#else

namespace {

constexpr float kEncMax = 4.f;      // linear value mapped to the top of the blender range
constexpr float kEncRange = 8000.f; // 13-bit: blender pyramids add up to ~3x this and must stay below 32767

inline short encodeBlend(float x) {
  const float t = std::clamp(x / kEncMax, 0.f, 1.f);
  return short(std::pow(t, 1.f / 2.2f) * kEncRange + 0.5f);
}
inline float decodeBlend(short v) {
  const float t = std::clamp(float(v) / kEncRange, 0.f, 1.f);
  return std::pow(t, 2.2f) * kEncMax;
}

cv::Mat gamma8(const ImageF& im, double scale) {
  const int w = std::max(8, int(std::lround(im.width * scale))), h = std::max(8, int(std::lround(im.height * scale)));
  cv::Mat small;
  cv::resize(asMat(im), small, cv::Size(w, h), 0, 0, cv::INTER_AREA);
  cv::Mat out(h, w, CV_8UC3);
  for (int y = 0; y < h; ++y) {
    const float* s = small.ptr<float>(y);
    std::uint8_t* d = out.ptr<std::uint8_t>(y);
    for (int i = 0; i < w * 3; ++i)
      d[i] = std::uint8_t(std::pow(std::clamp(s[i], 0.f, 1.f), 1.f / 2.2f) * 255.f + 0.5f);
  }
  return out;
}

cv::Ptr<cv::WarperCreator> makeWarper(PanoProjection p) {
  switch (p) {
    case PanoProjection::Spherical: return cv::makePtr<cv::SphericalWarper>();
    case PanoProjection::Cylindrical: return cv::makePtr<cv::CylindricalWarper>();
    default: return cv::makePtr<cv::PlaneWarper>();
  }
}

// Largest axis-aligned rectangle of non-zero cells (maximal rectangle in a binary matrix).
cv::Rect largestRect(const cv::Mat& bin) {
  const int w = bin.cols, h = bin.rows;
  std::vector<int> heights(w, 0);
  long best = 0;
  cv::Rect bestRect;
  for (int y = 0; y < h; ++y) {
    const std::uint8_t* row = bin.ptr<std::uint8_t>(y);
    for (int x = 0; x < w; ++x) heights[x] = row[x] ? heights[x] + 1 : 0;
    std::vector<int> st;
    for (int x = 0; x <= w; ++x) {
      const int cur = x == w ? 0 : heights[x];
      while (!st.empty() && heights[st.back()] >= cur) {
        const int hh = heights[st.back()];
        st.pop_back();
        const int left = st.empty() ? 0 : st.back() + 1;
        const long area = long(hh) * (x - left);
        if (area > best) {
          best = area;
          bestRect = cv::Rect(left, y - hh + 1, x - left, hh);
        }
      }
      st.push_back(x);
    }
  }
  return bestRect;
}

void rotationAngles(const cv::Mat& R, double& yaw, double& pitch, double& roll) {
  const double r00 = R.at<double>(0, 0), r01 = R.at<double>(0, 1), r02 = R.at<double>(0, 2);
  const double r10 = R.at<double>(1, 0), r11 = R.at<double>(1, 1), r12 = R.at<double>(1, 2);
  const double r22 = R.at<double>(2, 2);
  (void)r01;
  (void)r00;
  yaw = std::atan2(r02, r22) * 180.0 / CV_PI;
  pitch = -std::asin(std::clamp(r12, -1.0, 1.0)) * 180.0 / CV_PI;
  roll = std::atan2(r10, r11) * 180.0 / CV_PI;
}

// Optional RGB retention only. Active decode/OpenCV work remains mandatory, not a hard RAM cap.
using Bytes = std::optional<std::size_t>;
Bytes pixelBytes(int w, int h, std::size_t perPixel) {
  if (w <= 0 || h <= 0) return {};
  const auto limit = std::numeric_limits<std::size_t>::max();
  if (std::size_t(w) > limit / std::size_t(h)) return {};
  const auto pixels = std::size_t(w) * std::size_t(h);
  if (pixels > limit / perPixel) return {};
  return pixels * perPixel;
}
Bytes plus(Bytes a, Bytes b) {
  if (!a || !b || *b > std::numeric_limits<std::size_t>::max() - *a) return {};
  return *a + *b;
}
Bytes decodePeak(const ShotMetadata& meta) {
  auto bytes = pixelBytes(meta.sensorWidth, meta.sensorHeight, 30);
  if (!bytes || double(*bytes) >= double(std::numeric_limits<std::size_t>::max())) return {};
  return std::max(std::size_t(64) << 20, xstream::predictWholeDecodePeak(meta.sensorWidth, meta.sensorHeight));
}
struct FileIdentity {
  std::array<std::uint64_t, 2> key{};
  std::uintmax_t size = 0;
  std::filesystem::file_time_type modified{};
  bool valid = false;
};
FileIdentity identityOf(const std::filesystem::path& path) {
  FileIdentity result; std::error_code error;
  result.size = std::filesystem::file_size(path, error); if (error) return result;
  result.modified = std::filesystem::last_write_time(path, error); if (error) return result;
  std::ifstream file(path, std::ios::binary); if (!file) return result;
  fileContentKey(path, result.key.data());
  const auto size = std::filesystem::file_size(path, error); if (error || size != result.size) return result;
  const auto modified = std::filesystem::last_write_time(path, error); if (error || modified != result.modified) return result;
  result.valid = true; return result;
}
bool sameIdentity(const FileIdentity& a, const FileIdentity& b) {
  return a.valid && b.valid && a.key == b.key && a.size == b.size && a.modified == b.modified;
}
PanoBytes bytes(const cv::Mat& mat) {
  PanoBytes out{mat.cols, mat.rows, mat.channels(), {}};
  for (int y = 0; y < mat.rows; ++y)
    out.pixels.insert(out.pixels.end(), mat.ptr<unsigned char>(y), mat.ptr<unsigned char>(y) + mat.cols * mat.channels());
  return out;
}
cv::Mat matOf(const PanoBytes& image) {
  return cv::Mat(image.height, image.width, CV_MAKETYPE(CV_8U, image.channels), const_cast<unsigned char*>(image.pixels.data()))
      .clone();
}
struct FrameRecord {
  ShotMetadata meta;
  int width = 0, height = 0;
  bool sceneReferred = true;
  std::shared_ptr<const SourceImage> decoded;
  std::filesystem::path path;
  const ImageDecoder* decoder = nullptr;
  DecodeQuality quality = DecodeQuality::Full;
  FileIdentity identity;
  Bytes peak;
  Source source;
  cv::Mat registrationProxy, seamProxy;
  double registrationScale = 0, seamScale = 0;
  bool registrationUsed = false, seamUsed = false;
};
class FrameStore {
 public:
  FrameStore(bool enabled, const MergeControl& control) : enabled_(enabled), control_(control) {}
  PanoPixels* pixels = nullptr;
  std::unique_ptr<SourceLoader> loader;
  std::vector<FrameRecord> records;
  Result<Source> load(const std::filesystem::path& path, DecodeQuality quality, bool anchor = true) {
    DecodeOptions opts;
    opts.quality = quality;
    opts.computeExposureAnchor = anchor;
    auto prep = loader->prepare(path, opts, control_);
    if (!prep)
      return std::unexpected(prep.error());
    return loader->complete(*prep, opts, control_);
  }
  void append(Source input, const std::filesystem::path& path, DecodeQuality quality, FileIdentity identity,
              Bytes preparationPeak) {
    FrameRecord f;
    f.width = input.pixels->width();
    f.height = input.pixels->height();
    f.meta = input.metadata;
    f.sceneReferred = input.sceneReferred;
    f.path = path;
    f.identity = identity;
    f.quality = quality;
    f.peak = preparationPeak;
    if (!f.peak || !*f.peak)
      f.peak = pixelBytes(f.width, f.height, 30);
    f.source = std::move(input);
    records.push_back(std::move(f));
  }
  DecodeOptions reloadOptions(int i) const {
    DecodeOptions opts;
    opts.quality = records[i].quality;
    opts.computeExposureAnchor = false;
    return opts;
  }
  Result<PreparedInput> prepareReload(int i) {
    const auto& f = records[i];
    if (!sameIdentity(f.identity, identityOf(f.path)))
      return fail("Panorama source changed: " + pathToUtf8(f.path));
    return loader->prepare(f.path, reloadOptions(i), control_, true);
  }
  Result<Source> acquireStore(int i, BasicFramePrefetch<PreparedInput>* prefetch = nullptr) {
    auto& f = records.at(i);
    if (f.source.pixels)
      return f.source;
    if (!sameIdentity(f.identity, identityOf(f.path)))
      return fail("Panorama source changed: " + pathToUtf8(f.path));
    auto start = std::chrono::steady_clock::now();
    auto input = [&]() -> Result<Source> {
      if (!prefetch)
        return load(f.path, f.quality, false);
      auto prepared = prefetch->get(i);
      if (!prepared)
        return std::unexpected(prepared.error());
      return loader->complete(*prepared, reloadOptions(i), control_);
    }();
    reloadSeconds_ += secondsSince(start);
    if (!input)
      return std::unexpected(input.error());
    if (input->pixels->width() != f.width || input->pixels->height() != f.height || input->sceneReferred != f.sceneReferred ||
        !sameIdentity(f.identity, identityOf(f.path)))
      return fail("Panorama source changed: " + pathToUtf8(f.path));
    if (auto peak = maxPeak(); peak && xstream::fitsAdditional(xstream::gpuBudget().bytes, *peak, 64ull << 20))
      f.source = *input;
    return input;
  }
  const FrameRecord& operator[](std::size_t i) const { return records[i]; }
  std::size_t size() const { return records.size(); }
  bool enabled() const { return enabled_; }
  double reloadSeconds() const { return reloadSeconds_; }
  double featureProxySeconds() const { return featureProxySeconds_; }
  double seamProxySeconds() const { return seamProxySeconds_; }
  double proxySeconds() const { return featureProxySeconds_ + seamProxySeconds_; }
  void append(SourceImage image, std::filesystem::path path = {}, const ImageDecoder* decoder = nullptr,
              DecodeQuality quality = DecodeQuality::Full, FileIdentity identity = {}) {
    FrameRecord record;
    record.meta = image.meta; record.width = image.linear.width; record.height = image.linear.height;
    record.sceneReferred = image.sceneReferred; record.path = std::move(path); record.decoder = decoder;
    record.quality = quality; record.identity = identity; record.peak = decodePeak(record.meta);
    record.decoded = std::make_shared<const SourceImage>(std::move(image));
    records.push_back(std::move(record));
  }
  Bytes maxPeak() const {
    std::size_t peak = 1;
    for (const auto& record : records) { if (!record.peak) return {}; peak = std::max(peak, *record.peak); }
    return peak;
  }
  void prepare(Bytes peak, Bytes scratch) {
    if (!enabled_) return;
    auto fits = [&] {
      if (!peak || !scratch) return false;
      try {
        return xstream::fitsAdditional(xstream::gpuBudget().bytes, *peak, *scratch);
      } catch (...) {
        return false;
      }
    };
    if (fits()) return;
    for (auto& record : records) {
      if (record.source.pixels) {
        makeProxies(record);
        record.source = {};
        panoEvictions.fetch_add(1);
        if (fits())
          return;
      }
      if (record.decoded && record.decoded.use_count() == 1) {
        makeProxies(record);
        record.decoded.reset(); panoEvictions.fetch_add(1, std::memory_order_relaxed);
        if (fits()) return;
      }
    }
  }
  Result<std::shared_ptr<const SourceImage>> acquire(std::size_t i, Bytes scratch) {
    if (control_.cancelled()) return fail("cancelled");
    auto& record = records[i];
    if (record.decoded) {
      auto pin = record.decoded; prepare(maxPeak(), scratch); return pin;
    }
    prepare(record.peak, scratch);
    if (control_.cancelled()) return fail("cancelled");
    const auto changed = [&] { return fail("Panorama source changed or is unavailable: " + pathToUtf8(record.path)); };
    if (!sameIdentity(record.identity, identityOf(record.path))) return changed();
    struct LoadTime {
      double& seconds; std::chrono::steady_clock::time_point start = std::chrono::steady_clock::now();
      ~LoadTime() { seconds += secondsSince(start); }
    } time{reloadSeconds_};
    DecodeOptions options; options.quality = record.quality; options.computeExposureAnchor = false;
    panoReloads.fetch_add(1, std::memory_order_relaxed);
    auto source = record.decoder->decode(record.path, options);
    if (control_.cancelled()) return fail("cancelled");
    if (!source) return fail(pathToUtf8(record.path) + ": " + source.error().message);
    if (!sameIdentity(record.identity, identityOf(record.path))) return changed();
    if (source->linear.width != record.width || source->linear.height != record.height || source->sceneReferred != record.sceneReferred)
      return changed();
    record.decoded = std::make_shared<const SourceImage>(std::move(*source));
    return record.decoded;
  }
  Result<cv::Mat> small(std::size_t i, double scale, Bytes scratch, bool registration) {
    auto& record = records[i];
    if (registration) record.registrationUsed = true; else record.seamUsed = true;
    cv::Mat& proxy = registration ? record.registrationProxy : record.seamProxy;
    const double proxyScale = registration ? record.registrationScale : record.seamScale;
    if (!proxy.empty() && proxyScale == scale) {
      (registration ? panoFeatureProxyHits : panoSeamProxyHits).fetch_add(1, std::memory_order_relaxed);
      return std::move(proxy);
    }
    proxy.release();  // different first-kept dimensions require the original float formula
    if (pixels) {
      auto src = acquireStore(int(i));
      if (!src)
        return std::unexpected(src.error());
      return matOf(pixels->guide(*src, std::max(8, int(std::lround(record.width * scale))),
                                 std::max(8, int(std::lround(record.height * scale)))));
    }
    auto acquired = acquire(i, scratch);
    if (!acquired) return std::unexpected(acquired.error());
    auto pin = std::move(*acquired);
    cv::Mat result = gamma8(pin->linear, scale);
    pin.reset(); prepare(maxPeak(), scratch);
    return result;
  }
  void releasePixels(std::size_t index) {
    auto& f = records[index];
    f.source = {};
    f.decoded.reset();
    f.registrationProxy.release();
    f.seamProxy.release();
  }
  void finishSeams() {
    for (auto& record : records) { record.seamUsed = true; record.seamProxy.release(); }
  }
 private:
  void makeProxies(FrameRecord& record) {
    // Called only immediately before releasing an unpinned original. These caches
    // are optional: allocation/codec failures must fall back to ordinary reload.
    auto build = [&](bool registration) {
      cv::Mat& proxy = registration ? record.registrationProxy : record.seamProxy;
      if ((registration ? record.registrationUsed : record.seamUsed) || !proxy.empty()) return;
      const auto began = std::chrono::steady_clock::now();
      try {
        const auto& size = registration ? record : records.front();
        const double pixelCount = double(size.width) * size.height;
        const double scale = std::min(1.0, std::sqrt((registration ? 0.6e6 : 0.12e6) / pixelCount));
        cv::Mat candidate = pixels ? matOf(pixels->guide(record.source, std::max(8, int(std::lround(record.width * scale))),
                                                         std::max(8, int(std::lround(record.height * scale)))))
                                   : gamma8(record.decoded->linear, scale);
        proxy = std::move(candidate);
        (registration ? record.registrationScale : record.seamScale) = scale;
      } catch (...) { proxy.release(); }
      (registration ? featureProxySeconds_ : seamProxySeconds_) += secondsSince(began);
    };
    build(true); build(false);
  }
  bool enabled_;
  const MergeControl& control_;
  double reloadSeconds_ = 0, featureProxySeconds_ = 0, seamProxySeconds_ = 0;
};

}  // namespace

static Result<PanoRun> stitchPanoramaRecords(FrameStore& frames, const PanoOptions& opt, const MergeControl& ctl) {
  using clk = std::chrono::steady_clock;
  try {
    const int n = int(frames.size());
    if (n < 2 || n > 20) return fail("Panorama needs 2 to 20 frames");
    for (const auto& f : frames.records)
      if (f.width <= 0 || f.height <= 0) return fail("Empty frame in panorama input");

    PanoRun result;
    PanoReport& rep = result.report;
    rep.projection = opt.projection;

    // ---------------- features ----------------
    auto t0 = clk::now();
    ctl.report(0.02f, "features");
    if (ctl.cancelled()) return fail("cancelled");
    const double regPixels = 0.6e6;
    std::vector<double> regScale(n);
    const double featureReloadStart = frames.reloadSeconds(), featureProxyStart = frames.proxySeconds();
    std::vector<cv::detail::ImageFeatures> features(n);
    auto finder = cv::AKAZE::create(cv::AKAZE::DESCRIPTOR_MLDB, 0, 3, 0.0002f, 4, 4);
    for (int i = 0; i < n; ++i) {
      if (ctl.cancelled()) return fail("cancelled");
      const double px = double(frames[i].width) * frames[i].height;
      regScale[i] = std::min(1.0, std::sqrt(regPixels / px));
      const auto scratch = pixelBytes(std::max(8, int(std::lround(frames[i].width * regScale[i]))),
                                      std::max(8, int(std::lround(frames[i].height * regScale[i]))), 64);
      auto small = frames.small(std::size_t(i), regScale[i], scratch, true);
      if (!small) return std::unexpected(small.error());
      cv::Mat regImg = std::move(*small);
      {
        // Local contrast equalisation helps dark / low-contrast frames produce enough keypoints.
        cv::Mat gray, eq;
        cv::cvtColor(regImg, gray, cv::COLOR_RGB2GRAY);
        cv::createCLAHE(3.0, cv::Size(8, 8))->apply(gray, eq);
        cv::detail::computeImageFeatures(finder, eq, features[i]);
      }
      features[i].img_idx = i;
      ctl.report(0.02f + 0.18f * (i + 1) / n, "features");
      if (ctl.cancelled()) return fail("cancelled");
    }
    // Reload work belongs to secLoad, not also the feature/compose phase clocks.
    rep.secFeatures = std::max(0.0, secondsSince(t0) - (frames.reloadSeconds() - featureReloadStart) - (frames.proxySeconds() - featureProxyStart));

    // ---------------- matching ----------------
    auto t1 = clk::now();
    ctl.report(0.22f, "match");
    if (ctl.cancelled()) return fail("cancelled");
    std::vector<cv::detail::MatchesInfo> pairwise;
    {
      // 4th/5th parameters: OpenCV zeroes the confidence of pairs above 3.0 ("too close images"); with
      // strongly overlapping hand-held frames that would drop valid neighbours, so only reject absurd values.
      cv::detail::BestOf2NearestMatcher matcher(false, float(opt.matchConfidence), 6, 6, 1000.0);
      matcher(features, pairwise);
      matcher.collectGarbage();
    }
    if (ctl.cancelled()) return fail("cancelled");
    if (std::getenv("DAPPLE_PANO_DEBUG")) {
      for (int i = 0; i < n; ++i) std::fprintf(stderr, "  feat[%d]=%zu\n", i, features[i].keypoints.size());
      for (const auto& mi : pairwise)
        if (mi.src_img_idx < mi.dst_img_idx && mi.src_img_idx >= 0)
          std::fprintf(stderr, "  pair %d-%d matches %zu inliers %d conf %.2f\n", mi.src_img_idx, mi.dst_img_idx, mi.matches.size(), mi.num_inliers, mi.confidence);
    }
    std::vector<int> keep = cv::detail::leaveBiggestComponent(features, pairwise, 1.0f);
    if (keep.size() < 2)
      return fail("Panorama: the frames do not overlap enough to be stitched (no matching features)");
    if (int(keep.size()) < n)
      rep.warnings.push_back(std::to_string(n - int(keep.size())) + " frame(s) did not match the others and were left out");
    const int m = int(keep.size());
    rep.usedIndices = keep;
    for (int i = 0; i < n; ++i)
      if (std::find(keep.begin(), keep.end(), i) == keep.end())
        frames.releasePixels(i);
    rep.framesUsed = m;

    // ---------------- camera estimation ----------------
    ctl.report(0.3f, "estimate");
    if (ctl.cancelled()) return fail("cancelled");
    std::vector<cv::detail::CameraParams> cameras;
    {
      cv::detail::HomographyBasedEstimator estimator;
      if (!estimator(features, pairwise, cameras)) return fail("Panorama: camera estimation failed");
      for (auto& c : cameras) {
        cv::Mat R;
        c.R.convertTo(R, CV_32F);
        c.R = R;
      }
      cv::detail::BundleAdjusterRay adjuster;
      adjuster.setConfThresh(1.0);
      if (!adjuster(features, pairwise, cameras)) return fail("Panorama: bundle adjustment failed");
    }
    std::vector<double> focals;
    for (const auto& c : cameras) focals.push_back(c.focal);
    std::sort(focals.begin(), focals.end());
    // The spherical/cylindrical scale must be a single focal; use the median (as OpenCV's Stitcher does).
    const double warpedScaleReg = focals.size() % 2 ? focals[focals.size() / 2]
                                                      : 0.5 * (focals[focals.size() / 2 - 1] + focals[focals.size() / 2]);

    // reference frame / wave correction
    {
      std::vector<cv::Mat> rmats;
      for (const auto& c : cameras) rmats.push_back(c.R.clone());
      int baseLocal = -1;
      if (opt.baseIndex >= 0) {
        for (int j = 0; j < m; ++j)
          if (keep[j] == opt.baseIndex) baseLocal = j;
        if (baseLocal < 0) rep.warnings.push_back("base frame was not part of the stitched set; using automatic centre");
      }
      if (baseLocal >= 0) {
        const cv::Mat Rb = rmats[baseLocal].t();
        for (auto& r : rmats) r = r * Rb;
      } else {
        // pan direction: spread of optical axes along x (yaw) versus y (pitch)
        double sx = 0, sy = 0, mx = 0, my = 0;
        for (const auto& r : rmats) {
          cv::Mat rr;
          r.convertTo(rr, CV_64F);
          mx += rr.at<double>(2, 0);  // x-component of the optical axis (row 2 of R^T... column of R^T z)
          my += rr.at<double>(2, 1);
        }
        mx /= m;
        my /= m;
        for (const auto& r : rmats) {
          cv::Mat rr;
          r.convertTo(rr, CV_64F);
          sx += std::pow(rr.at<double>(2, 0) - mx, 2);
          sy += std::pow(rr.at<double>(2, 1) - my, 2);
        }
        // Frames are upright (decoders apply the EXIF / RAW orientation), so the result must keep the cameras'
        // "up". OpenCV's waveCorrect infers up as the plane normal of the cameras' x axes, which is arbitrary for
        // two frames (or a short, nearly straight pan) and can turn a portrait panorama by 90 degrees. Keep its
        // result only when it agrees with the cameras' own up; otherwise level to the mean camera up.
        std::vector<cv::Mat> corrected;
        for (const auto& r : rmats) corrected.push_back(r.clone());
        if (m >= 3) cv::detail::waveCorrect(corrected, sx >= sy ? cv::detail::WAVE_CORRECT_HORIZ : cv::detail::WAVE_CORRECT_VERT);
        auto meanUpAlongWorldY = [](const std::vector<cv::Mat>& rs) {
          cv::Vec3d y(0, 0, 0);
          for (const auto& r : rs) {
            cv::Mat rr;
            r.convertTo(rr, CV_64F);
            y += cv::Vec3d(rr.at<double>(0, 1), rr.at<double>(1, 1), rr.at<double>(2, 1));
          }
          const double len = cv::norm(y);
          return len > 0 ? y[1] / len : 0.0;  // cos(angle between the cameras' mean y axis and world y)
        };
        if (m >= 3 && meanUpAlongWorldY(corrected) > 0.87) {
          rmats = corrected;
        } else {
          cv::Vec3d ay(0, 0, 0), az(0, 0, 0);
          for (const auto& r : rmats) {
            cv::Mat rr;
            r.convertTo(rr, CV_64F);
            ay += cv::Vec3d(rr.at<double>(0, 1), rr.at<double>(1, 1), rr.at<double>(2, 1));
            az += cv::Vec3d(rr.at<double>(0, 2), rr.at<double>(1, 2), rr.at<double>(2, 2));
          }
          cv::Vec3d gy = ay * (1.0 / cv::norm(ay));
          cv::Vec3d gz = az - gy * gy.dot(az);
          gz = gz * (1.0 / cv::norm(gz));
          cv::Vec3d gx = gy.cross(gz);
          cv::Mat W = (cv::Mat_<double>(3, 3) << gx[0], gx[1], gx[2], gy[0], gy[1], gy[2], gz[0], gz[1], gz[2]);
          for (auto& r : rmats) {
            cv::Mat rr, out;
            r.convertTo(rr, CV_64F);
            cv::Mat(W * rr).convertTo(out, CV_32F);
            r = out;
          }
        }
      }
      for (int j = 0; j < m; ++j) cameras[j].R = rmats[j];
    }
    rep.secEstimate = secondsSince(t1);

    // report
    {
      cv::Mat R0;
      cameras[0].R.convertTo(R0, CV_64F);
      for (int j = 0; j < m; ++j) {
        PanoFrameReport fr;
        fr.path = "frame" + std::to_string(keep[j]);
        fr.focalPx = cameras[j].focal;
        // The first retained frame defines the report origin exactly; float
        // self-orthogonality residuals must not become nonzero reported angles.
        if (j > 0) {
          cv::Mat Rj, rel;
          cameras[j].R.convertTo(Rj, CV_64F);
          rel = Rj * R0.t();
          rotationAngles(rel, fr.yawDeg, fr.pitchDeg, fr.rollDeg);
        }
        for (const auto& mi : pairwise)
          if (mi.src_img_idx == j || mi.dst_img_idx == j) fr.inliers = std::max(fr.inliers, mi.num_inliers);
        rep.frames.push_back(fr);
      }
    }

    // ---------------- geometry of the canvas ----------------
    auto t2 = clk::now();
    const double composeReloadStart = frames.reloadSeconds(), composeProxyStart = frames.proxySeconds();
    ctl.report(0.4f, "warp");
    if (ctl.cancelled()) return fail("cancelled");
    // Scale relationships. "native" = full-resolution input pixels. Registration pixels are
    // regScale[keep[j]] * native (identical for all frames only if sizes match; we use per-frame factors).
    std::vector<double> sizeFactor(m);  // native -> registration
    for (int j = 0; j < m; ++j) sizeFactor[j] = regScale[keep[j]];
    const double nativeFocal = warpedScaleReg / sizeFactor[0];  // focal in native pixels of frame 0's scale
    auto creator = makeWarper(opt.projection);

    // Canvas at native resolution (for output-size planning).
    auto cameraK = [&](int j, double toNative /*registration -> target scale*/) {
      cv::Mat K;
      cameras[j].K().convertTo(K, CV_32F);
      K.at<float>(0, 0) *= float(toNative);
      K.at<float>(0, 2) *= float(toNative);
      K.at<float>(1, 1) *= float(toNative);
      K.at<float>(1, 2) *= float(toNative);
      return K;
    };
    auto canvasAt = [&](double scalePerNative, std::vector<cv::Point>& corners, std::vector<cv::Size>& sizes) {
      // scalePerNative: pixels of the target image per native pixel
      auto warper = creator->create(float(nativeFocal * scalePerNative));
      corners.resize(m);
      sizes.resize(m);
      for (int j = 0; j < m; ++j) {
        const FrameRecord& f = frames[keep[j]];
        cv::Mat K = cameraK(j, scalePerNative / sizeFactor[j]);
        cv::Mat R;
        cameras[j].R.convertTo(R, CV_32F);
        const cv::Rect roi = warper->warpRoi(cv::Size(int(std::lround(f.width * scalePerNative)),
                                                     int(std::lround(f.height * scalePerNative))),
                                            K, R);
        corners[j] = roi.tl();
        sizes[j] = roi.size();
      }
      return cv::detail::resultRoi(corners, sizes);
    };

    std::vector<cv::Point> cornersNative;
    std::vector<cv::Size> sizesNative;
    const cv::Rect nativeRoi = canvasAt(1.0, cornersNative, sizesNative);
    const double nativeArea = double(nativeRoi.width) * nativeRoi.height;
    if (nativeRoi.width <= 0 || nativeRoi.height <= 0 || nativeArea > 3.0e9)
      return fail("Panorama: this projection cannot represent the field of view of these frames; try a different projection");
    // output scale relative to native
    double outScale = 1.0;
    if (opt.longEdge > 0) outScale = std::min(1.0, double(opt.longEdge) / std::max(nativeRoi.width, nativeRoi.height));
    constexpr double kMaxCanvasPixels = 160e6;  // memory guard: 160 MP canvas ~ 6 GB of blender state
    if (nativeArea * outScale * outScale > kMaxCanvasPixels) {
      outScale = std::sqrt(kMaxCanvasPixels / nativeArea);
      rep.warnings.push_back("canvas limited to 160 MP to stay within memory");
    }

    // ---------------- seams at low resolution ----------------
    ctl.report(0.45f, "seams");
    if (ctl.cancelled()) return fail("cancelled");
    std::vector<cv::Mat> seamMasks(m);
    std::vector<cv::Point> seamCorners(m);
    std::vector<double> gains(m, 1.0);
    {
      const double seamPixels = 0.12e6;
      const double nativeMp = double(frames[keep[0]].width) * frames[keep[0]].height;
      const double seamScale = std::min(1.0, std::sqrt(seamPixels / nativeMp));  // per native pixel
      auto warper = creator->create(float(nativeFocal * seamScale));
      Bytes seamScratch = std::size_t(0);
      for (int j = 0; j < m; ++j) {
        const auto& f = frames[keep[j]];
        const cv::Size small(std::max(8, int(std::lround(f.width * seamScale))), std::max(8, int(std::lround(f.height * seamScale))));
        cv::Mat K = cameraK(j, seamScale / sizeFactor[j]), R;
        cameras[j].R.convertTo(R, CV_32F);
        const auto roi = warper->warpRoi(small, K, R);
        seamScratch = plus(seamScratch, plus(pixelBytes(roi.width, roi.height, 64), pixelBytes(small.width, small.height, 16)));
      }
      frames.prepare(frames.maxPeak(), seamScratch);
      std::vector<cv::UMat> imgsW(m), imgsWf(m), masksW(m);
      std::vector<cv::Point> corners(m);
      for (int j = 0; j < m; ++j) {
        if (ctl.cancelled()) return fail("cancelled");
        auto small = frames.small(std::size_t(keep[j]), seamScale, seamScratch, false);
        if (!small) return std::unexpected(small.error());
        cv::Mat small8 = std::move(*small);
        cv::Mat K = cameraK(j, seamScale / sizeFactor[j]);
        cv::Mat R;
        cameras[j].R.convertTo(R, CV_32F);
        cv::Mat mask(small8.size(), CV_8U, cv::Scalar(255));
        cv::Mat wi, wm;
        corners[j] = warper->warp(small8, K, R, cv::INTER_LINEAR, cv::BORDER_REFLECT, wi);
        warper->warp(mask, K, R, cv::INTER_NEAREST, cv::BORDER_CONSTANT, wm);
        wi.copyTo(imgsW[j]);
        wm.copyTo(masksW[j]);
      }
      if (opt.exposureCompensation) {
        cv::detail::GainCompensator comp;
        std::vector<std::pair<cv::UMat, uchar>> pm;
        for (int j = 0; j < m; ++j) pm.emplace_back(masksW[j], uchar(255));
        comp.feed(corners, imgsW, pm);
        std::vector<double> g = comp.gains();
        if (int(g.size()) == m)
          for (int j = 0; j < m; ++j) gains[j] = std::pow(std::max(0.05, g[j]), 2.2);  // gamma-domain gain -> linear
      }
      for (int j = 0; j < m; ++j) imgsW[j].convertTo(imgsWf[j], CV_32F);
      cv::detail::GraphCutSeamFinder seamFinder(cv::detail::GraphCutSeamFinderBase::COST_COLOR);
      seamFinder.find(imgsWf, corners, masksW);
      for (int j = 0; j < m; ++j) {
        masksW[j].copyTo(seamMasks[j]);
        seamCorners[j] = corners[j];
      }
    }
    if (ctl.cancelled()) return fail("cancelled");

    frames.finishSeams();
    // ---------------- compose at output resolution ----------------
    ctl.report(0.55f, "blend");
    if (ctl.cancelled()) return fail("cancelled");
    std::vector<cv::Point> corners;
    std::vector<cv::Size> sizes;
    const cv::Rect dstRoi = canvasAt(outScale, corners, sizes);
    if (dstRoi.width <= 0 || dstRoi.height <= 0) return fail("Panorama: empty canvas");
    rep.canvasWidth = dstRoi.width;
    rep.canvasHeight = dstRoi.height;

    cv::Ptr<cv::detail::MultiBandBlender> blender;
    Source firstGpu;
    int bands;
    {
      const float blendWidth = float(std::sqrt(double(dstRoi.width) * dstRoi.height) * 5.0 / 100.0);
      bands = std::max(1, int(std::ceil(std::log(std::max(2.f, blendWidth)) / std::log(2.0)) - 1.0));
    }
    std::vector<Bytes> composeScratch(m);
    Bytes largestCompose = std::size_t(0);
    for (int j = 0; j < m; ++j) {
      const auto& f = frames[keep[j]];
      composeScratch[j] = plus(pixelBytes(sizes[j].width, sizes[j].height, 48), pixelBytes(f.width, f.height, 12));
      if (!composeScratch[j]) largestCompose = {};
      else if (largestCompose) largestCompose = std::max(*largestCompose, *composeScratch[j]);
    }
    // Existing 160MP ~=6GB blender forecast: free optional RGB BEFORE prepare allocates canvas pyramids.
    frames.prepare(frames.maxPeak(), plus(pixelBytes(dstRoi.width, dstRoi.height, 40), largestCompose));
    if (frames.pixels) {
      auto first = frames.acquireStore(keep[0]);
      if (!first)
        return std::unexpected(first.error());
      firstGpu = std::move(*first);
      frames.pixels->begin({dstRoi.x, dstRoi.y, dstRoi.width, dstRoi.height}, bands, firstGpu);
    } else {
      blender = cv::makePtr<cv::detail::MultiBandBlender>(false, bands);
      blender->prepare(dstRoi);
    }
    BasicFramePrefetch<PreparedInput> composePrefetch([&](int index) { return frames.prepareReload(index); },
                                                      [&] { return ctl.cancelled(); }, {}, frames.pixels != nullptr);
    auto warperOut = creator->create(float(nativeFocal * outScale));
    for (int j = 0; j < m; ++j) {
      if (ctl.cancelled()) return fail("cancelled");
      if (frames.pixels) {
        auto src = j == 0 ? Result<Source>(std::move(firstGpu)) : frames.acquireStore(keep[j], &composePrefetch);
        if (!src)
          return std::unexpected(src.error());
        const auto& record = frames[keep[j]];
        const auto geom =
            resize::geom(record.width, record.height,
                         outScale < .999 ? std::max(1, int(std::lround(std::max(record.width, record.height) * outScale))) : 0);
        auto K = cameraK(j, double(geom.dw) / (record.width * sizeFactor[j]));
        cv::Mat R;
        cameras[j].R.convertTo(R, CV_32F);
        const cv::Rect wr = warperOut->warpRoi({geom.dw, geom.dh}, K, R);
        PanoProjectionFrame f{{wr.x, wr.y, wr.width, wr.height}, geom.dw,        geom.dh, opt.projection,
                              float(nativeFocal * outScale),     float(gains[j])};
        cv::Mat inverse = K * R.t();
        std::copy_n(inverse.ptr<float>(), 9, f.inverseCamera.begin());
        cv::Mat dil;
        cv::dilate(seamMasks[j], dil, cv::Mat());
        if (composePrefetch.enabled() && j + 1 < m) {
          const int next = keep[j + 1];
          const int phase = 1 << bands;
          const auto reserve = plus(pixelBytes(wr.width + 8 * phase, wr.height + 8 * phase, 24), std::size_t(48) << 20);
          if (!frames[next].source.pixels && frames[next].peak && reserve)
            composePrefetch.queue(next, *frames[next].peak, *reserve);
        }
        frames.pixels->feed(*src, f, bytes(dil));
      } else {
        auto acquired = frames.acquire(std::size_t(keep[j]), composeScratch[j]);
        if (!acquired)
          return std::unexpected(acquired.error());
        auto pin = std::move(*acquired);
        const SourceImage& f = *pin;
        ImageF scaled;
        const ImageF* src = &f.linear;
        if (outScale < 0.999) {
          scaled =
              resizeToLongEdge(f.linear, std::max(1, int(std::lround(std::max(f.linear.width, f.linear.height) * outScale))));
          src = &scaled;
        }
        cv::Mat K = cameraK(j, double(src->width) / (f.linear.width * sizeFactor[j]));
        cv::Mat R;
        cameras[j].R.convertTo(R, CV_32F);
        cv::Mat warped, wmask;
        cv::Mat inMask(src->height, src->width, CV_8U, cv::Scalar(255));
        const cv::Point corner = warperOut->warp(asMat(*src), K, R, cv::INTER_LINEAR, cv::BORDER_REFLECT, warped);
        warperOut->warp(inMask, K, R, cv::INTER_NEAREST, cv::BORDER_CONSTANT, wmask);
        // seam mask (low-res) -> output resolution
        cv::Mat dil, seamUp;
        cv::dilate(seamMasks[j], dil, cv::Mat());
        cv::resize(dil, seamUp, wmask.size(), 0, 0, cv::INTER_LINEAR_EXACT);
        wmask = seamUp & wmask;
        // gain, encode to the blender's 16-bit integer range
        cv::Mat w16(warped.size(), CV_16SC3);
        const float g = float(gains[j]);
        parallelRows(warped.rows, [&](int y) {
          const float* s = warped.ptr<float>(y);
          short* d = w16.ptr<short>(y);
          for (int i = 0; i < warped.cols * 3; ++i)
            d[i] = encodeBlend(s[i] * g);
        });
        blender->feed(w16, wmask, corner);
        pin.reset();
      }
      frames.releasePixels(keep[j]);
      frames.prepare(frames.maxPeak(), frames.pixels ? Bytes(std::size_t(48) << 20) : largestCompose);
      ctl.report(0.55f + 0.3f * (j + 1) / m, "blend");
      if (ctl.cancelled()) return fail("cancelled");
    }
    cv::Mat res16, resMask;
    if (frames.pixels)
      frames.pixels->blend();
    else
      blender->blend(res16, resMask);
    ctl.report(0.9f, "crop");
    if (ctl.cancelled()) return fail("cancelled");

    // ---------------- decode, crop / fill ----------------
    cv::Mat valid = resMask;  // 255 where covered
    cv::Rect cropRect(0, 0, dstRoi.width, dstRoi.height);
    if (opt.crop) {
      const int longEdge = std::max(dstRoi.width, dstRoi.height);
      const int d = std::max(1, longEdge / 1400);
      cv::Mat small;
      cv::Size reduced(std::max(1, dstRoi.width / d), std::max(1, dstRoi.height / d));
      if (frames.pixels)
        small = matOf(frames.pixels->blendedGuide({0, 0, dstRoi.width, dstRoi.height}, reduced.width, reduced.height, true));
      else
        cv::resize(valid, small, reduced, 0, 0, cv::INTER_AREA);
      cv::Mat full = small == 255;
      cv::Rect r = largestRect(full);
      if (r.width < 8 || r.height < 8) {
        rep.warnings.push_back("could not find a valid crop rectangle; output is uncropped");
      } else {
        cropRect = cv::Rect(r.x * d, r.y * d, std::min(dstRoi.width - r.x * d, r.width * d),
                            std::min(dstRoi.height - r.y * d, r.height * d));
        // The rectangle consists of fully valid cells; shave one pixel against interpolation at its border.
        cropRect.x += 1;
        cropRect.y += 1;
        cropRect.width = std::max(1, cropRect.width - 2);
        cropRect.height = std::max(1, cropRect.height - 2);
      }
    }
    rep.cropX = cropRect.x;
    rep.cropY = cropRect.y;
    ImageF out;
    PanoRect crop{cropRect.x, cropRect.y, cropRect.width, cropRect.height};
    const bool planFill = frames.pixels && !opt.crop && opt.fill;
    std::optional<PanoBytes> fill;
    if (planFill)
      rep.validFraction = frames.pixels->coverage(crop);
    else if (frames.pixels)
      result.store = frames.pixels->crop(crop, frames[keep[0]].meta, nullptr, &rep.validFraction);
    else {
      out = ImageF(cropRect.width, cropRect.height);
      parallelRows(cropRect.height, [&](int y) {
        const short* s = res16.ptr<short>(y + cropRect.y) + 3 * cropRect.x;
        const std::uint8_t* v = valid.ptr<std::uint8_t>(y + cropRect.y) + cropRect.x;
        float* d = out.row(y);
        for (int x = 0; x < cropRect.width; ++x)
          for (int c = 0; c < 3; ++c)
            d[3 * x + c] = v[x] ? decodeBlend(s[3 * x + c]) : 0.f;
      });
    }
    {
      cv::Mat vcrop;
      if (!frames.pixels) {
        vcrop = valid(cropRect);
        rep.validFraction = double(cv::countNonZero(vcrop)) / (double(crop.width) * crop.height);
      }
      if (!opt.crop && opt.fill && rep.validFraction < 0.999) {
        // Telea inpaint on a reduced-resolution gamma copy, upsampled into the holes only.
        const double sc = std::min(1.0, 1600.0 / std::max(crop.width, crop.height));
        cv::Mat small8 = frames.pixels
                             ? matOf(frames.pixels->blendedGuide(crop, std::max(8, int(std::lround(crop.width * sc))),
                                                                 std::max(8, int(std::lround(crop.height * sc))), false))
                             : gamma8(out, sc),
                smallValid, hole, inp;
        if (frames.pixels)
          smallValid = matOf(frames.pixels->blendedGuide(crop, small8.cols, small8.rows, true));
        else
          cv::resize(vcrop, smallValid, small8.size(), 0, 0, cv::INTER_AREA);
        hole = smallValid < 250;
        cv::dilate(hole, hole, cv::Mat(), cv::Point(-1, -1), 2);
        cv::inpaint(small8, hole, inp, 5, cv::INPAINT_TELEA);
        if (frames.pixels) {
          fill = bytes(inp);
        } else {
          cv::Mat up;
          cv::resize(inp, up, cv::Size(out.width, out.height), 0, 0, cv::INTER_LINEAR);
          parallelRows(out.height, [&](int y) {
            const std::uint8_t* v = vcrop.ptr<std::uint8_t>(y);
            const std::uint8_t* u = up.ptr<std::uint8_t>(y);
            float* d = out.row(y);
            for (int x = 0; x < out.width; ++x)
              if (!v[x])
                for (int c = 0; c < 3; ++c)
                  d[3 * x + c] = std::pow(u[3 * x + c] / 255.f, 2.2f);
          });
        }
        rep.warnings.push_back("edges filled by inpainting (approximate content)");
      }
    }
    if (planFill)
      result.store = frames.pixels->crop(crop, frames[keep[0]].meta, fill ? &*fill : nullptr);
    rep.secCompose = std::max(0.0, secondsSince(t2) - (frames.reloadSeconds() - composeReloadStart) - (frames.proxySeconds() - composeProxyStart))
                     + frames.seamProxySeconds();
    rep.secFeatures += frames.featureProxySeconds();
    rep.secLoad = frames.reloadSeconds();

    if (!frames.pixels) {
      result.image.linear = std::move(out);
      result.image.meta = frames[keep[0]].meta;
      result.image.meta.sensorWidth = result.image.linear.width;
      result.image.meta.sensorHeight = result.image.linear.height;
      result.image.sceneReferred = frames[keep[0]].sceneReferred;
    }
    ctl.report(1.f, "done");
    if (ctl.cancelled()) return fail("cancelled");
    return result;
  } catch (const cv::Exception& e) {
    if (ctl.cancelled())
      return fail("cancelled");
    return fail(std::string("Panorama failed: ") + e.what());
  } catch (const std::exception& e) {
    if (ctl.cancelled())
      return fail("cancelled");
    return fail(std::string("Panorama failed: ") + e.what());
  }
}

Result<PanoResult> stitchPanoramaImages(std::vector<SourceImage> images, const PanoOptions& opt, const MergeControl& ctl) {
  FrameStore frames(false, ctl);
  for (auto& image : images) frames.append(std::move(image));
  return stitchPanoramaRecords(frames, opt, ctl);
}

#endif  // DAPPLE_HAVE_OPENCV

static Result<PanoRun> panoFiles(const std::vector<std::filesystem::path>& files, const PanoOptions& options,
                                 const MergeControl& control, PanoPixels* pixels) {
  try {
    if (files.size() < 2 || files.size() > 20) return fail("Panorama needs 2 to 20 frames");
    static const DecoderRegistry registry = DecoderRegistry::withBuiltins();
#ifdef DAPPLE_HAVE_OPENCV
    const char* policy = std::getenv("DAPPLE_PANO_CACHE");
    FrameStore frames(pixels || !(policy && std::strcmp(policy, "off") == 0), control);
    frames.pixels = pixels;
    if (pixels) {
      frames.loader = makeSourceLoader();
      if (!frames.loader)
        return fail("Panorama source preparation unavailable");
      frames.loader->setConsumerReserve([](int, int) { return std::uint64_t(64) << 20; });
    }
    struct Initial {
      PreparedInput input;
      FileIdentity identity;
    };
    DecodeOptions initialOptions;
    initialOptions.quality = options.quality;
    std::vector<std::uint64_t> peaks(files.size());
    auto peakFor = [&](std::size_t i) {
      if (!peaks[i])
        peaks[i] = frames.loader->preparationPeak(files[i], initialOptions);
      return peaks[i];
    };
    BasicFramePrefetch<Initial> initial(
        [&](int i) -> Result<Initial> {
          auto identity = identityOf(files[i]);
          auto prepared = frames.loader->prepare(files[i], initialOptions, control, true);
          if (!prepared)
            return std::unexpected(prepared.error());
          return Initial{std::move(*prepared), identity};
        },
        [&] { return control.cancelled(); }, {}, pixels != nullptr);
#else
    std::vector<SourceImage> frames;
#endif
    auto t0 = std::chrono::steady_clock::now();
    for (std::size_t i = 0; i < files.size(); ++i) {
      if (control.cancelled()) return fail("cancelled");
#ifdef DAPPLE_HAVE_OPENCV
      if (pixels) {
        auto peak = peakFor(i);
        if (!initial.pending())
          frames.prepare(peak ? Bytes(peak) : Bytes{}, std::size_t(0));
        auto prepared = initial.get(int(i));
        if (!prepared)
          return std::unexpected(prepared.error());
        auto identity = prepared->identity;
        if (initial.enabled() && i + 1 < files.size()) {
          const auto& input = prepared->input.source;
          Bytes current = input.pixels ? pixelBytes(input.pixels->width(), input.pixels->height(), 16) : Bytes{};
          if (!current && input.host)
            current = pixelBytes(input.host->linear.width, input.host->linear.height, 16);
          if (!current && peak)
            current = peak;
          auto reserve = plus(current, std::size_t(64) << 20);
          auto next = peakFor(i + 1);
          if (next && reserve)
            initial.queue(int(i + 1), next, *reserve);
        }
        auto src = frames.loader->complete(prepared->input, initialOptions, control);
        if (!src)
          return std::unexpected(src.error());
        if (!sameIdentity(identity, identityOf(files[i])))
          return fail("Panorama source changed: " + pathToUtf8(files[i]));
        frames.append(std::move(*src), files[i], options.quality, identity, peak);
      } else {
#endif
        const ImageDecoder* dec = registry.find(files[i]);
        if (!dec)
          return fail("Unsupported file type: " + pathToUtf8(files[i]));
#ifdef DAPPLE_HAVE_OPENCV
      FileIdentity identity;
      if (frames.enabled()) {
        Bytes peak;
        try { if (auto meta = dec->probe(files[i])) peak = decodePeak(*meta); } catch (...) {}
        frames.prepare(peak, std::size_t(0));
        identity = identityOf(files[i]);
      }
      if (control.cancelled()) return fail("cancelled");
#endif
      auto src = dec->decode(files[i], DecodeOptions{options.quality});
      if (!src) return fail(pathToUtf8(files[i]) + ": " + src.error().message);
#ifdef DAPPLE_HAVE_OPENCV
      if (control.cancelled()) return fail("cancelled");
      if (frames.enabled() && !sameIdentity(identity, identityOf(files[i])))
        return fail("Panorama source changed or is unavailable: " + pathToUtf8(files[i]));
      frames.append(std::move(*src), files[i], dec, options.quality, identity);
#else
      frames.push_back(std::move(*src));
#endif
#ifdef DAPPLE_HAVE_OPENCV
      }
#endif
      control.report(0.02f * float(i + 1) / files.size(), "load");
      if (control.cancelled()) return fail("cancelled");
    }
    // Proxy work performed during eviction is assigned to its eventual stage, not load.
#ifdef DAPPLE_HAVE_OPENCV
    const double loadSec = std::max(0.0, secondsSince(t0) - frames.proxySeconds());
#else
    const double loadSec = secondsSince(t0);
#endif
#ifdef DAPPLE_HAVE_OPENCV
    auto r = stitchPanoramaRecords(frames, options, control);
#else
    Result<PanoRun> r = fail("Panorama stitching is not available: built without OpenCV (DAPPLE_WITH_OPENCV=OFF)");
#endif
    if (r) {
      r->report.secLoad += loadSec;
      for (std::size_t j = 0; j < r->report.frames.size() && j < r->report.usedIndices.size(); ++j)
        r->report.frames[j].path = pathToUtf8(files[r->report.usedIndices[j]]);
    }
    return r;
  } catch (const std::exception& e) {
    return fail(std::string("Panorama failed: ") + e.what());
  }
}

Result<PanoResult> stitchPanorama(const std::vector<std::filesystem::path>& files, const PanoOptions& opt,
                                  const MergeControl& ctl) {
  return panoFiles(files, opt, ctl, nullptr);
}
namespace mergeutil {
void installPanoFactory(PanoFactory f) { panoFactory.store(f); }
Result<SourceResult<PanoReport>> stitchPanoramaSource(const std::vector<std::filesystem::path>& files, const PanoOptions& opt,
                                                      const MergeControl& ctl) {
  auto factory = panoFactory.load();
  auto pixels = factory ? factory(ctl) : nullptr;
  auto result = panoFiles(files, opt, ctl, pixels.get());
  if (!result)
    return std::unexpected(result.error());
  if (!result->store.pixels) {
    auto host = std::make_shared<SourceImage>(std::move(result->image));
    result->store = {std::make_shared<engine::MemorySourceStore>(host), host->meta, host->sceneReferred, host};
  }
  return SourceResult<PanoReport>{std::move(result->store), std::move(result->report)};
}
}  // namespace mergeutil
}  // namespace dapple
