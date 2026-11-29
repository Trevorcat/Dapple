#include "engine/exec/device_source.h"
#include "engine/exec/gpu_executor.h"
#include "engine/nodes/gpu_common.h"
#include "engine/nodes/demosaic/demosaic_backend.h"
#include "engine/nodes/merge/source_gpu.h"
#include "engine/nodes/demosaic/demosaic_desc.h"
#include "engine/nodes/demosaic/demosaic_session.h"
#include "src/pipeline/export_stream.h"
#include "src/image/resize_rows.h"
#include <cstring>
#include <cstdio>
#include <stdexcept>
#include <optional>
#include <cmath>

namespace dapple::engine::gpu {
namespace {
std::atomic<std::uint64_t> nextDeviceIdentity{std::uint64_t(1) << 63};
std::atomic<std::uint64_t> drainSubmits{0};
constexpr std::uint64_t waitNs = 30ull * 1000 * 1000 * 1000;
struct ImageOwner {
  std::shared_ptr<Context> context;
  Core* core = nullptr;
  hal::ImageH image;
  ~ImageOwner() { if (core && image) core->retire(image); }
};
struct BufferOwner {
  Core* core;
  hal::BufferH buffer;
  ~BufferOwner() { if (buffer) core->retire(buffer); }
};
// A bounded empty submission fences releases that happened after the previous
// pass. This uses queue ordering/polling, not per-pass waitIdle, and prevents a
// producer-only sequence from depending on a later editor frame to collect.
Result<void> drainRetired(Core& core) {
  core.collect();
  if (!core.retiredCount()) return {};
  auto& dev = core.dev(); auto command = dev.begin();
  if (!command) return fail(dev.lastError());
  ++drainSubmits;
  hal::FenceH fence; auto status = dev.submit(*command, &fence);
  if (status == hal::Status::Ok) status = dev.wait(fence, waitNs);
  if (status != hal::Status::Ok) return fail(dev.lastError());
  core.submitted(fence); core.collect();
  return {};
}
Result<void> drainContext(const std::shared_ptr<Context>& context) {
  DeviceTurn turn(context->gate(), DeviceGate::Prio::Background, "source deferred collection");
  return drainRetired(context->core());
}
float fromHalf(std::uint16_t half) {
  const unsigned sign = unsigned(half & 0x8000) << 16;
  unsigned exponent = (half >> 10) & 31, mantissa = half & 1023, bits;
  if (exponent == 0) {
    if (!mantissa) bits = sign;
    else { int shift = 0; while (!(mantissa & 1024)) { mantissa <<= 1; ++shift; }
      bits = sign | unsigned(127 - 14 - shift) << 23 | (mantissa & 1023) << 13; }
  } else bits = sign | ((exponent == 31 ? 255u : exponent + 112) << 23) | mantissa << 13;
  float value; std::memcpy(&value, &bits, 4); return value;
}
Result<SourceImage> readHost(const DeviceImageLease& lease, const ShotMetadata& metadata, bool guide = false,int firstRow=0,int rows=0,bool archive=false,int firstColumn=0,int columns=0) {
  if (lease.ownerContext && lease.ownerContext != lease.context)
    return fail("device source lease belongs to another Context");
  if (!rows) rows=lease.height;
  if (!columns) columns=lease.width;
  if (firstRow<0 || rows<=0 || rows>lease.height-firstRow || firstColumn<0 || columns<=0 || columns>lease.width-firstColumn) return fail("invalid device readback band");
  DeviceTurn turn(lease.context->gate(), DeviceGate::Prio::Background, "explicit source materialize");
  if (lease.context->epoch() != lease.epoch) return fail("device source generation changed");
  auto& core = lease.context->core(); auto& dev = core.dev();
  const auto bytes = std::uint64_t(columns) * rows * hal::bytesPerTexel(lease.image.fmt);
  BufferOwner readback{&core, {}};
  auto status = dev.createBuffer({bytes, hal::MemKind::Readback, false}, &readback.buffer);
  if (status != hal::Status::Ok) return fail(dev.lastError());
  auto command = dev.begin(); if (!command) return fail(dev.lastError());
  command->copyImageToBuffer(lease.image, readback.buffer,
                            {std::uint32_t(firstColumn),std::uint32_t(firstRow),std::uint32_t(columns),std::uint32_t(rows)},0);
  hal::FenceH fence; status = dev.submit(*command, &fence);
  if (status == hal::Status::Ok) status = dev.wait(fence, waitNs);
  if (status != hal::Status::Ok) return fail(dev.lastError());
  core.submitted(fence); dev.invalidate(readback.buffer, 0, bytes);
  if (lease.transfers) {
    if (archive) { ++lease.transfers->archiveReadbacks; lease.transfers->archiveReadbackBytes += bytes; }
    else if (guide) { ++lease.transfers->guideReadbacks; lease.transfers->guideReadbackBytes += bytes; }
    else { ++lease.transfers->sourceReadbacks; lease.transfers->sourceReadbackBytes += bytes; }
  }
  // Only the CPU copy/conversion runs outside the turn; owner and buffer remain alive.
  command.reset();
  turn.release();
  SourceImage source; source.meta = metadata; source.sceneReferred = lease.sceneReferred;
  source.linear = ImageF(columns, rows);
  for (std::size_t i = 0; i < std::size_t(columns) * rows; ++i)
    for (int c = 0; c < 3; ++c)
      source.linear.data[i * 3 + c] = lease.image.fmt == hal::Format::RGBA32F
          ? static_cast<const float*>(readback.buffer.mapped)[i * 4 + c]
          : fromHalf(static_cast<const std::uint16_t*>(readback.buffer.mapped)[i * 4 + c]);
  return source;
}
}

// Single eligibility rule shared by allocation and the guide preflight. It returns the texel
// bytes only when the existing device limits admit the image; callers do not invent thresholds.
Result<std::uint64_t> deviceImageBytes(const hal::DeviceCaps& caps,int width,int height,hal::Format format){
  if(width<=0||height<=0)return fail("invalid device image extent");
  if(format!=hal::Format::RGBA32F&&format!=hal::Format::RGBA16F&&format!=hal::Format::R32F)
    return fail("invalid device source extent/format");
  if(std::uint64_t(width)>UINT64_MAX/std::uint64_t(height))return fail("device source size overflow");
  const auto pixels=std::uint64_t(width)*std::uint64_t(height);
  if(pixels>UINT64_MAX/hal::bytesPerTexel(format))return fail("device source size overflow");
  const auto bytes=pixels*hal::bytesPerTexel(format);
  if(std::uint32_t(width)>caps.maxImage2D||std::uint32_t(height)>caps.maxImage2D||
     !caps.format[int(format)].sampled||!caps.format[int(format)].storageWrite||
     bytes>std::min<std::uint64_t>(std::uint64_t(double(caps.deviceLocalBytes)*.35),1536ull<<20))
    return fail("device source extent/format unsupported");
  return bytes;
}

Result<std::shared_ptr<const DeviceImageLease>> allocateDeviceImage(
    const std::shared_ptr<Context>& context, int width, int height, hal::Format format,
    bool sceneReferred, std::shared_ptr<SourceTransfers> transfers) {
  if (!context || width <= 0 || height <= 0 ||
      (format != hal::Format::RGBA32F && format != hal::Format::RGBA16F && format != hal::Format::R32F)) return fail("invalid device source extent/format");
  const auto pixels = std::uint64_t(width) * height;
  if (pixels > UINT64_MAX / hal::bytesPerTexel(format)) return fail("device source size overflow");
  const auto bytes = pixels * hal::bytesPerTexel(format);
  if (auto collected = drainContext(context); !collected) return std::unexpected(collected.error());
  const auto budget = xstream::gpuBudget().bytes;
  if (!budget || bytes > budget || (128ull << 20) > budget - bytes) return fail("device source allocation declined by shared budget");
  DeviceTurn turn(context->gate(), DeviceGate::Prio::Background, "device source allocation");
  auto& core = context->core(); auto& dev = core.dev();
  const auto& caps = dev.caps();
  auto eligible = deviceImageBytes(caps, width, height, format);
  if (!eligible) return std::unexpected(eligible.error());
  auto owner = std::make_shared<ImageOwner>(); owner->context = context; owner->core = &core;
  if (dev.createImage({format, std::uint32_t(width), std::uint32_t(height), 1}, &owner->image) != hal::Status::Ok)
    return fail(dev.lastError());
  auto lease = std::make_shared<DeviceImageLease>();
  lease->context = context; lease->ownerContext = context; lease->epoch = context->epoch(); lease->image = owner->image;
  lease->width = width; lease->height = height; lease->sceneReferred = sceneReferred;
  lease->lifetime = owner; lease->transfers = transfers ? std::move(transfers) : std::make_shared<SourceTransfers>();
  ++lease->transfers->imageAllocations;
  lease->completed = std::make_shared<std::atomic<bool>>(false);
  return lease;
}

bool completeDeviceImage(const std::shared_ptr<const DeviceImageLease>& lease) {
  if (!lease || !lease->context || !lease->completed) return false;
  DeviceTurn turn(lease->context->gate(), DeviceGate::Prio::Background, "publish device source");
  if (lease->context->epoch() != lease->epoch) return false;
  lease->completed->store(true, std::memory_order_release);
  return true;
}
Result<void> collectDeviceSources(const std::shared_ptr<Context>& context){
  if(!context)return fail("source collection has no context");return drainContext(context);
}
DeviceSourceCounters deviceSourceCounters(){return {drainSubmits.load()};}

DeviceSourceStore::DeviceSourceStore(std::shared_ptr<const DeviceImageLease> lease, ShotMetadata metadata, Materialize materialize,std::optional<SourceRange> range)
    : lease_(std::move(lease)), metadata_(std::move(metadata)), range_(range), materialize_(std::move(materialize)),
      identity_(nextDeviceIdentity.fetch_add(1)) {
  if (!lease_ || !lease_->context || !lease_->lifetime || !lease_->image || !lease_->completed ||
      !lease_->completed->load(std::memory_order_acquire) || lease_->width <= 0 || lease_->height <= 0 ||
      lease_->image.w < std::uint32_t(lease_->width) || lease_->image.h < std::uint32_t(lease_->height) ||
      lease_->image.d != 1 || (lease_->image.fmt != hal::Format::RGBA16F && lease_->image.fmt != hal::Format::RGBA32F))
    throw std::invalid_argument("incomplete or incompatible device source lease");
  host_->meta=metadata_;host_->sceneReferred=lease_->sceneReferred;
}

std::shared_ptr<SourceStore> DeviceSourceStore::recovery() const {
  std::lock_guard lock(recoveryMutex_);return recovery_;
}
std::shared_ptr<const DeviceImageLease> DeviceSourceStore::deviceImage(){
  return contextOwnsLease() && lease_->context&&lease_->epoch==lease_->context->epoch()?lease_:nullptr;
}
bool DeviceSourceStore::hasRecoveryBacking()const{return bool(recovery());}
Result<void> DeviceSourceStore::setRecoveryBacking(std::shared_ptr<SourceStore> backing){
  if(!backing||backing.get()==this||backing->width()!=width()||backing->height()!=height()||backing->sceneReferred()!=sceneReferred())
    return fail("incompatible canonical recovery backing");
  std::lock_guard lock(recoveryMutex_);if(!recovery_)recovery_=std::move(backing);return {};
}
Result<std::shared_ptr<const SourceImage>> DeviceSourceStore::materializeHost() {
  if (!contextOwnsLease()) return fail("device source lease belongs to another Context");
  try {
    std::call_once(once_, [&] {
      std::lock_guard<std::mutex> backingLock(backingMutex_);
      // One immutable canonical pixel source: read the existing lease while
      // valid. The recipe is recovery only, not a second decode of live pixels.
      const bool live=lease_->context&&lease_->epoch==lease_->context->epoch();
      if(!live)if(auto backing=recovery()){
        if(backing->attachHostBacking(host_)){
          auto restored=backing->materializeHost();if(!restored)throw std::runtime_error(restored.error().message);
          if((*restored).get()!=host_.get())throw std::runtime_error("recovery returned a different host owner");
          ready_.store(host_.get(),std::memory_order_release);if(lease_->transfers)++lease_->transfers->hostMaterializations;return;
        }
        if(!materialize_)throw std::runtime_error("recovery backing cannot share host pixels");
      }
      auto source=live?readHost(*lease_,metadata_):materialize_?materialize_():Result<SourceImage>(fail("canonical source generation is unavailable"));
      if (!source) throw std::runtime_error(source.error().message);
      if (source->linear.width != width() || source->linear.height != height() ||
          source->linear.data.size() != std::size_t(width()) * height() * 3)
        throw std::runtime_error("device source materializer returned incompatible pixels");
      if (source->sceneReferred != lease_->sceneReferred)
        throw std::runtime_error("device source materializer changed color semantics");
      for (float value : source->linear.data)
        if (!std::isfinite(value)) throw std::runtime_error("device source contains non-finite colors");
      // Metadata remains immutable while the shared backing acquires its pixels.
      host_->linear = std::move(source->linear);
      ready_.store(host_.get(), std::memory_order_release);
      materialize_ = {};
      if (lease_->transfers) ++lease_->transfers->hostMaterializations;
    });
    return std::shared_ptr<const SourceImage>(host_);
  } catch (const std::exception& error) { return fail(error.what()); }
}
Result<ImageF> DeviceSourceStore::readRows(int y,int rows) {
  if (!contextOwnsLease()) return fail("device source lease belongs to another Context");
  if(lease_->epoch!=lease_->context->epoch())if(auto backing=recovery())return backing->readRows(y,rows);
  if (auto backing=hostBacking()) {
    if (y<0 || rows<=0 || rows>height()-y) return fail("invalid source row band");
    ImageF output(width(),rows);
    std::copy_n(backing->linear.row(y),output.data.size(),output.data.data());
    return output;
  }
  auto source=readHost(*lease_,metadata_,false,y,rows,true);
  if (!source) return std::unexpected(source.error());
  return std::move(source->linear);
}
const float* DeviceSourceStore::window(int x, int y, int w, int h, std::size_t& pitch) {
  if (!contextOwnsLease()) return nullptr;
  if (x < 0 || y < 0 || w <= 0 || h <= 0 || w > width() - x || h > height() - y) return nullptr;
  if (auto host=hostBacking()) {
    pitch=std::size_t(width())*3;
    return host->linear.row(y)+std::size_t(x)*3;
  }
  if(lease_->epoch!=lease_->context->epoch())if(auto backing=recovery())return backing->window(x,y,w,h,pitch);
  std::lock_guard<std::mutex> lock(windowMutex_);
  auto band=readHost(*lease_,metadata_,false,y,h,false,x,w);
  if (!band) return nullptr;
  windowPixels_=std::move(band->linear);
  pitch=std::size_t(w)*3;
  return windowPixels_.data.data();
}
std::shared_ptr<const SourceImage> DeviceSourceStore::hostBacking() const {
  std::lock_guard<std::mutex> lock(backingMutex_);return ready_.load(std::memory_order_acquire)?host_:nullptr;
}
bool DeviceSourceStore::attachHostBacking(const std::shared_ptr<SourceImage>& backing) {
  if(!backing)return false;std::lock_guard<std::mutex> lock(backingMutex_);
  if(ready_.load(std::memory_order_acquire))return host_==backing;
  host_=backing;return true;
}

namespace {
struct SourceU { std::int32_t src[4]{}, dst[4]{}; };
Result<void> sourcePass(const DeviceImageLease& input, const DeviceImageLease& output,
                        const char* name, int flip = 0, bool inPlace = false, int offsetY = 0) {
  if (input.context.get() != output.context.get() || input.epoch != output.epoch) return fail("foreign source pass target");
  DeviceTurn turn(input.context->gate(), DeviceGate::Prio::Background, name);
  if (input.context->epoch() != input.epoch) return fail("device source generation changed");
  auto& core = input.context->core(); auto& dev = core.dev();
  auto command = dev.begin(); if (!command) return fail(dev.lastError());
  GpuGraph graph(dev, core.pool()); std::string error; GpuRecorder recorder(dev, graph, error);
  const auto pipeline = recorder.pl(name, {}); if (!pipeline) return fail(error);
  SourceU u; u.src[0] = input.width; u.src[1] = input.height; u.src[2] = flip;
  u.src[3] = offsetY;
  u.dst[0] = output.width; u.dst[1] = output.height;
  if (inPlace) {
    const auto image = graph.external(output.image);
    graph.dispatch(name, pipeline, {GpuGraph::R(image), GpuGraph::RW(image)}, recorder.gx(output.width), recorder.gy(output.height), &u, sizeof u);
  }
  else graph.dispatch(name, pipeline, {GpuGraph::R(graph.external(input.image)), GpuGraph::W(graph.external(output.image))},
                      recorder.gx(output.width), recorder.gy(output.height), &u, sizeof u);
  hal::FenceH fence; auto status = runGraph(dev, graph, *command, &fence, error);
  if (status == hal::Status::Ok) status = dev.wait(fence, waitNs);
  if (status != hal::Status::Ok) return fail(error.empty() ? dev.lastError() : error);
  core.submitted(fence); core.collect(); output.completed->store(true, std::memory_order_release);
  return {};
}

Result<std::vector<float>> sourceLuma(const DeviceImageLease& input) {
  DeviceTurn turn(input.context->gate(), DeviceGate::Prio::Background, "canonical shadow samples");
  if (input.context->epoch() != input.epoch) return fail("device source generation changed");
  auto& core = input.context->core(); auto& dev = core.dev();
  const int w = (input.width + 3) / 4, h = (input.height + 3) / 4;
  const std::uint64_t bytes = std::uint64_t(w) * h * sizeof(float);
  BufferOwner samples{&core, {}};
  if (dev.createBuffer({bytes, hal::MemKind::Readback, true}, &samples.buffer) != hal::Status::Ok) return fail(dev.lastError());
  auto command = dev.begin(); if (!command) return fail(dev.lastError());
  GpuGraph graph(dev, core.pool()); std::string error; GpuRecorder recorder(dev, graph, error);
  const auto pipeline = recorder.pl("source_luma", {}); if (!pipeline) return fail(error);
  SourceU u; u.src[0] = input.width; u.src[1] = input.height; u.dst[0] = w; u.dst[1] = h;
  graph.dispatch("canonical shadow samples", pipeline, {GpuGraph::R(graph.external(input.image)), GpuGraph::W(graph.externalBuf(samples.buffer))},
                 recorder.gx(w), recorder.gy(h), &u, sizeof u);
  hal::FenceH fence; auto status = runGraph(dev, graph, *command, &fence, error);
  if (status == hal::Status::Ok) status = dev.wait(fence, waitNs);
  if (status != hal::Status::Ok) return fail(error.empty() ? dev.lastError() : error);
  core.submitted(fence); core.collect(); dev.invalidate(samples.buffer, 0, bytes);
  if (input.transfers) { ++input.transfers->scalarReadbacks; input.transfers->scalarReadbackBytes += bytes; }
  command.reset(); turn.release();
  std::vector<float> result(std::size_t(w) * h);
  std::memcpy(result.data(), samples.buffer.mapped, std::size_t(bytes));
  return result;
}
}

namespace {
using ImageLease = std::shared_ptr<const DeviceImageLease>;
class WindowSource final : public SourceStore {
 public:
  bool supportsDeviceWindows() const override { return true; }
  bool hasGuide()const override{return true;}
  Result<std::shared_ptr<SourceImage>> guide(int edge)override{
    return guides_.get(edge,[&]{return windowGuide(*this,edge,recipe_->meta.meta);});
  }

