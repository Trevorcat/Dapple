#pragma once
#include "merge_source.h"
#include <optional>
#include <span>

namespace dapple::mergeutil {
using HdrHomography = std::array<double, 9>;
// The fitted canvas may differ from the immutable decoder's native extent.
struct HdrFrame {
  Source source;
  int width = 0, height = 0;
  std::optional<HdrHomography> warp;
};
struct HdrGuide {
  int width = 0, height = 0;
  std::vector<float> gray;
  std::vector<unsigned char> valid;
};
struct HdrGhostParams {
  float nsig, tolRel, tolGrad;
  int dilate;
};

// Only numerical operations on images cross this seam. The level count, report,
// exposure choice, registration solve and ordered file iteration live in hdr.cpp.
class HdrPixels {
 public:
  virtual ~HdrPixels() = default;
  virtual std::uint64_t inputReserve(int width, int height, bool align) const = 0;
  virtual void begin(const HdrFrame& base, int analysisFactor, bool ghost, bool align, bool fusedGray) = 0;
  virtual HdrGuide registration(const HdrFrame&, int width, int height, double gain) = 0;
  virtual Result<double> ecc(int width,int height,std::span<const float> base,std::span<const float> frame,
                             std::span<const unsigned char> mask,std::array<float,9>& h,bool affine,
                             int iterations,double epsilon)=0;
  virtual double median(const HdrFrame&) = 0;
  virtual bool ratio(const HdrFrame&, double& ratio, std::size_t& samples) = 0;
  virtual double deghost(const HdrFrame&, double ratio, float iso, HdrGhostParams) = 0;
  virtual void accumulate(const HdrFrame&, double ratio, bool base, bool ghost) = 0;
  virtual void mertens(const HdrFrame&, bool weightsOnly) = 0;
  virtual Source finish(double& maximum) = 0;
};
using HdrFactory = std::unique_ptr<HdrPixels> (*)(const MergeControl&);
void installHdrFactory(HdrFactory);
// Prepared immutable stores use the same orchestration and numerical backend.
Result<SourceResult<HdrReport>> mergeHdrSources(const std::vector<Source>& sources,const HdrOptions& options,
                                               const MergeControl& control);
Result<SourceResult<HdrReport>> mergeHdrSource(const std::vector<std::filesystem::path>& files, const HdrOptions& options,
                                               const MergeControl& control);
}  // namespace dapple::mergeutil
