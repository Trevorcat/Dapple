#pragma once

#include <functional>
#include <map>
#include "dapple/mosaic.h"
#include "engine/exec/source_store.h"

namespace dapple::engine::gpu {

// Allocation/retirement use the existing Context/Core, never a private device.
Result<std::shared_ptr<const DeviceImageLease>> allocateDeviceImage(
    const std::shared_ptr<Context>& context, int width, int height, hal::Format format,
    bool sceneReferred, std::shared_ptr<SourceTransfers> transfers = {});
bool completeDeviceImage(const std::shared_ptr<const DeviceImageLease>& lease);
Result<void> collectDeviceSources(const std::shared_ptr<Context>& context);
struct DeviceSourceCounters { std::uint64_t drainSubmits=0; };
DeviceSourceCounters deviceSourceCounters();
Result<std::shared_ptr<SourceImage>> windowGuide(SourceStore&,int longEdge,const ShotMetadata&);
Result<std::shared_ptr<SourceImage>> deviceGuide(const DeviceImageLease& lease, int longEdge, const ShotMetadata& metadata);

class DeviceSourceStore final : public SourceStore {
 public:
  using Materialize = std::function<Result<SourceImage>()>;
  DeviceSourceStore(std::shared_ptr<const DeviceImageLease> lease, ShotMetadata metadata,
                    Materialize materialize = {},std::optional<SourceRange> range = {});
  std::optional<SourceRange> knownRange() const override { return range_; }
  bool supportsDeviceWindows() const override { return true; }
  int width() const override { return lease_->width; }
  int height() const override { return lease_->height; }
  bool sceneReferred() const override { return lease_->sceneReferred; }
  std::uint64_t identity() const override { return identity_; }
  std::shared_ptr<const DeviceImageLease> deviceImage() override;
  bool canRetainArchive() const override { return true; }
  bool hasRecoveryBacking() const override;
  Result<void> setRecoveryBacking(std::shared_ptr<SourceStore>) override;
  Result<std::shared_ptr<const DeviceImageLease>> deviceWindow(int x, int y, int w, int h,
      const std::function<void()>& checkpoint = {}) override;
  Result<std::shared_ptr<const DeviceImageLease>> deviceWindowInto(int x,int y,int w,int h,
      const std::shared_ptr<const DeviceImageLease>& target,const std::function<void()>& checkpoint = {}) override;
  std::shared_ptr<SourceTransfers> transfers() const override { return lease_->transfers; }
  const float* window(int x, int y, int w, int h, std::size_t& pitch) override;
  const SourceImage* image() const override { return ready_.load(std::memory_order_acquire); }
  std::shared_ptr<const SourceImage> hostBacking() const override;
  bool attachHostBacking(const std::shared_ptr<SourceImage>& backing) override;
  // Film's exact level-2 source is not implemented by the resident path yet.
  const ReducedL2* reducedL2() override { return nullptr; }
  bool hasGuide() const override { return true; }
  Result<std::shared_ptr<SourceImage>> guide(int longEdge) override;
  Result<std::shared_ptr<SourceImage>> guideFromWorking(int workingEdge, int guideEdge) override;
  Result<std::shared_ptr<const SourceImage>> materializeHost() override;
  Result<ImageF> readRows(int y,int rows) override;

 private:
  // A lease whose image was allocated by another Context cannot be uploaded,
  // read or bound by this store's Context; reject it before touching handles.
  bool contextOwnsLease() const {
    return !lease_->ownerContext || lease_->ownerContext == lease_->context;
  }
  std::shared_ptr<SourceStore> recovery() const;
  mutable std::mutex recoveryMutex_;
  std::shared_ptr<SourceStore> recovery_;
  std::shared_ptr<const DeviceImageLease> lease_;
  ShotMetadata metadata_;
  std::optional<SourceRange> range_;
  Materialize materialize_;
  std::uint64_t identity_;
  std::once_flag once_;
  std::mutex windowMutex_;
  ImageF windowPixels_;
  std::shared_ptr<SourceImage> host_ = std::make_shared<SourceImage>();
  mutable std::mutex backingMutex_;
  std::atomic<const SourceImage*> ready_{nullptr};
  SourceGuideCache guides_;
};

// CPU codec output uses the same bounded window contract. It owns only host
// backing; caller-owned GPU window targets are reusable and never full-size by
// implication. Construction and metadata queries allocate no GPU resources.
std::shared_ptr<SourceStore> hostWindowSource(std::shared_ptr<const SourceImage> source,
                                            std::shared_ptr<SourceTransfers> transfers = {});

// Same LazyFull recipe and canonical finish as the normal decoder; no separate decoder framework.
Result<std::shared_ptr<DeviceSourceStore>> canonicalDeviceSource(const LazyFull& recipe);
// Exact lazy, bounded canonical windows from the same Mosaic/LazyFull recipe.
// Metadata and construction do not reconstruct or allocate a full RGB image.
Result<std::shared_ptr<SourceStore>> canonicalWindowSource(const LazyFull& recipe, std::shared_ptr<SourceTransfers> transfers = {});

}  // namespace dapple::engine::gpu
