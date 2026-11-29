#pragma once
// SourceStore: where an executor gets the full-resolution source pixels from (docs/engine/pipeline-architecture.md 5.6, 5.9
// "resident data is reconstructible from SourceStore"). The GPU executor keeps a device copy (RGBA16F) of what it reads here
// and re-creates it after a device loss; a streaming export asks for one window per tile and never holds the whole picture.
//
// MemorySourceStore is the in-memory implementation (the decoded SourceImage of the session). A file backed / tiled store
// (out-of-core RAW, 100 MP) implements the same three calls.
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <functional>
#include <stdexcept>
#include <optional>
#include <algorithm>
#include <map>
#include <list>

#include "dapple/decoder.h"
#include "engine/hal/hal.h"
#include "engine/exec/reduce_l2.h"

namespace dapple::engine {

namespace gpu { class Context; }

struct SourceTransfers {
  std::atomic<std::uint64_t> imageAllocations{0};
  std::atomic<std::uint64_t> recordedSourceWindows{0},recordedSourcePixels{0};
  std::atomic<std::uint64_t> sourceWindows{0}, sourceWindowPixels{0}, sourceWindowNs{0};
  std::atomic<std::uint64_t> reconstructionWindows{0}, reconstructionPixels{0};
  std::atomic<std::uint64_t> reconstructionPrepNs{0}, reconstructionSetupNs{0}, reconstructionQueueNs{0}, reconstructionWaitNs{0}, reconstructionTurnWaitNs{0};
  std::atomic<std::uint64_t> spillReads{0},spillWrites{0},spillReadBytes{0},spillWriteBytes{0};
  std::atomic<std::uint64_t> archiveReadbacks{0}, archiveReadbackBytes{0};
  std::atomic<std::uint64_t> hostWindowReads{0},hostWindowBytes{0};
  std::atomic<std::uint64_t> hostMaterializations{0}, sourceUploads{0}, sourceUploadBytes{0};
  std::atomic<std::uint64_t> sourceReadbacks{0}, sourceReadbackBytes{0};
  std::atomic<std::uint64_t> mosaicUploads{0}, mosaicUploadBytes{0};
  std::atomic<std::uint64_t> finalReadbacks{0}, finalReadbackBytes{0};
  std::atomic<std::uint64_t> guideReadbacks{0}, guideReadbackBytes{0}, scalarReadbacks{0}, scalarReadbackBytes{0};
};

// Read-only, completed pixels. The lifetime owner alone retires this image on
// its original generation; borrowers must never retire the adopted handle.
struct DeviceImageLease {
  std::shared_ptr<gpu::Context> context;       // the Context that currently binds this view
  std::shared_ptr<gpu::Context> ownerContext;  // the Context that allocated the image
  std::uint64_t epoch = 0;
  hal::ImageH image;
  int width = 0, height = 0;
  bool sceneReferred = true;
  std::shared_ptr<const void> lifetime;
  std::shared_ptr<SourceTransfers> transfers;
  std::shared_ptr<std::atomic<bool>> completed;
};

// Immutable views share one bounded LRU policy across device/file/host stores.
// Retain the editor's active 256/512/1024/1280/2048 specifications rather than
// evicting the numerically smallest edge on every transition.
class SourceGuideCache {
 public:
  template<class Make> Result<std::shared_ptr<SourceImage>> get(int edge,Make&& make) {
    if(edge<=0)return fail("invalid source guide extent");
    std::lock_guard lock(mutex_);
    if(auto found=images_.find(edge);found!=images_.end()){
      recent_.remove(edge);recent_.push_front(edge);return found->second;
    }
    auto result=make();if(!result)return std::unexpected(result.error());
    const auto bytes=(*result)->linear.data.size()*sizeof(float);
    constexpr std::size_t limit=128u<<20;
    if(bytes>limit)return result;
    images_[edge]=*result;recent_.push_front(edge);bytes_+=bytes;
    while(images_.size()>6||bytes_>limit){int old=recent_.back();recent_.pop_back();
      auto found=images_.find(old);bytes_-=found->second->linear.data.size()*sizeof(float);images_.erase(found);}
    return result;
  }
 private:
  std::mutex mutex_;std::map<int,std::shared_ptr<SourceImage>> images_;std::list<int> recent_;std::size_t bytes_=0;
};

struct SourceRange { float minimum=0,maximum=0;std::uint64_t finiteValues=0; };
class SourceStore {
 public:
  virtual ~SourceStore() = default;
  virtual int width() const = 0;
  virtual int height() const = 0;
  virtual bool sceneReferred() const = 0;
  // Changes whenever the pixels (or their geometry) change; executors key their resident copies on it.
  virtual std::uint64_t identity() const = 0;
  // Called outside device turns. Metadata/lease lookup must not materialize host RGB.
  virtual bool supportsDeviceWindows() const { return false; }
  virtual std::shared_ptr<const DeviceImageLease> deviceImage() { return {}; }
  // The window's lease is local (0,0 .. w,h); the caller retains its global
  // origin. Called outside turns, just like deviceImage/window. Unsupported is
  // explicit, never a fake CPU image with dimensions but no pixel storage.
  virtual Result<std::shared_ptr<const DeviceImageLease>> deviceWindow(int x, int y, int w, int h,
      const std::function<void()>& checkpoint = {}) {
    if (checkpoint) checkpoint();
    if (x == 0 && y == 0 && w == width() && h == height())
      if (auto image = deviceImage()) return image;
    return fail("source does not support a device window");
  }
  // A merge job may keep a bounded private target and refill it only after all
  // borrowers of its previous contents finished. Published stores never refill
  // their read-only source lease. Unsupported preserves the ordinary window API.
  virtual Result<std::shared_ptr<const DeviceImageLease>> deviceWindowInto(int, int, int, int,
      const std::shared_ptr<const DeviceImageLease>&, const std::function<void()>& = {}) { return fail("source does not support a reusable device window"); }
  virtual std::shared_ptr<SourceTransfers> transfers() const { return {}; }
  // Between job phases, outside turns. This releases only private reusable
  // producer windows; canonical pixels/recipes and published leases survive.
  virtual void releaseDeviceWindows() {}
  // Linear ProPhoto float RGB of the window [x0, x0 + w) x [y0, y0 + h), `pitchFloats` floats between rows. The pointer stays
  // valid until the next call on this store. Null = the window cannot be read (the executor reports a transient failure).
  // A call may take as long as a demosaic of a band (BandSourceStore): the GPU executor never calls it inside a device turn of a tile.
  virtual const float* window(int x0, int y0, int w, int h, std::size_t& pitchFloats) = 0;
  // The CPU image when the store is memory backed (bakes of the table nodes read it); null otherwise.
  virtual bool canRetainArchive() const { return false; }
  virtual bool hasRecoveryBacking() const { return true; }
  virtual Result<void> setRecoveryBacking(std::shared_ptr<SourceStore>) { return fail("source does not accept recovery backing"); }
  virtual std::optional<SourceRange> knownRange() const { return {}; }
  virtual const SourceImage* image() const {
    if(!explicitHostReady_.load(std::memory_order_acquire))return nullptr;
    std::lock_guard<std::mutex> lock(explicitHostMtx_);return explicitHost_.get();
  }
  virtual std::shared_ptr<const SourceImage> hostBacking() const {
    if(!explicitHostReady_.load(std::memory_order_acquire))return {};
    std::lock_guard<std::mutex> lock(explicitHostMtx_);return explicitHost_;
  }
  virtual bool attachHostBacking(const std::shared_ptr<SourceImage>& backing) {
    if(!backing)return false;
    if(auto current=hostBacking();current&&current.get()!=backing.get())return false;
    std::lock_guard<std::mutex> lock(explicitHostMtx_);
    if(explicitHost_&&explicitHost_!=backing)return false;
    explicitHost_=backing;
    if(backing->linear.width==width()&&backing->linear.height==height()&&
        backing->linear.data.size()==std::size_t(width())*height()*3)
      explicitHostReady_.store(true,std::memory_order_release);
    return true;
  }
  virtual bool hasGuide() const { return false; }
  virtual Result<std::shared_ptr<SourceImage>> guide(int) { return fail("source has no bounded guide capability"); }
  // Strict two-level area guide: canonical -> workingEdge (long edge) -> guideEdge (long edge).
  // The default implementation reads only the canonical rows needed for one output row at a
  // time; device stores override it to keep both reductions on the GPU. Same-size requests may
  // borrow the existing bounded guide.
  virtual Result<std::shared_ptr<SourceImage>> guideFromWorking(int workingEdge, int guideEdge);
  // Explicit full-host boundary. Never called by metadata or device lease
  // lookup, and never while a caller holds a device turn/store mutex.
  virtual Result<std::shared_ptr<const SourceImage>> materializeHost() {
    std::lock_guard<std::mutex> materializeLock(explicitMaterializeMtx_);
    auto backing=hostBacking();
    if(backing&&backing->linear.width==width()&&backing->linear.height==height()&&
        backing->linear.data.size()==std::size_t(width())*height()*3)return backing;
    std::shared_ptr<SourceImage> writable;
    {std::lock_guard<std::mutex> lock(explicitHostMtx_);writable=explicitHost_;}
    if(!writable)return fail("source has no shared host backing");
    if(width()<=0||height()<=0||std::uint64_t(width())*height()>SIZE_MAX/3)
      return fail("invalid source materialization extent");
    ImageF pixels(width(),height());
    for(int y=0;y<height();y+=64){
      const int count=std::min(64,height()-y);
      auto rows=readRows(y,count);if(!rows)return std::unexpected(rows.error());
      if(rows->width!=width()||rows->height!=count||rows->data.size()!=std::size_t(width())*count*3)
        return fail("invalid source materialization band");
      for(float value:rows->data)if(!std::isfinite(value))return fail("source contains non-finite colors");
      std::copy_n(rows->data.data(),rows->data.size(),pixels.row(y));
    }
    // Metadata is initialized by the source owner and remains immutable.
    writable->linear=std::move(pixels);
    explicitHostReady_.store(true,std::memory_order_release);
    if(auto counts=transfers())++counts->hostMaterializations;
    return std::shared_ptr<const SourceImage>(std::move(writable));
  }
  // Explicit bounded host consumer (archive/codec), independent of full
  // materialization/readiness. Device stores override with a band readback.
  virtual Result<ImageF> readRows(int y,int rows) {
    if (y<0 || rows<=0 || rows>height()-y) return fail("invalid source row band");
    std::size_t pitch=0;
    const float* pixels=window(0,y,width(),rows,pitch);
    if (!pixels) return fail("source row band is unavailable");
    ImageF result(width(),rows);
    for (int row=0;row<rows;++row)
      std::copy_n(pixels+std::size_t(row)*pitch,std::size_t(width())*3,result.row(row));
    return result;
  }
  // The level-2 box reduction of the picture (reduce_l2.h): the film's low planes are built from it (section 59). Computed once from window() in bands of 512
  // rows and kept with the store (a store whose pixels change calls invalidateReduced()); a streamed store hands over what its analysis pass made.
  virtual const ReducedL2* reducedL2() {
    std::lock_guard<std::mutex> lk(l2Mtx_);
    if (!l2_) {
      auto r = std::make_unique<ReducedL2>();
      const int W = width(), H = height();
      r->init(W, H);
      for (int y = 0; y < H; y += 512) {
        const int n = std::min(512, H - y);
        std::size_t pitch = 0;
        const float* p = window(0, y, W, n, pitch);
        if (!p) return nullptr;
        reduceL2Rows(p, pitch, W, y, y + n, *r);
      }
      l2_ = std::move(r);
    }
    return l2_.get();
  }

