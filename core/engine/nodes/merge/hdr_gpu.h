#pragma once
#include "merge_gpu.h"
#include "src/merge/hdr_source.h"
namespace dapple::engine::gpu::merge {
std::unique_ptr<mergeutil::HdrPixels> makeHdrPixels(const MergeControl& control);
void installHdrBackend();
}
