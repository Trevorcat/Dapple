#pragma once
#include "merge_source.h"

namespace dapple::mergeutil {
struct PanoRect {
  int x = 0, y = 0, width = 0, height = 0;
};
struct PanoBytes {
  int width = 0, height = 0, channels = 0;
  std::vector<unsigned char> pixels;
};
struct PanoProjectionFrame {
  PanoRect warped;
  int width = 0, height = 0;
  PanoProjection projection{};
  float scale = 1, gain = 1;
  std::array<float, 9> inverseCamera{};
};
class PanoPixels {
 public:
  virtual ~PanoPixels() = default;
  virtual PanoBytes guide(const Source&, int width, int height) = 0;
  virtual void begin(PanoRect canvas, int bands, const Source& first) = 0;
  virtual void feed(const Source&, const PanoProjectionFrame&, const PanoBytes& seam) = 0;
  virtual void blend() = 0;
  virtual PanoBytes blendedGuide(PanoRect, int width, int height, bool mask) = 0;
  virtual double coverage(PanoRect) = 0;
  virtual Source crop(PanoRect, const ShotMetadata&, const PanoBytes* fill = nullptr, double* validFraction = nullptr) = 0;
};
using PanoFactory = std::unique_ptr<PanoPixels> (*)(const MergeControl&);
void installPanoFactory(PanoFactory);
Result<SourceResult<PanoReport>> stitchPanoramaSource(const std::vector<std::filesystem::path>& files, const PanoOptions&,
                                                      const MergeControl&);
}  // namespace dapple::mergeutil
