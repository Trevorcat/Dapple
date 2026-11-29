#pragma once
#include "src/merge/merge_source.h"
#include "merge_gpu.h"
namespace dapple::engine::gpu::merge {
void installSourceBackend();
Result<Image> deviceReducedL2(SourceStore&,const std::shared_ptr<Context>&,const Checkpoint& check={});
// Shared decoder-only admission prediction. Unknown layout returns zero;
// callers supply their algorithm's future temporary reserve separately.
std::uint64_t sourcePreparationPeak(const std::filesystem::path&,const DecodeOptions&);
// The same DecoderRegistry/LazyFull canonical path. RAW stays window backed;
// CPU-decoded/no-CFA RGB crosses to FP32 exactly once, never through half.
Result<mergeutil::Source> loadSource(const std::shared_ptr<Context>& context, const std::filesystem::path& file,
                                    const DecodeOptions& options, const MergeControl& control,
                                    const std::shared_ptr<SourceTransfers>& transfers);
Result<mergeutil::PreparedInput> prepareSource(const std::filesystem::path& file,const DecodeOptions& options,
    const MergeControl& control,const std::shared_ptr<SourceTransfers>& transfers,bool deferMosaicFallback=false);
Result<mergeutil::Source> completeSource(const std::shared_ptr<Context>& context,mergeutil::PreparedInput& input,
    const DecodeOptions& options,const MergeControl& control,const std::shared_ptr<SourceTransfers>& transfers,
    const std::function<std::uint64_t(int,int)>& consumerReserve = {});
Result<void> reuseTarget(Image& target, const std::shared_ptr<Context>& context, int width, int height,
                         hal::Format format, bool sceneReferred, const std::shared_ptr<SourceTransfers>& transfers);
Result<Image> sourceWindow(const mergeutil::Source& source, Window window, Image& privateTarget,
                           const Checkpoint& checkpoint = {});
}  // namespace dapple::engine::gpu::merge
