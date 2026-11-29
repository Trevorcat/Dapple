#pragma once
#include "engine/nodes/merge/merge_gpu.h"

namespace dapple::engine::gpu::merge {
// One OpenCV-compatible affine ECC level: scalar guides, default 5-tap blur,
// no input mask. Coordinates/parameter order, stopping and small FP32 solve
// follow the pinned OpenCV ECC implementation. All image work stays on Core.
Result<double> affineECC(const Image& templateGuide, const Image& inputGuide,
                         std::array<float,6>& warp, int iterations = 100,
                         double epsilon = 1e-6, const Checkpoint& check = {});
Result<double> affineECCPyramid(const Image& templateGuide, const Image& inputGuide,
    std::array<float,6>& warp, const Checkpoint& check = {});
}
