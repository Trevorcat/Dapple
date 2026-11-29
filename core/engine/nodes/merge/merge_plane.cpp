#include "merge_plane.h"
#include "source_gpu.h"
#include "engine/exec/gpu_executor.h"
#include "engine/exec/gpu_runtime.h"
#include "src/image/resize_rows.h"
#include <atomic>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <cstring>
#include <cmath>
namespace dapple::engine::gpu::merge {
struct Plane::Impl {
  std::shared_ptr<Context> context;
  Image device;
  std::shared_ptr<SourceTransfers> transfers;
  std::filesystem::path path;
  std::fstream file;
  std::mutex mutex;
  int width=0,height=0;
  bool scene=true,published=false;
  ~Impl(){file.close();if(!path.empty()){std::error_code error;std::filesystem::remove(path,error);}}
};
Plane::Plane(std::unique_ptr<Impl> impl):impl_(std::move(impl)){}
Plane::~Plane()=default;
int Plane::width()const{return impl_->width;}
int Plane::height()const{return impl_->height;}
bool Plane::temporary()const{return !impl_->device;}
std::shared_ptr<SourceTransfers> Plane::transfers()const{return impl_->transfers;}
namespace {
bool inside(Window r,int w,int h){return r.x>=0&&r.y>=0&&r.width>0&&r.height>0&&r.width<=w-r.x&&r.height<=h-r.y;}
Result<void> uploadPacked(const Image& target,const std::vector<float>& pixels,int w,int h,const Checkpoint& check){
  if(check)check();
  DeviceTurn turn(target->context->gate(),DeviceGate::Prio::Background,"temporary packed plane upload");
  if(target->epoch!=target->context->epoch())return fail("packed plane generation changed");
  auto& core=target->context->core();auto& dev=core.dev();core.collect();
  hal::BufferH buffer;
  const std::uint64_t bytes=std::uint64_t(w)*h*16;
  auto status=dev.createBuffer({bytes,hal::MemKind::Upload,false},&buffer);
  if(status!=hal::Status::Ok)return fail(dev.lastError());
  struct Retire{Core& core;hal::BufferH buffer;~Retire(){core.retire(buffer);}}retire{core,buffer};
  std::memcpy(buffer.mapped,pixels.data(),bytes);dev.flush(buffer,0,bytes);
  auto command=dev.begin();if(!command)return fail(dev.lastError());
  command->copyBufferToImage(buffer,target->image,w,h,1,0);
  hal::FenceH fence;status=dev.submit(*command,&fence);
  if(status==hal::Status::Ok)status=dev.wait(fence,30000000000ull);
  if(status!=hal::Status::Ok)return fail(dev.lastError());
  core.submitted(fence);core.collect();target->completed->store(true,std::memory_order_release);
  return {};
}
}
Result<std::shared_ptr<Plane>> Plane::create(std::shared_ptr<Context> context,int w,int h,bool scene,
    std::shared_ptr<SourceTransfers> transfers,bool temporary){
  if(!context||w<=0||h<=0||std::uint64_t(w)*h>std::uint64_t(INT64_MAX)/16)return fail("invalid packed plane extent");
  auto impl=std::make_unique<Impl>();impl->context=std::move(context);impl->width=w;impl->height=h;impl->scene=scene;
  impl->transfers=transfers?std::move(transfers):std::make_shared<SourceTransfers>();
  if(!temporary){auto image=constant(impl->context,w,h,false,0,impl->transfers,scene);if(!image)return std::unexpected(image.error());impl->device=std::move(*image);}
  else{
    std::string cache;cacheConfig(&cache,nullptr,nullptr);
    std::error_code error;auto directory=cache.empty()?std::filesystem::temp_directory_path(error):std::filesystem::path(cache);
    if(error)return fail("temporary plane directory is unavailable");
    directory/="merge-work";std::filesystem::create_directories(directory,error);
    if(error)return fail("cannot create temporary plane directory");
    static std::atomic<unsigned long long> next{0};
    impl->path=directory/(std::to_string(std::chrono::steady_clock::now().time_since_epoch().count())+"-"+std::to_string(next++)+".f32");
    impl->file.open(impl->path,std::ios::in|std::ios::out|std::ios::binary|std::ios::trunc);
    if(!impl->file)return fail("cannot create temporary packed plane");
    impl->file.seekp(std::streamoff(std::uint64_t(w)*h*16-1));impl->file.put(0);impl->file.flush();
    if(!impl->file)return fail("cannot reserve temporary packed plane");
  }
  return std::shared_ptr<Plane>(new Plane(std::move(impl)));
}
Result<std::vector<float>> Plane::readPacked(Window region){
  if(!inside(region,width(),height()))return fail("invalid packed plane window");
  if(impl_->device){DeviceSourceStore source(impl_->device,{});auto target=source.deviceWindow(region.x,region.y,region.width,region.height);
    if(!target)return std::unexpected(target.error());return download(*target,true,Readback::Scratch);}
  std::lock_guard lock(impl_->mutex);std::vector<float> pixels(std::size_t(region.width)*region.height*4);
  for(int y=0;y<region.height;++y){impl_->file.clear();impl_->file.seekg(std::streamoff((std::uint64_t(region.y+y)*width()+region.x)*16));
    impl_->file.read(reinterpret_cast<char*>(pixels.data()+std::size_t(y)*region.width*4),std::streamsize(region.width)*16);
    if(!impl_->file)return fail("temporary packed plane read failed");}
  ++impl_->transfers->spillReads;impl_->transfers->spillReadBytes+=std::uint64_t(region.width)*region.height*16;
  return pixels;
}
Result<Image> Plane::load(Window region,Image& target,const Checkpoint& check){
  if(check)check();if(!inside(region,width(),height()))return fail("invalid packed plane window");
  if(auto reused=reuseTarget(target,impl_->context,region.width,region.height,hal::Format::RGBA32F,impl_->scene,impl_->transfers);!reused)return std::unexpected(reused.error());
  if(impl_->device){
    DeviceSourceStore source(impl_->device,{});
    auto loaded=source.deviceWindowInto(region.x,region.y,region.width,region.height,target,check);
    if(loaded)target=*loaded; // retain the completed private view, not its unpublished allocation token
    return loaded;
  }
  auto pixels=readPacked(region);if(!pixels)return std::unexpected(pixels.error());
  if(auto uploaded=uploadPacked(target,*pixels,region.width,region.height,check);!uploaded)return std::unexpected(uploaded.error());
  return target;
}
Result<void> Plane::store(Window region,const Image& input,const Checkpoint& check){
  if(check)check();if(impl_->published)return fail("cannot modify a published packed plane");
  if(!inside(region,width(),height())||!input||input->context!=impl_->context||input->epoch!=impl_->context->epoch()||input->width!=region.width||input->height!=region.height||input->image.fmt!=hal::Format::RGBA32F)
    return fail("invalid packed plane write");
  if(impl_->device)return execute(impl_->context,impl_->device->epoch,[&](Core&,hal::CommandList&,GpuRecorder& recorder)->Result<void>{
    return recordCopyWindow(recorder,external(recorder,input),external(recorder,impl_->device),{0,0,region.width,region.height},region.x,region.y)?Result<void>{}:fail(recorder.err);
  },{},check);
  auto pixels=download(input,true,Readback::Scratch);if(!pixels)return std::unexpected(pixels.error());if(check)check();
  std::lock_guard lock(impl_->mutex);
  for(int y=0;y<region.height;++y){impl_->file.clear();impl_->file.seekp(std::streamoff((std::uint64_t(region.y+y)*width()+region.x)*16));
    impl_->file.write(reinterpret_cast<const char*>(pixels->data()+std::size_t(y)*region.width*4),std::streamsize(region.width)*16);
    if(!impl_->file)return fail("temporary packed plane write failed");}
  impl_->file.flush();++impl_->transfers->spillWrites;impl_->transfers->spillWriteBytes+=std::uint64_t(region.width)*region.height*16;return {};
}
Result<void> Plane::writeRows(int y,const ImageF& image){
  if(impl_->published||!temporary()||image.width!=width()||image.height<=0||y<0||image.height>height()-y||
     image.data.size()!=std::size_t(image.width)*image.height*3)return fail("invalid recovery plane band");
  std::vector<float> packed(std::size_t(image.width)*image.height*4);
  for(std::size_t i=0;i<std::size_t(image.width)*image.height;++i){
    for(int c=0;c<3;++c)packed[i*4+c]=image.data[i*3+c];packed[i*4+3]=1;
  }
  std::lock_guard lock(impl_->mutex);impl_->file.clear();impl_->file.seekp(std::streamoff(std::uint64_t(y)*width()*16));
  impl_->file.write(reinterpret_cast<const char*>(packed.data()),std::streamsize(packed.size()*sizeof(float)));impl_->file.flush();
  if(!impl_->file)return fail("canonical recovery backing write failed");return {};
}
View Plane::recordView(GpuRecorder& recorder)const {
  if(!impl_->device){recorder.err="temporary plane requires an explicit bounded window";return {};}
  return external(recorder,impl_->device);
}
Result<void> Plane::normalize(const std::shared_ptr<Plane>& coarse,const Checkpoint& check){
  if(impl_->published)return fail("cannot normalize a published plane");
  if(impl_->device&&(!coarse||coarse->impl_->device)){
    auto denominator=statistics(impl_->device,check,3);if(!denominator)return std::unexpected(denominator.error());
    if(denominator->nonfinite||!(denominator->minimum>0))return fail("Focus weights are not finite and positive");
    return execute(impl_->context,impl_->device->epoch,[&](Core&,hal::CommandList&,GpuRecorder& recorder)->Result<void>{
      auto fine=external(recorder,impl_->device);
      auto result=coarse?recordReconstructUpAdd(recorder,fine,external(recorder,coarse->impl_->device)):
                         recordNormalizePacked(recorder,fine,fine.handle);
      return result?Result<void>{}:fail(recorder.err);
    },{},check);
  }
  Image fineTarget,coarseTarget;
  for(int y=0;y<height();y+=256)for(int x=0;x<width();x+=256){
    if(check)check();Window region{x,y,std::min(256,width()-x),std::min(256,height()-y)};
    auto fine=load(region,fineTarget,check);if(!fine)return std::unexpected(fine.error());
    auto denominator=statistics(*fine,check,3);if(!denominator)return std::unexpected(denominator.error());
    if(denominator->nonfinite||!(denominator->minimum>0))return fail("Focus weights are not finite and positive");
    Image coarseImage;Window coarseRegion;
    if(coarse){const int cx=std::max(0,x/2-2),cy=std::max(0,y/2-2);
      const int ex=std::min(coarse->width(),(x+region.width+1)/2+3),ey=std::min(coarse->height(),(y+region.height+1)/2+3);
      coarseRegion={cx,cy,ex-cx,ey-cy};auto loaded=coarse->load(coarseRegion,coarseTarget,check);if(!loaded)return std::unexpected(loaded.error());coarseImage=*loaded;}
    auto result=execute(impl_->context,(*fine)->epoch,[&](Core&,hal::CommandList&,GpuRecorder& recorder)->Result<void>{
      auto fineView=external(recorder,*fine);fineView.originX=x;fineView.originY=y;fineView.fullWidth=width();fineView.fullHeight=height();
      View output;
      if(coarse){auto coarseView=external(recorder,coarseImage);coarseView.originX=coarseRegion.x;coarseView.originY=coarseRegion.y;
        coarseView.fullWidth=coarse->width();coarseView.fullHeight=coarse->height();output=recordReconstructUpAdd(recorder,fineView,coarseView);}
      else output=recordNormalizePacked(recorder,fineView,fineView.handle);
      return output?Result<void>{}:fail(recorder.err);
    },{},check);if(!result)return result;
    if(auto stored=store(region,*fine,check);!stored)return stored;
  }
  return {};
}
Result<Statistics> Plane::range(const Checkpoint& check){
  if(impl_->device)return statistics(impl_->device,check);
  Statistics result;result.minimum=INFINITY;result.maximum=-INFINITY;Image target;
  for(int y=0;y<height();y+=256)for(int x=0;x<width();x+=256){
    auto image=load({x,y,std::min(256,width()-x),std::min(256,height()-y)},target,check);if(!image)return std::unexpected(image.error());
    auto part=statistics(*image,check);if(!part)return std::unexpected(part.error());
    result.minimum=std::min(result.minimum,part->minimum);result.maximum=std::max(result.maximum,part->maximum);
    result.sum+=part->sum;result.finite+=part->finite;result.nonfinite+=part->nonfinite;
  }
  return result;
}
namespace {
class PlaneSource final:public SourceStore{
 public:
  PlaneSource(std::shared_ptr<Plane> plane,ShotMetadata meta,bool scene,std::optional<SourceRange> range)
    :plane_(std::move(plane)),metadata_(std::move(meta)),scene_(scene),range_(range){static std::atomic<std::uint64_t> next{1ull<<59};id_=next++;host_=std::make_shared<SourceImage>();host_->meta=metadata_;host_->sceneReferred=scene_;}
  int width()const override{return plane_->width();}int height()const override{return plane_->height();}
  bool sceneReferred()const override{return scene_;}std::uint64_t identity()const override{return id_;}
  std::optional<SourceRange> knownRange()const override{return range_;}
  bool supportsDeviceWindows()const override{return true;}
  std::shared_ptr<SourceTransfers> transfers()const override{return plane_->transfers();}
  Result<ImageF> readRows(int y,int n)override{return rgb({0,y,width(),n});}
  const float* window(int x,int y,int w,int h,std::size_t& pitch)override{
    std::lock_guard lock(mutex_);auto pixels=rgb({x,y,w,h});if(!pixels)return nullptr;
    window_=std::move(*pixels);pitch=std::size_t(w)*3;return window_.data.data();
  }
  Result<Image> deviceWindowInto(int x,int y,int w,int h,const Image& target,const Checkpoint& check={})override{
    // File-backed planes already hold their pixels in the packed RGBA32F
    // layout the device target uses. Reuse Plane::load so the window goes
    // packed -> staging -> shared HAL upload, never packed -> RGB floats ->
    // temporary SourceImage -> repacked upload.
    Image reusable=target;
    return plane_->load({x,y,w,h},reusable,check);
  }
  bool attachHostBacking(const std::shared_ptr<SourceImage>& backing)override{std::lock_guard lock(mutex_);if(ready_)return host_==backing;host_=backing;return bool(backing);}
  std::shared_ptr<const SourceImage> hostBacking()const override{std::lock_guard lock(mutex_);return ready_?host_:nullptr;}
  const SourceImage* image()const override{std::lock_guard lock(mutex_);return ready_?host_.get():nullptr;}
  Result<std::shared_ptr<const SourceImage>> materializeHost()override{
    std::lock_guard lock(mutex_);if(!ready_){ImageF image(width(),height());for(int y=0;y<height();y+=64){auto band=readRows(y,std::min(64,height()-y));if(!band)return std::unexpected(band.error());std::copy(band->data.begin(),band->data.end(),image.row(y));}
      host_->linear=std::move(image);ready_=true;}
    return std::shared_ptr<const SourceImage>(host_);
  }
  bool hasGuide()const override{return true;}
  Result<std::shared_ptr<SourceImage>> guide(int edge)override{
    return guides_.get(edge,[&]{return windowGuide(*this,edge,metadata_);});
  }
 private:
  Result<ImageF> rgb(Window region){auto packed=plane_->readPacked(region);if(!packed)return std::unexpected(packed.error());ImageF image(region.width,region.height);
    for(std::size_t i=0;i<std::size_t(region.width)*region.height;++i)for(int c=0;c<3;++c)image.data[i*3+c]=(*packed)[i*4+c];return image;}
  std::shared_ptr<Plane> plane_;ShotMetadata metadata_;bool scene_;std::optional<SourceRange> range_;std::uint64_t id_;
  mutable std::mutex mutex_;std::shared_ptr<SourceImage> host_;bool ready_=false;ImageF window_;
  SourceGuideCache guides_;
};
}
Result<std::shared_ptr<SourceStore>> Plane::publish(ShotMetadata metadata,std::optional<SourceRange> range){
  if(impl_->published)return fail("packed plane already published");impl_->published=true;
  if(impl_->device)return std::shared_ptr<SourceStore>(std::make_shared<DeviceSourceStore>(impl_->device,std::move(metadata),DeviceSourceStore::Materialize{},range));
  return std::shared_ptr<SourceStore>(std::make_shared<PlaneSource>(shared_from_this(),std::move(metadata),impl_->scene,range));
}
}
