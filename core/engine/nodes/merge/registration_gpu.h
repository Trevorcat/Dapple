#pragma once
#include "engine/nodes/merge/merge_gpu.h"

namespace dapple::engine::gpu::merge {
enum class EccMotion { Affine, Homography };
// One ECC level; mask is optional R32F (positive values are valid). The caller
// owns pyramid construction and the initial inverse-map transform. Homography
// uses OpenCV's eight FP32 parameters; warp[8] is retained unchanged.
Result<double> transformECC(const Image& templateGuide, const Image& inputGuide,
    const Image& inputMask, std::array<float,9>& warp, EccMotion motion,
    int iterations, double epsilon, const Checkpoint& check = {});
// One OpenCV-compatible affine ECC level: scalar guides, default 5-tap blur,
// no input mask. Coordinates/parameter order, stopping and small FP32 solve
// follow the pinned OpenCV ECC implementation. All image work stays on Core.
Result<double> affineECC(const Image& templateGuide, const Image& inputGuide,
                         std::array<float,6>& warp, int iterations = 100,
                         double epsilon = 1e-6, const Checkpoint& check = {});
Result<double> affineECCPyramid(const Image& templateGuide, const Image& inputGuide,
    std::array<float,6>& warp, const Checkpoint& check = {});
}
