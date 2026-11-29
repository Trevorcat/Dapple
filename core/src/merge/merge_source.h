#pragma once
// Internal merge-to-session contract. Public SourceImage APIs remain explicit
// complete-host consumers; GPU results retain their canonical store instead.
#include "engine/exec/source_store.h"
#include "dapple/merge.h"
#include <array>
namespace dapple::mergeutil {
struct Source {
  std::shared_ptr<engine::SourceStore> pixels;
  ShotMetadata metadata;
  bool sceneReferred = true;
  // Optional shared backing for an explicit host materialization. A session and
  // its store can keep this same allocation, rather than duplicate full RGB.
  std::shared_ptr<SourceImage> host;
};
// CPU-only preparation may discover that a purported mosaic needs the complete
// decoder. Such work is deferred to ordered consumption instead of exceeding
// a speculative mosaic-only admission. Never published as a SourceStore.
struct PreparedInput {
  Source source;
  std::function<Result<SourceImage>()> deferredHost;
};
template<class Report> struct SourceResult { Source source; Report report; };
struct ScalarGuide { int width = 0, height = 0; std::vector<float> pixels;
  std::shared_ptr<const engine::DeviceImageLease> device; };
using RegistrationFn=Result<double>(*)(const std::shared_ptr<const engine::DeviceImageLease>&,
    const std::shared_ptr<const engine::DeviceImageLease>&,std::array<float,6>&,const MergeControl&);
void installRegistration(RegistrationFn);
bool deviceRegistrationAvailable();
Result<double> registerAffine(const std::shared_ptr<const engine::DeviceImageLease>&,
    const std::shared_ptr<const engine::DeviceImageLease>&,std::array<float,6>&,const MergeControl&);

// Common ordered input production. CPU preparation is safe on the single
// bounded prefetch worker; complete() alone may use the shared GPU context.
class SourceLoader {
 public:
  virtual ~SourceLoader() = default;
  virtual Result<PreparedInput> prepare(const std::filesystem::path&,const DecodeOptions&,const MergeControl&,bool defer=false)=0;
  virtual Result<Source> complete(PreparedInput&,const DecodeOptions&,const MergeControl&)=0;
  virtual void setConsumerReserve(std::function<std::uint64_t(int,int)> forecast) = 0;
  virtual std::uint64_t preparationPeak(const std::filesystem::path&,const DecodeOptions&) const=0;
};
using SourceLoaderFactory=std::unique_ptr<SourceLoader>(*)();
void installSourceLoaderFactory(SourceLoaderFactory factory);
std::unique_ptr<SourceLoader> makeSourceLoader();

// Only the heavy image policy varies; core/src/focus.cpp owns stages, validation,
// input order, alignment solve, reports and cancellation for both policies.
class FocusImageOps {
 public:
  virtual ~FocusImageOps() = default;
  // Algorithm-specific future scratch; decode admission belongs to SourceLoader.
  virtual std::uint64_t futureScratchReserve() const { return 0; }
  virtual std::uint64_t inputReserve(int,int) const { return UINT64_MAX; }
  virtual Result<void> initialize(const Source& base, const std::vector<std::pair<int,int>>& sizes, const MergeControl&) = 0;
  // Full ProPhoto log-luma first, then the original area reduction/5x5 Gaussian.
  virtual Result<ScalarGuide> registration(const Source&, const MergeControl&) = 0;
  virtual Result<bool> duplicate(const Source&, const MergeControl&) = 0;
  virtual Result<double> align(Source&, const std::array<float,6>& inverseAffine, const MergeControl&) = 0;
  virtual Result<void> accumulate(const Source&, bool base, const MergeControl&) = 0;
  virtual Result<void> finishLevel(int level, const MergeControl&) = 0;
  virtual Result<Source> finish(double& maximum, const MergeControl&) = 0;
};
using FocusImageOpsFactory = std::unique_ptr<FocusImageOps>(*)();
void installFocusImageOpsFactory(FocusImageOpsFactory factory);
Result<SourceResult<FocusReport>> mergeFocusSource(const std::vector<std::filesystem::path>& files,
  const FocusOptions& options, const MergeControl& control);
// Already-prepared immutable stores enter the same orchestration. No decode or
// speculative worker; callers retain ownership of their original sources.
Result<SourceResult<FocusReport>> mergeFocusSources(const std::vector<Source>& sources,
  const FocusOptions& options,const MergeControl& control);
}  // namespace dapple::mergeutil
