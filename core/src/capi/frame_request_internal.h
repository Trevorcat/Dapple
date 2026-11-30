#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <exception>
#include <functional>
#include <limits>
#include <stdexcept>
#include <utility>

#include "dapple/dapple_c.h"
#include "engine/nodes/point/frame_options.h"

namespace capi {

// The render thread's single borrowed task. Its mutex publishes the result.
struct FrameSubmission {
  const std::function<void()>* job = nullptr;
  std::exception_ptr error;

  void execute() {
    try {
      (*job)();
    } catch (...) {
      error = std::current_exception();
    }
  }

  void rethrow() {
    const auto failure = std::exchange(error, {});
    if (failure) std::rethrow_exception(failure);
  }
};

struct FrameRegionRequest {
  dapple::RenderRegion region;
  int sourceLongEdge = 0;
  bool hasRegion = false;
};

inline FrameRegionRequest frameRegionRequest(const DappleFrameRequest& rq, int own) {
  FrameRegionRequest result;
  result.sourceLongEdge = rq.long_edge > 0 ? std::min(rq.long_edge, own) : own;
  for (const float coordinate : rq.region) {
    if (!std::isfinite(coordinate)) throw std::invalid_argument("frame region coordinates must be finite");
    result.hasRegion = result.hasRegion || coordinate != 0.f;
  }
  if (!result.hasRegion) return result;
  if (rq.region[0] < 0.f || rq.region[1] < 0.f || rq.region[2] > 1.f || rq.region[3] > 1.f ||
      rq.region[2] <= rq.region[0] || rq.region[3] <= rq.region[1]) {
    throw std::invalid_argument("frame region must be normalized with positive area");
  }
  result.region = {rq.region[0], rq.region[1], rq.region[2], rq.region[3], std::max(1, rq.region_long_edge)};
  constexpr double maxOutputEdgeForIntGeometry = double(std::numeric_limits<int>::max()) /
                                                 (1.0 + 4.0 * std::numeric_limits<float>::epsilon());
  if (double(result.region.outLongEdge) > maxOutputEdgeForIntGeometry) {
    throw std::invalid_argument("frame region output extent is out of range");
  }
  const float fraction = std::max(result.region.x1 - result.region.x0, result.region.y1 - result.region.y0);
  // Keep the original float arithmetic, but clamp before narrowing or aligning.
  const float need = std::ceil(float(result.region.outLongEdge) / std::max(fraction, 1e-3f) * 1.15f);
  if (!std::isfinite(need) || double(need) >= double(own)) {
    result.sourceLongEdge = own;
  } else {
    const auto aligned = (static_cast<std::int64_t>(need) + 31) / 32 * 32;
    result.sourceLongEdge = static_cast<int>(std::min<std::int64_t>(own, aligned));
  }
  return result;
}

}  // namespace capi
