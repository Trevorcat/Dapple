#pragma once
// Bulk linear-image operators shared by HDR, focus and panorama. They record on
// the existing graph and retain the existing Context/epoch-owned source leases.
#include "engine/exec/device_source.h"
#include "engine/nodes/gpu_common.h"
#include <array>
#include <functional>
#include <span>
#include <utility>

namespace dapple::engine::gpu { class Core; }
namespace dapple::engine::gpu::merge {
using Image = std::shared_ptr<const DeviceImageLease>;
using Checkpoint = std::function<void()>;
enum class Binary { Add, Subtract, Multiply, Divide };
enum class Interpolation { Linear, Lanczos4 };
enum class Readback { Source, Guide, Scalars, Scratch };
struct Window { int x = 0, y = 0, width = 0, height = 0; };
struct Statistics { double sum = 0; float minimum = 0, maximum = 0; std::uint64_t finite = 0, nonfinite = 0; };
// Recording seam: views are graph-local, not published SourceStores. All record
// calls append to the caller's existing graph without submission or host waits.
struct View {
  H handle = -1; int width = 0, height = 0; hal::Format format = hal::Format::RGBA32F;
  int originX = 0, originY = 0, fullWidth = 0, fullHeight = 0;
  explicit operator bool() const { return handle >= 0; }
};
struct AffineGrid { int width = 0, height = 0; std::vector<std::int32_t> coordinates; };
struct AreaGrid { int width = 0, height = 0, sourceWidth = 0, sourceHeight = 0; double scaleX = 1, scaleY = 1; std::vector<std::int32_t> taps; };
Result<AreaGrid> areaGrid(int sourceWidth,int sourceHeight,int width,int height,double scaleX,double scaleY);
bool prepareArea(Core& core,hal::CommandList& command,GpuRecorder& recorder,const AreaGrid& grid);
View recordArea(GpuRecorder& recorder,View source,Window output,const AreaGrid& grid);
// Original warpAffine AB_BITS=10 per-column/per-row rounding, computed in double
// on O(W+H) metadata, not one CPU mapping entry per output pixel.
Result<AffineGrid> affineGrid(int width, int height, const std::array<float, 6>& inverse);
Result<std::uint64_t> affineValidCount(const AffineGrid& grid);
bool prepareAffine(Core& core, hal::CommandList& command, GpuRecorder& recorder, const AffineGrid& grid);
View recordWarpAffine(GpuRecorder& recorder, View source, Window output, const AffineGrid& grid);
View recordValidMask(GpuRecorder& recorder, Window output, const AffineGrid& grid);
View recordFillInvalid(GpuRecorder& recorder, View warped, View base, View valid);
struct Counters {
  std::uint64_t submits = 0, waits = 0, passes = 0, parts = 0;
  // Host spans, including first-use pipeline creation in record. Aggregate
  // process counters are diagnostics, not exclusive job GPU execution times.
  std::uint64_t recordNs = 0, queueNs = 0, waitNs = 0, turnWaitNs = 0;
  std::uint64_t graphRecordNs=0,queueSubmitNs=0,poolCreated=0,descriptorTrims=0;
};
Counters counters();
View external(GpuRecorder& recorder, const Image& image);
View recordSourceWindow(GpuRecorder&,const Image& readySource,Window);
View recordPyrDown(GpuRecorder& recorder, View source);
View recordReducedL2(GpuRecorder&,View source,Window output);
View recordPyrUp(GpuRecorder& recorder, View source, int width, int height);
View recordBinary(GpuRecorder& recorder, Binary op, View a, View b, float denominatorFloor = 0);
View recordWarp(GpuRecorder& recorder, View source, Window output, const std::array<float, 9>& inverse, Interpolation interpolation);
View recordWarp(GpuRecorder& recorder, View source, Window output, const std::array<double, 9>& inverse, Interpolation interpolation);
View recordLogLuma(GpuRecorder& recorder, View source);
View recordFocusEnergy(GpuRecorder& recorder, View source);
View recordPowerWeight(GpuRecorder& recorder, View source, bool base);
View recordConstant(GpuRecorder& recorder, int width, int height, bool scalar, float value, H destination = -1);
// Caller preloads exactly this group's Gaussian kernel into recorder.weights.
// A group with different kernels must give each kernel an independent buffer.
bool prepareGaussian(Core& core, hal::CommandList& command, GpuRecorder& recorder, double sigma, int radius);
View recordGaussian(GpuRecorder& recorder, View source, int radius);
bool recordAccumulate(GpuRecorder& recorder, View sum, View source, View weight, View valid, View expanded = {});
bool recordAccumulateWindow(GpuRecorder& recorder, View sum, View source, View weight, View valid, View expanded,
                            Window localCore, int destinationX, int destinationY);
// Same separable doubled-lattice pyrUp rounding, fused with Laplacian/weight
// accumulation. Coarse is read-only; only the uniquely owned core is written.
bool recordAccumulatePyramidWindow(GpuRecorder& recorder,View sum,View source,View weight,View valid,View coarse,
                                  Window localCore,int destinationX,int destinationY);
bool recordCopyWindow(GpuRecorder& recorder, View source, View destination, Window localCore, int destinationX, int destinationY);
View recordReconstructUpAdd(GpuRecorder& recorder, View fine, View coarse);
View recordBox(GpuRecorder& recorder, View source, Window output, int fullWidth, int fullHeight);
View recordNormalizePacked(GpuRecorder& recorder, View numeratorAndDenominator,H destination=-1);
View recordStatistics(GpuRecorder& recorder, View source, int component = -1);
// One bounded group on the existing scheduler. Published leases become complete
// only after every dependency finished. Callers choose frame/tile/level groups.
Result<void> execute(const std::shared_ptr<Context>& context, std::uint64_t epoch,
                     const std::function<Result<void>(Core&, hal::CommandList&, GpuRecorder&)>& record,
                     const std::vector<Image>& published = {}, const Checkpoint& check = {});

Result<Image> upload(const std::shared_ptr<Context>& context, const ImageF& source, bool sceneReferred,
                     std::shared_ptr<SourceTransfers> transfers = {}, const Checkpoint& check = {});
// Bounded private scalar/RGBA producer staging shared by guides and packed
// planes. No implicit full-RGB accounting; caller owns purpose-specific stats.
Result<void> uploadDeviceFloats(const Image& target,std::span<const float> pixels,const Checkpoint& check = {});
// Explicit oracle/CPU-consumer boundary. Scalar images return one float/pixel,
// RGB images packed three; no metadata or other operator implicitly downloads.
Result<std::vector<float>> download(const Image& source, bool includeAlpha = false, Readback reason = Readback::Source);
Result<Image> pyrDown(const Image& source, const Checkpoint& check = {});
Result<Image> pyrUp(const Image& source, int width, int height, const Checkpoint& check = {});
Result<Image> gaussian(const Image& source, double sigma, int radius, const Checkpoint& check = {});
Result<Image> binary(Binary op, const Image& a, const Image& b, float denominatorFloor = 0,
                     const Checkpoint& check = {});
Result<Image> warp(const Image& source, Window output, const std::array<float, 9>& inverse,
                   Interpolation interpolation, const Checkpoint& check = {});
Result<Image> logLuma(const Image& source, const Checkpoint& check = {});
// Isolated numerical oracle; not selected by production image operations.
Result<Image> logLumaCompensatedProbe(const Image& source,const Checkpoint& check = {});
Result<Image> logLumaComponentsProbe(const Image& source,bool productProbe,const Checkpoint& check = {});
Result<Image> focusEnergy(const Image& logLuma, const Checkpoint& check = {});
Result<Image> powerWeight(const Image& energy, bool base, const Checkpoint& check = {});
// In-place pointwise sum += weight * valid * (source - expanded), preserving
// frame accumulation order. expanded may be null for the coarsest band.
class Accumulator {
 public:
  Accumulator(Accumulator&&) = default;
  Accumulator& operator=(Accumulator&&) = default;
  Accumulator(const Accumulator&) = delete;
  static Result<Accumulator> create(const std::shared_ptr<Context>& context, int width, int height, bool scalar,
                                    std::shared_ptr<SourceTransfers> transfers = {}, bool sceneReferred = true);
  Result<void> add(const Image& source, const Image& weight, const Image& valid,
                    const Image& expanded = {}, const Checkpoint& check = {});
  Result<void> addWeight(const Image& weight, const Image& valid, const Checkpoint& check = {});
  // Publishing transfers the only mutable handle; this accumulator cannot write
  // again, so a SourceStore's stable identity never hides changing pixels.
  Image finish() { return std::exchange(image_, {}); }
  View recordView(GpuRecorder& recorder) const;
  Result<Image> finishNormalized(const Image& coarse = {}, const Checkpoint& check = {});
 private:
  explicit Accumulator(Image image) : image_(std::move(image)) {}
  Image image_;
};
Result<Image> constant(const std::shared_ptr<Context>& context, int width, int height, bool scalar, float value,
                       std::shared_ptr<SourceTransfers> transfers = {}, bool sceneReferred = true);
Result<Statistics> statistics(const Image& source, const Checkpoint& check = {}, int component = -1);
}  // namespace dapple::engine::gpu::merge
