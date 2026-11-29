#pragma once
#include "dapple/result.h"
#include <cstdint>
#include <filesystem>
#include <string>

namespace dapple {
// Header-only LibRaw layout probe, not a decode and not a brand dispatch.
// Zero estimate means the unpack allocation family is not bounded here.
struct RawPreparationInfo {
  int rawWidth=0,rawHeight=0,activeWidth=0,activeHeight=0;
  std::uint64_t rowBytes=0,rawAllocationBytes=0,mosaicCopyBytes=0,metadataBytes=0,planningPeakBytes=0;
  bool scalar16=false;
  std::string reason;
};
Result<RawPreparationInfo> probeRawPreparation(const std::filesystem::path&);
} // namespace dapple