  explicit WindowSource(const LazyFull& recipe,std::shared_ptr<SourceTransfers> transfers)
      :recipe_(std::make_shared<LazyFull>(recipe)),identity_(nextDeviceIdentity.fetch_add(1)),transfers_(transfers?std::move(transfers):std::make_shared<SourceTransfers>()){}
  int width() const override { return recipe_->width; }
  int height() const override { return recipe_->height; }
  bool sceneReferred() const override { return recipe_->meta.sceneReferred; }
  std::uint64_t identity() const override { return identity_; }
  std::shared_ptr<SourceTransfers> transfers() const override { return transfers_; }
  void releaseDeviceWindows()override{std::lock_guard<std::mutex> lock(buildMutex_);scanTarget_.reset();sensorTarget_.reset();}
  Result<ImageLease> deviceWindow(int x, int y, int w, int h, const std::function<void()>& checkpoint = {}) override {
    if(checkpoint)checkpoint();
    if (!bounds(x,y,w,h)) return fail("invalid canonical source window");
    std::lock_guard<std::mutex> lock(buildMutex_);
    auto floor = shadow(checkpoint); if (!floor) return std::unexpected(floor.error());
    std::string error; auto context = sharedContext(&error); if (!context) return fail(error);
    auto allocation = allocateDeviceImage(context,w,h,hal::Format::RGBA32F,true,transfers_);
    if (!allocation) return std::unexpected(allocation.error());
    ImageLease target = std::move(*allocation);
    auto result=produce(x,y,w,h,target,*floor);if(checkpoint)checkpoint();return result;
  }
  Result<ImageLease> deviceWindowInto(int x,int y,int w,int h,const ImageLease& target,const std::function<void()>& checkpoint = {}) override {
    if(checkpoint)checkpoint();
    if (!bounds(x,y,w,h)) return fail("invalid canonical source window");
    std::lock_guard<std::mutex> lock(buildMutex_);
    auto floor = shadow(checkpoint); if (!floor) return std::unexpected(floor.error());
    auto result=produce(x,y,w,h,target,*floor);if(checkpoint)checkpoint();return result;
  }
  const float* window(int x,int y,int w,int h,std::size_t& pitch) override {
    if (!bounds(x,y,w,h)) return nullptr;
    std::lock_guard<std::mutex> lock(buildMutex_); auto floor = shadow(); if (!floor) return nullptr;
    host_ = demosaic::demosaicOrientedRegion(*recipe_->mosaic,x,y,x+w,y+h);
    if (host_.empty()) return nullptr;
    if (*floor) shadowChromaFloorRows(host_.data.data(),w,h,std::size_t(w)*3);
    ++transfers_->hostWindowReads;transfers_->hostWindowBytes+=std::uint64_t(w)*h*12; pitch=std::size_t(w)*3; return host_.data.data();
  }
 private:
  bool bounds(int x,int y,int w,int h) const {
    return x>=0&&y>=0&&w>0&&h>0&&w<=width()&&h<=height()&&x<=width()-w&&y<=height()-h;
  }
  Result<void> capacity(ImageLease& target,int w,int h,const std::shared_ptr<Context>& context) {
    if (target && target->context==context && target->epoch==context->epoch() && target->image.w>=std::uint32_t(w) && target->image.h>=std::uint32_t(h)) return {};
    if(target&&target->context==context&&target->epoch==context->epoch()){w=std::max(w,int(target->image.w));h=std::max(h,int(target->image.h));}
    target.reset(); auto allocation=allocateDeviceImage(context,w,h,hal::Format::RGBA32F,true,transfers_);
    if(!allocation)return std::unexpected(allocation.error()); target=std::move(*allocation);return {};
  }
  Result<ImageLease> raw(int x,int y,int w,int h,const ImageLease& target) {
    if(!target||!target->lifetime||target.use_count()!=1||target->lifetime.use_count()!=1||target->completed->load()||
        target->image.fmt!=hal::Format::RGBA32F||target->image.w<std::uint32_t(w)||target->image.h<std::uint32_t(h))
      return fail("device window target must be private, unpublished, unborrowed and sufficiently large");
    const auto& mosaic=*recipe_->mosaic;demosaic::Rect sensor;
    if(!demosaic::mosaicRectOf(mosaic,x,y,x+w,y+h,&sensor))return fail("invalid canonical mosaic window");
    auto* backend=demosaic::gpuBackend();std::string error;
    if(!backend||!backend->available(error))return fail(error.empty()?"GPU reconstruction unavailable":error);
    auto output=std::make_shared<DeviceImageLease>(*target);output->width=w;output->height=h;output->transfers=transfers_;
    output->completed=std::make_shared<std::atomic<bool>>(false);
    if(!mosaic.flip){
      if(!backend->deviceInto(demosaic::makeDesc(mosaic),sensor,*output,error))return fail(error);
    }else{
      if(auto ready=capacity(sensorTarget_,sensor.w(),sensor.h(),target->context);!ready)return std::unexpected(ready.error());
      if(sensorTarget_->lifetime.use_count()!=1)return fail("previous sensor window remains borrowed");
      auto sensorView=std::make_shared<DeviceImageLease>(*sensorTarget_);sensorView->width=sensor.w();sensorView->height=sensor.h();
      sensorView->completed=std::make_shared<std::atomic<bool>>(false);
      if(!backend->deviceInto(demosaic::makeDesc(mosaic),sensor,*sensorView,error))return fail(error);
      if(auto pass=sourcePass(*sensorView,*output,"source_orient",mosaic.flip);!pass)return std::unexpected(pass.error());
    }
    return ImageLease(std::move(output));
  }
  Result<ImageLease> produce(int x,int y,int w,int h,const ImageLease& target,bool floor) {
    auto image=raw(x,y,w,h,target);if(!image)return std::unexpected(image.error());
    if(floor)if(auto pass=sourcePass(**image,**image,"source_floor",0,true);!pass)return std::unexpected(pass.error());
    return image;
  }
  Result<bool> shadow(const std::function<void()>& checkpoint = {}) {
    if(floor_)return *floor_;
    if(!runtimeEnabled()){
      const std::uint64_t count=std::uint64_t((width()+3)/4)*((height()+3)/4);
      const auto needed=count-std::uint64_t(.995*double(count));std::uint64_t bright=0;std::vector<float> samples;
      for(int y=0;y<height();y+=64){
        if(checkpoint)checkpoint();
        auto rows=demosaic::demosaicOrientedRegion(*recipe_->mosaic,0,y,width(),std::min(height(),y+64));
        if(rows.empty())return fail("canonical CPU window is unavailable");
        for(int yy=0;yy<rows.height;yy+=4)for(int x=0;x<width();x+=4){
          const float value=shadowChromaLuma(rows.row(yy)+3*x);if(value>=.03f&&++bright>=needed){floor_=false;return false;}samples.push_back(value);
        }
      }
      floor_=shadowChromaWanted(samples);return *floor_;
    }
    std::string error;auto context=sharedContext(&error);if(!context)return fail(error);
    if(auto ready=capacity(scanTarget_,std::min(256,width()),std::min(256,height()),context);!ready)return std::unexpected(ready.error());
    const std::uint64_t count=std::uint64_t((width()+3)/4)*((height()+3)/4);
    const std::uint64_t needed=count-std::uint64_t(.995*double(count));std::uint64_t bright=0;
    std::vector<float> samples;
    // Exact global every-fourth-pixel set. A sufficient count >= .03 proves
    // the .995 quantile disables the floor before the remaining windows run.
    for(int y=0;y<height();y+=256)for(int x=0;x<width();x+=256){
      if(checkpoint)checkpoint();
      auto tile=raw(x,y,std::min(256,width()-x),std::min(256,height()-y),scanTarget_);if(!tile)return std::unexpected(tile.error());
      auto values=sourceLuma(**tile);if(!values)return std::unexpected(values.error());
      for(float value:*values)if(std::isfinite(value)&&value>=.03f)++bright;
      if(bright>=needed){floor_=false;return false;}
      samples.insert(samples.end(),values->begin(),values->end());
    }
    floor_=shadowChromaWanted(samples);return *floor_;
  }
  std::shared_ptr<LazyFull> recipe_;const std::uint64_t identity_;
  std::shared_ptr<SourceTransfers> transfers_=std::make_shared<SourceTransfers>();
  SourceGuideCache guides_;
  std::mutex buildMutex_;std::optional<bool> floor_;ImageLease scanTarget_,sensorTarget_;ImageF host_;
};
}

Result<std::shared_ptr<const DeviceImageLease>> DeviceSourceStore::deviceWindow(int x,int y,int w,int h,const std::function<void()>& checkpoint) {
  if (!contextOwnsLease()) return fail("device source lease belongs to another Context");
  if(lease_->epoch!=lease_->context->epoch())if(auto backing=recovery())return backing->deviceWindow(x,y,w,h,checkpoint);
  if(checkpoint)checkpoint();
  if(x<0||y<0||w<=0||h<=0||w>width()||h>height()||x>width()-w||y>height()-h)return fail("invalid device source window");
  if(x==0&&y==0&&w==width()&&h==height())return lease_;
  auto cropped=allocateDeviceImage(lease_->context,w,h,lease_->image.fmt,lease_->sceneReferred,lease_->transfers);
  if(!cropped)return std::unexpected(cropped.error());
  if(auto result=sourcePass(*lease_,**cropped,"source_crop",x,false,y);!result)return std::unexpected(result.error());
  if(checkpoint)checkpoint();return cropped;
}
Result<std::shared_ptr<SourceStore>> canonicalWindowSource(const LazyFull& recipe,std::shared_ptr<SourceTransfers> transfers) {
  if(!recipe.mosaic||!recipe.mosaic->opcodeList3.empty()||recipe.width<=0||recipe.height<=0)return fail("canonical device windows require an eligible mosaic recipe");
  if(recipe.mosaic->flip!=0&&recipe.mosaic->flip!=3&&recipe.mosaic->flip!=5&&recipe.mosaic->flip!=6)return fail("unsupported source orientation");
  return std::shared_ptr<SourceStore>(std::make_shared<WindowSource>(recipe,std::move(transfers)));
}
Result<std::shared_ptr<const DeviceImageLease>> DeviceSourceStore::deviceWindowInto(int x,int y,int w,int h,
    const std::shared_ptr<const DeviceImageLease>& target,const std::function<void()>& checkpoint){
  if (!contextOwnsLease()) return fail("device source lease belongs to another Context");
  if(lease_->epoch!=lease_->context->epoch())if(auto backing=recovery())return backing->deviceWindowInto(x,y,w,h,target,checkpoint);

  if(checkpoint)checkpoint();
  if(x<0||y<0||w<=0||h<=0||w>width()||h>height()||x>width()-w||y>height()-h)return fail("invalid device source window");
  if(!target||!target->lifetime||target.use_count()!=1||target->lifetime.use_count()!=1||target->completed->load()||
      target->context!=lease_->context||target->epoch!=lease_->epoch||target->image.fmt!=hal::Format::RGBA32F||
      target->image.w<std::uint32_t(w)||target->image.h<std::uint32_t(h))return fail("device window target must be private and unborrowed");
  auto view=std::make_shared<DeviceImageLease>(*target);view->width=w;view->height=h;
  view->completed=std::make_shared<std::atomic<bool>>(false);view->transfers=lease_->transfers;
  if(auto result=sourcePass(*lease_,*view,"source_crop",x,false,y);!result)return std::unexpected(result.error());
  if(checkpoint)checkpoint();return std::shared_ptr<const DeviceImageLease>(std::move(view));
}

Result<std::shared_ptr<SourceImage>> deviceGuide(const DeviceImageLease& source, int longEdge, const ShotMetadata& metadata) {
  if (longEdge <= 0 || longEdge > 2048) return fail("device guide long edge must be bounded to 2048");
  const auto geometry = ::dapple::resize::geom(source.width, source.height, longEdge);
  if (geometry.copy) {
    auto host = readHost(source, metadata, true);
    if (!host) return std::unexpected(host.error());
    return std::make_shared<SourceImage>(std::move(*host));
  }
  auto horizontal = allocateDeviceImage(source.context, geometry.dw, source.height, hal::Format::RGBA32F,
                                         source.sceneReferred, source.transfers);
  if (!horizontal) return std::unexpected(horizontal.error());
  if (auto pass = sourcePass(source, **horizontal, "source_box_h"); !pass) return std::unexpected(pass.error());
  auto reduced = allocateDeviceImage(source.context, geometry.dw, geometry.dh, hal::Format::RGBA32F,
                                      source.sceneReferred, source.transfers);
  if (!reduced) return std::unexpected(reduced.error());
  if (auto pass = sourcePass(**horizontal, **reduced, "source_box_v"); !pass) return std::unexpected(pass.error());
  auto host = readHost(**reduced, metadata, true);
  if (!host) return std::unexpected(host.error());
  horizontal->reset(); reduced->reset();
  if (auto collected = drainContext(source.context); !collected) return std::unexpected(collected.error());
  return std::make_shared<SourceImage>(std::move(*host));
}

Result<std::shared_ptr<SourceImage>> DeviceSourceStore::guide(int longEdge) {
  if (!contextOwnsLease()) return fail("device source lease belongs to another Context");
  return guides_.get(longEdge,[&]()->Result<std::shared_ptr<SourceImage>>{
    if(lease_->epoch!=lease_->context->epoch())if(auto backing=recovery())return backing->guide(longEdge);
    if(!runtimeEnabled())return windowGuide(*this,longEdge,metadata_);
    return deviceGuide(*lease_,longEdge,metadata_);
  });
}

Result<std::shared_ptr<SourceImage>> DeviceSourceStore::guideFromWorking(int workingEdge, int guideEdge) {
  if (!contextOwnsLease()) return fail("device source lease belongs to another Context");
  if (workingEdge <= 0 || guideEdge <= 0 || guideEdge > 2048)
    return fail("invalid two-level device guide extent");
  if (lease_->epoch != lease_->context->epoch())
    if (auto backing = recovery()) return backing->guideFromWorking(workingEdge, guideEdge);
  if (!runtimeEnabled()) return SourceStore::guideFromWorking(workingEdge, guideEdge);
  const auto g1 = ::dapple::resize::geom(width(), height(), workingEdge);
  const auto g2 = ::dapple::resize::geom(g1.dw, g1.dh, guideEdge);
  const auto fallback = [&](const char* why) -> Result<std::shared_ptr<SourceImage>> {
    // A constrained source still has its bounded banded two-level preparation. This is the same
    // source stage, not a different render pipeline; readRows() accounts every band readback as
    // archive bytes, so a constrained run is not reported as zero-readback.
    std::fprintf(stderr, "TWO_LEVEL_GUIDE fallback: %s (working=%d guide=%d)\n", why, workingEdge, guideEdge);
    return SourceStore::guideFromWorking(workingEdge, guideEdge);
  };
  // Eligibility and byte estimates use the same device rule as allocateDeviceImage(). caps is
  // read under an existing DeviceTurn; no private limits are invented here.
  std::uint64_t guideHBytes = 0, h1Bytes = 0, workBytes = 0, h2Bytes = 0, finalBytes = 0;
  bool eligible = true;
  {
    DeviceTurn turn(lease_->context->gate(), DeviceGate::Prio::Background, "two-level guide eligibility");
    const auto& caps = lease_->context->core().dev().caps();
    auto measure = [&](int w, int h, std::uint64_t& out) {
      auto bytes = deviceImageBytes(caps, w, h, hal::Format::RGBA32F);
      if (!bytes) { eligible = false; return; }
      out = *bytes;
    };
    // g1.copy needs one direct guide pass; the two-level path needs h1/work/h2/final.
    measure(g2.dw, height(), guideHBytes);
    measure(g1.dw, height(), h1Bytes);
    measure(g1.dw, g1.dh, workBytes);
    measure(g2.dw, g1.dh, h2Bytes);
    measure(g2.dw, g2.dh, finalBytes);
  }
  if (!eligible) return fallback("device extent/format limit");
  const auto fitsStage = [](std::initializer_list<std::uint64_t> parts) -> bool {
    std::uint64_t total = 0;
    for (std::uint64_t part : parts) {
      if (part > UINT64_MAX - total) return false;
      total += part;
    }
    const auto budget = xstream::gpuBudget().bytes;
    return budget && xstream::fitsAdditional(budget, total);
  };
  // The working level already is the native image: one existing bounded device guide is the
  // correct geometry and stays inside the guide cap. A constrained budget falls back to the
  // banded two-level path instead of failing the HDR frame.
  if (g1.copy) {
    if (!g2.copy) {
      if (!fitsStage({guideHBytes, finalBytes})) return fallback("guide budget");
      return guide(guideEdge);
    }
    auto host = readHost(*lease_, metadata_, true);
    if (!host) return std::unexpected(host.error());
    return std::make_shared<SourceImage>(std::move(*host));
  }
  // Native -> working horizontal, then vertical. h1 + working are the first live set.
  if (!fitsStage({h1Bytes, workBytes})) return fallback("working stage budget");
  auto h1 = allocateDeviceImage(lease_->context, g1.dw, height(), hal::Format::RGBA32F,
                                sceneReferred(), lease_->transfers);
  if (!h1) return std::unexpected(h1.error());
  if (auto pass = sourcePass(*lease_, **h1, "source_box_h"); !pass) return std::unexpected(pass.error());
  auto work = allocateDeviceImage(lease_->context, g1.dw, g1.dh, hal::Format::RGBA32F,
                                  sceneReferred(), lease_->transfers);
  if (!work) return std::unexpected(work.error());
  if (auto pass = sourcePass(**h1, **work, "source_box_v"); !pass) return std::unexpected(pass.error());
  h1->reset();  // the horizontal plane is dead before the second level starts
  // Guide == working: the second level is the identity, so read back the working image only.
  if (g2.dw == g1.dw && g2.dh == g1.dh) {
    auto host = readHost(**work, metadata_, true);
    if (!host) return std::unexpected(host.error());
    work->reset();
    if (auto collected = drainContext(lease_->context); !collected) return std::unexpected(collected.error());
    return std::make_shared<SourceImage>(std::move(*host));
  }
  // h2 is the next new live image (working is already owned); check it on its own.
  if (!fitsStage({h2Bytes})) { work->reset(); return fallback("guide stage budget"); }
  auto h2 = allocateDeviceImage(lease_->context, g2.dw, g1.dh, hal::Format::RGBA32F,
                                sceneReferred(), lease_->transfers);
  if (!h2) return std::unexpected(h2.error());
  if (auto pass = sourcePass(**work, **h2, "source_box_h"); !pass) return std::unexpected(pass.error());
  work->reset();
  // final image + its one readback buffer are the last live set; h2 is already owned and is not
  // charged a second time by gpuBudget().
  if (!fitsStage({finalBytes, finalBytes})) { h2->reset(); return fallback("final guide budget"); }
  auto finalImage = allocateDeviceImage(lease_->context, g2.dw, g2.dh, hal::Format::RGBA32F,
                                        sceneReferred(), lease_->transfers);
  if (!finalImage) return std::unexpected(finalImage.error());
  if (auto pass = sourcePass(**h2, **finalImage, "source_box_v"); !pass) return std::unexpected(pass.error());
  // The only RGB readback is the final bounded guide; no readRows/full-frame window is used.
  auto host = readHost(**finalImage, metadata_, true);
  if (!host) return std::unexpected(host.error());
  h2->reset(); finalImage->reset();
  if (auto collected = drainContext(lease_->context); !collected) return std::unexpected(collected.error());
  return std::make_shared<SourceImage>(std::move(*host));
}

namespace {
class HostWindowSource final : public SourceStore {
 public:
  bool supportsDeviceWindows() const override { return true; }
  HostWindowSource(std::shared_ptr<const SourceImage> source,std::shared_ptr<SourceTransfers> transfers)
      : host_(std::move(source)),transfers_(transfers?std::move(transfers):std::make_shared<SourceTransfers>()),
        identity_(nextDeviceIdentity.fetch_add(1)) {
    if (!host_ || host_->linear.width<=0 || host_->linear.height<=0 ||
        host_->linear.data.size()!=std::size_t(host_->linear.width)*host_->linear.height*3)
      throw std::invalid_argument("host window source requires complete pixels");
  }
  int width() const override { return host_->linear.width; }
  int height() const override { return host_->linear.height; }
  bool sceneReferred() const override { return host_->sceneReferred; }
  std::uint64_t identity() const override { return identity_; }
  const SourceImage* image() const override { return host_.get(); }
  std::shared_ptr<const SourceImage> hostBacking() const override { return host_; }
  std::shared_ptr<SourceTransfers> transfers() const override { return transfers_; }
  const float* window(int x,int y,int w,int h,std::size_t& pitch) override {
    if (!validWindow(x,y,w,h)) return nullptr;
    pitch=std::size_t(width())*3;
    return host_->linear.data.data()+(std::size_t(y)*width()+x)*3;
  }
  Result<std::shared_ptr<const DeviceImageLease>> deviceWindow(int x,int y,int w,int h,
      const std::function<void()>& checkpoint={}) override {
    if (checkpoint) checkpoint();
    std::string error;
    auto context=sharedContext(&error);
    if (!context) return fail(error);
    auto target=allocateDeviceImage(context,w,h,hal::Format::RGBA32F,sceneReferred(),transfers_);
    if (!target) return std::unexpected(target.error());
    return deviceWindowInto(x,y,w,h,*target,checkpoint);
  }
  Result<std::shared_ptr<const DeviceImageLease>> deviceWindowInto(int x,int y,int w,int h,
      const std::shared_ptr<const DeviceImageLease>& target,const std::function<void()>& checkpoint={}) override {
    if (checkpoint) checkpoint();
    if (!validWindow(x,y,w,h) || !target || !target->context || !target->lifetime || !target->completed ||
        target->image.fmt!=hal::Format::RGBA32F || target->width<w || target->height<h || target->sceneReferred!=sceneReferred())
      return fail("invalid host source window or target");
    DeviceTurn turn(target->context->gate(),DeviceGate::Prio::Background,"host source window upload");
    if (target->epoch!=target->context->epoch()) return fail("host source target generation changed");
    target->completed->store(false,std::memory_order_release);
    auto& core=target->context->core();core.collect();
    const auto* pixels=host_->linear.data.data()+(std::size_t(y)*width()+x)*3;
    std::string error;
    if (!core.uploadRgbF32(pixels,std::size_t(width())*3,w,h,target->image,0,0,error,
        [&]{if(checkpoint)checkpoint();return true;},true)) return fail(error);
    if (checkpoint) checkpoint();
    ++transfers_->sourceUploads;transfers_->sourceUploadBytes+=std::uint64_t(w)*h*12;
    target->completed->store(true,std::memory_order_release);
    auto lease=std::make_shared<DeviceImageLease>(*target);
    lease->width=w;lease->height=h;
    return std::shared_ptr<const DeviceImageLease>(std::move(lease));
  }
  bool hasGuide() const override { return true; }
  Result<std::shared_ptr<SourceImage>> guide(int edge) override {
    return guides_.get(edge,[&]()->Result<std::shared_ptr<SourceImage>>{
      auto result=std::make_shared<SourceImage>();result->meta=host_->meta;result->sceneReferred=sceneReferred();
      result->linear=resizeToLongEdge(host_->linear,edge);return result;
    });
  }
 private:
  bool validWindow(int x,int y,int w,int h) const {
    return x>=0&&y>=0&&w>0&&h>0&&w<=width()-x&&h<=height()-y;
  }
  std::shared_ptr<const SourceImage> host_;
  std::shared_ptr<SourceTransfers> transfers_;
  std::uint64_t identity_;
  SourceGuideCache guides_;
};
}
std::shared_ptr<SourceStore> hostWindowSource(std::shared_ptr<const SourceImage> source,std::shared_ptr<SourceTransfers> transfers) {
  return std::make_shared<HostWindowSource>(std::move(source),std::move(transfers));
}

Result<std::shared_ptr<SourceImage>> windowGuide(SourceStore& source,int edge,const ShotMetadata& metadata){
  if(edge<=0)return fail("invalid source guide extent");
  const auto geometry=::dapple::resize::geom(source.width(),source.height(),edge);
  if(!runtimeEnabled()){
    auto result=std::make_shared<SourceImage>();result->meta=metadata;result->sceneReferred=source.sceneReferred();result->linear=ImageF(geometry.dw,geometry.dh);
    for(int y=0;y<geometry.dh;++y){int first,last;::dapple::resize::rowSpan(geometry,y,first,last);
      auto rows=source.readRows(first,last-first);if(!rows)return std::unexpected(rows.error());
      ::dapple::resize::row(geometry,y,[&](int yy){return rows->row(yy-first);},result->linear.row(y));}
    return result;
  }
  std::string error;auto context=sharedContext(&error);if(!context)return fail(error);
  auto output=allocateDeviceImage(context,geometry.dw,geometry.dh,hal::Format::RGBA32F,source.sceneReferred(),source.transfers());
  if(!output)return std::unexpected(output.error());merge::Image input;
  for(int y=0;y<geometry.dh;y+=64)for(int x=0;x<geometry.dw;x+=64){
    const int w=std::min(64,geometry.dw-x),h=std::min(64,geometry.dh-y);
    const int sx=int(std::floor(x*geometry.sx)),sy=int(std::floor(y*geometry.sy));
    const int ex=std::min(source.width(),int(std::ceil((x+w)*geometry.sx))),ey=std::min(source.height(),int(std::ceil((y+h)*geometry.sy)));
    if(auto ready=merge::reuseTarget(input,context,ex-sx,ey-sy,hal::Format::RGBA32F,source.sceneReferred(),source.transfers());!ready)return std::unexpected(ready.error());
    auto pixels=source.deviceWindowInto(sx,sy,ex-sx,ey-sy,input);if(!pixels)return std::unexpected(pixels.error());
    auto result=merge::execute(context,(*output)->epoch,[&](Core&,hal::CommandList&,GpuRecorder& recorder)->Result<void>{
      auto view=merge::external(recorder,*pixels);view.originX=sx;view.originY=sy;view.fullWidth=source.width();view.fullHeight=source.height();
      auto reduced=merge::recordBox(recorder,view,{x,y,w,h},geometry.dw,geometry.dh);
      auto destination=merge::external(recorder,*output);
      return merge::recordCopyWindow(recorder,reduced,destination,{0,0,w,h},x,y)?Result<void>{}:fail(recorder.err);
    });if(!result)return std::unexpected(result.error());
  }
  if(!completeDeviceImage(*output))return fail("guide source generation changed");
  auto values=merge::download(*output,false,merge::Readback::Guide);if(!values)return std::unexpected(values.error());
  auto image=std::make_shared<SourceImage>();image->meta=metadata;image->sceneReferred=source.sceneReferred();
  image->linear=ImageF(geometry.dw,geometry.dh);image->linear.data=std::move(*values);return image;
}

Result<std::shared_ptr<DeviceSourceStore>> canonicalDeviceSource(const LazyFull& recipe) {
  if (!recipe.mosaic || !recipe.mosaic->opcodeList3.empty()) return fail("device source requires window-readable mosaic without OpcodeList3");
  const auto& mosaic = *recipe.mosaic;
  if (mosaic.flip != 0 && mosaic.flip != 3 && mosaic.flip != 5 && mosaic.flip != 6) return fail("unsupported source orientation");
  const auto pixels = std::uint64_t(recipe.width) * recipe.height;
  if (recipe.width <= 0 || recipe.height <= 0 || pixels > UINT64_MAX / 64) return fail("invalid canonical source dimensions");
  // Extra headroom, not a whole-task cap: include both simultaneously live images
  // for rotation, the horizontal guide plane, scalar samples and node scratch.
  const auto guideWidth = std::uint64_t(std::min(1024, recipe.width));
  auto forecast = pixels * (mosaic.flip ? 32 : 16) + guideWidth * recipe.height * 16 + pixels / 4 + (160ull << 20);
  const auto budget = xstream::gpuBudget().bytes;
  if (!budget || forecast > budget) return fail("canonical device source declined by shared memory budget");
  auto* backend = demosaic::gpuBackend(); std::string error;
  if (!backend || !backend->available(error)) return fail(error.empty() ? "GPU reconstruction unavailable" : error);
  const demosaic::Rect crop = mosaic.hasCrop ? demosaic::Rect{mosaic.cropX, mosaic.cropY, mosaic.cropX + mosaic.cropW, mosaic.cropY + mosaic.cropH}
                                             : demosaic::Rect{0, 0, mosaic.width, mosaic.height};
  auto raw = backend->deviceSource(demosaic::makeDesc(mosaic), crop, recipe.meta.meta, false, error);
  if (!raw) return fail(error.empty() ? "device reconstruction unavailable" : error);
  auto lease = raw->deviceImage();
  if (!lease) return fail("reconstruction produced no device source");
  if (mosaic.flip) {
    auto oriented = allocateDeviceImage(lease->context, recipe.width, recipe.height, hal::Format::RGBA32F, true, lease->transfers);
    if (!oriented) return std::unexpected(oriented.error());
    if (auto pass = sourcePass(*lease, **oriented, "source_orient", mosaic.flip); !pass) return std::unexpected(pass.error());
    lease = *oriented;
  }
  raw.reset();  // the completed cropped image is no longer needed after orientation
  auto samples = sourceLuma(*lease);
  if (!samples) return std::unexpected(samples.error());
  if (shadowChromaWanted(*samples)) {
    // This source is not published yet. Every invocation reads/writes only its
    // own pixel; mark the storage-image hazard RW in the shared graph.
    if (auto pass = sourcePass(*lease, *lease, "source_floor", 0, true); !pass) return std::unexpected(pass.error());
  }
  if (auto collected = drainContext(lease->context); !collected) return std::unexpected(collected.error());
  auto heldRecipe = std::make_shared<LazyFull>(recipe);  // no raw pointer into a session's resettable lazy slot
  DeviceSourceStore::Materialize materialize = [heldRecipe]() -> Result<SourceImage> { return materializeFull(*heldRecipe); };
  auto store=std::make_shared<DeviceSourceStore>(std::move(lease),recipe.meta.meta,std::move(materialize));
  auto windows=canonicalWindowSource(recipe,store->transfers());
  if(windows){if(auto attached=store->setRecoveryBacking(*windows);!attached)return std::unexpected(attached.error());}
  return store;
}
}  // namespace dapple::engine::gpu
