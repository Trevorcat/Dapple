#pragma once
#include "merge_gpu.h"
namespace dapple::engine::gpu::merge {
// Private mutable packed plane, using the existing device or an anonymous
// task-owned float backing when the shared budget cannot hold a fine level.
// No precision/level reduction; temporary storage has explicit transfer costs.
class Plane : public std::enable_shared_from_this<Plane> {
 public:
  static Result<std::shared_ptr<Plane>> create(std::shared_ptr<Context>,int width,int height,bool scene,
      std::shared_ptr<SourceTransfers> transfers={},bool temporary=false);
  ~Plane();
  int width() const;
  int height() const;
  bool temporary() const;
  std::shared_ptr<SourceTransfers> transfers() const;
  View recordView(GpuRecorder&) const;
  Result<void> normalize(const std::shared_ptr<Plane>& coarse={},const Checkpoint& check={});
  Result<Statistics> range(const Checkpoint& check={});
  Result<Image> load(Window,Image& reusableTarget,const Checkpoint& check={});
  Result<void> store(Window,const Image&,const Checkpoint& check={});
  Result<std::shared_ptr<SourceStore>> publish(ShotMetadata,std::optional<SourceRange> range={});
  Result<std::vector<float>> readPacked(Window);
  Result<void> writeRows(int y,const ImageF&);
 private:
  struct Impl;
  explicit Plane(std::unique_ptr<Impl>);
  std::unique_ptr<Impl> impl_;
};
}