 protected:
  void invalidateReduced() {
    std::lock_guard<std::mutex> lk(l2Mtx_);
    l2_.reset();
  }

 private:
  mutable std::mutex explicitHostMtx_;
  std::mutex explicitMaterializeMtx_;
  std::shared_ptr<SourceImage> explicitHost_;
  std::atomic<bool> explicitHostReady_{false};
  std::mutex l2Mtx_;
  std::unique_ptr<ReducedL2> l2_;
};

class MemorySourceStore final : public SourceStore {
 public:
  explicit MemorySourceStore(const SourceImage& img) : img_(img), id_(next()) {}
  explicit MemorySourceStore(std::shared_ptr<const SourceImage> image)
      : owned_(std::move(image)), img_(require(owned_)), id_(next()) {}
  int width() const override { return img_.linear.width; }
  int height() const override { return img_.linear.height; }
  bool sceneReferred() const override { return img_.sceneReferred; }
  std::uint64_t identity() const override { return id_; }
  const float* window(int x0, int y0, int w, int h, std::size_t& pitchFloats) override {
    if (x0 < 0 || y0 < 0 || w <= 0 || h <= 0 || w > img_.linear.width-x0 || h > img_.linear.height-y0 ||
        std::uint64_t(std::max(0,img_.linear.width))*std::max(0,img_.linear.height)>SIZE_MAX/3 ||
        img_.linear.data.size()!=std::size_t(img_.linear.width)*img_.linear.height*3) return nullptr;
    pitchFloats = std::size_t(img_.linear.width) * 3;
    return img_.linear.data.data() + (std::size_t(y0) * img_.linear.width + std::size_t(x0)) * 3;
  }
  const SourceImage* image() const override { return &img_; }
  std::shared_ptr<const SourceImage> hostBacking() const override { return owned_; }
  // The pixels were replaced in place (HDR merge result stored in the same SourceImage): resident copies are stale.
  void touch() {
    id_ = next();
    invalidateReduced();
  }

 private:
  static const SourceImage& require(const std::shared_ptr<const SourceImage>& image) {
    if (!image) throw std::invalid_argument("memory source requires host backing");
    return *image;
  }
  static std::uint64_t next() {
    static std::atomic<std::uint64_t> n{1};
    return n.fetch_add(1);
  }
  std::shared_ptr<const SourceImage> owned_;
  const SourceImage& img_;
  std::uint64_t id_;
};

}  // namespace dapple::engine
