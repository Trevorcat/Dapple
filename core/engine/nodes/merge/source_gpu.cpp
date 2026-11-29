#include "source_gpu.h"
#include "registration_gpu.h"
#include "engine/exec/gpu_executor.h"
#include "engine/nodes/demosaic/demosaic_backend.h"
#include "src/image/resize_rows.h"
#include "src/support/file_util.h"
#include "decoders/raw_preparation.h"
#include "src/pipeline/export_stream.h"
#include <limits>
#include <cstdio>
#include <cmath>
#include <cstring>
#include <cstdlib>
#include <chrono>

namespace dapple::engine::gpu::merge {
using Source=mergeutil::Source;
namespace {
const DecoderRegistry& sourceDecoders() {
  static const DecoderRegistry registry = DecoderRegistry::withBuiltins();
  return registry;
}
Result<mergeutil::Source> hostSource(SourceImage decoded) {
  if (decoded.linear.width < 2 || decoded.linear.height < 2 || decoded.linear.data.size() !=
      std::size_t(decoded.linear.width) * decoded.linear.height * 3)
    return fail("Merge input has invalid dimensions or pixel storage");
  for (float value : decoded.linear.data)
    if (!std::isfinite(value)) return fail("Merge input contains non-finite colors");
  mergeutil::Source source;
  source.metadata = decoded.meta;
  source.sceneReferred = decoded.sceneReferred;
  source.host = std::make_shared<SourceImage>(std::move(decoded));
  source.pixels = std::make_shared<engine::MemorySourceStore>(source.host);
  return source;
} struct SourceCancelled {}; }
Result<void> reuseTarget(Image& target,const std::shared_ptr<Context>& context,int width,int height,
                         hal::Format format,bool scene,const std::shared_ptr<SourceTransfers>& transfers){
  if(width<=0||height<=0)return fail("invalid reusable image extent");
  if(target){
    if(target.use_count()!=1||target->lifetime.use_count()!=1)return fail("previous device window is still borrowed");
    if(target->context==context&&target->epoch==context->epoch()&&target->image.fmt==format){
      if(target->image.w>=std::uint32_t(width)&&target->image.h>=std::uint32_t(height)){
        // A consumed private window may carry a completed logical view. Rearm
        // that view only after every borrower released it; keep the allocation
        // and original generation owner, with this request's logical extent.
        auto view=std::make_shared<DeviceImageLease>(*target);
        view->width=width;view->height=height;view->completed=std::make_shared<std::atomic<bool>>(false);
        target=std::move(view);return {};
      }
      width=std::max(width,int(target->image.w));height=std::max(height,int(target->image.h));
    }
  }
  target.reset();auto result=allocateDeviceImage(context,width,height,format,scene,transfers);
  if(!result)return std::unexpected(result.error());target=std::move(*result);return {};
}
Result<Image> sourceWindow(const mergeutil::Source& source,Window window,Image& target,const Checkpoint& checkpoint){
  if(!source.pixels)return fail("merge input has no canonical store");
  if(checkpoint)checkpoint();
  // Shared context lookup is outside every device turn and producer mutex.
  std::string error;auto context=sharedContext(&error);if(!context)return fail(error);
  if(auto prepared=reuseTarget(target,context,window.width,window.height,hal::Format::RGBA32F,source.sceneReferred,source.pixels->transfers());!prepared)
    return std::unexpected(prepared.error());
  const auto start=std::chrono::steady_clock::now();
  auto result=source.pixels->deviceWindowInto(window.x,window.y,window.width,window.height,target,checkpoint);
  if(const auto transfers=source.pixels->transfers()){
    ++transfers->sourceWindows;transfers->sourceWindowPixels+=std::uint64_t(window.width)*window.height;
    transfers->sourceWindowNs+=std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now()-start).count();
  }
  return result;
}
namespace {
Result<Source> residentWorkingSource(const std::shared_ptr<Context>& context,Source source,int longEdge,const Checkpoint& check){
  const auto geometry=::dapple::resize::geom(source.pixels->width(),source.pixels->height(),longEdge);
  if(geometry.copy)return source;
  auto output=allocateDeviceImage(context,geometry.dw,geometry.dh,hal::Format::RGBA32F,source.sceneReferred,source.pixels->transfers());
  if(!output)return std::unexpected(output.error());Image target;
  // Bounded row groups, not a full-height horizontal intermediate. The original
  // CPU-decoded source crosses to FP32 once; all resizing remains on this GPU.
  for(int y=0;y<geometry.dh;y+=128){
    if(check)check();const int h=std::min(128,geometry.dh-y);
    const int sy=int(std::floor(y*geometry.sy)),ey=std::min(geometry.srcH,int(std::ceil((y+h)*geometry.sy)));
    auto input=sourceWindow(source,{0,sy,geometry.srcW,ey-sy},target,check);if(!input)return std::unexpected(input.error());
    auto result=execute(context,(*output)->epoch,[&](Core&,hal::CommandList&,GpuRecorder& recorder)->Result<void>{
      auto view=external(recorder,*input);view.originY=sy;view.fullWidth=geometry.srcW;view.fullHeight=geometry.srcH;
      auto resized=recordBox(recorder,view,{0,y,geometry.dw,h},geometry.dw,geometry.dh);
      View destination{recorder.g.external((*output)->image),geometry.dw,geometry.dh,hal::Format::RGBA32F};
      return recordCopyWindow(recorder,resized,destination,{0,0,geometry.dw,h},0,y)?Result<void>{}:fail(recorder.err);
    },{},check);if(!result)return std::unexpected(result.error());
  }
  if(!completeDeviceImage(*output))return fail("working source generation changed");
  source.pixels=std::make_shared<DeviceSourceStore>(*output,source.metadata);return source;
}
class ResizedWindowSource final:public SourceStore{
 public:
  bool supportsDeviceWindows() const override { return true; }
  ResizedWindowSource(mergeutil::Source source,int longEdge):source_(std::move(source)),geometry_(::dapple::resize::geom(source_.pixels->width(),source_.pixels->height(),longEdge)){
    static std::atomic<std::uint64_t> ids{std::uint64_t(1)<<62};identity_=ids.fetch_add(1);
  }
  int width()const override{return geometry_.dw;}int height()const override{return geometry_.dh;}
  bool sceneReferred()const override{return source_.sceneReferred;}
  std::uint64_t identity()const override{return identity_;}
  std::shared_ptr<SourceTransfers> transfers()const override{return source_.pixels->transfers();}
  void releaseDeviceWindows()override{
    std::lock_guard<std::mutex> lock(mutex_);inputTarget_.reset();source_.pixels->releaseDeviceWindows();
  }
  Result<Image> deviceWindow(int x,int y,int w,int h,const std::function<void()>& check={})override{
    if(check)check();std::string error;auto context=sharedContext(&error);if(!context)return fail(error);
    auto allocated=allocateDeviceImage(context,w,h,hal::Format::RGBA32F,sceneReferred(),transfers());
    if(!allocated)return std::unexpected(allocated.error());Image target=std::move(*allocated);return deviceWindowInto(x,y,w,h,target,check);
  }
  Result<Image> deviceWindowInto(int x,int y,int w,int h,const Image& target,const std::function<void()>& check={})override{
    if(x<0||y<0||w<=0||h<=0||w>width()||h>height()||x>width()-w||y>height()-h)return fail("invalid resized source window");
    if(!target||target.use_count()!=1||target->lifetime.use_count()!=1||target->completed->load()||target->image.fmt!=hal::Format::RGBA32F||
        target->image.w<std::uint32_t(w)||target->image.h<std::uint32_t(h))return fail("resized source target is not private and sufficiently large");
    std::lock_guard<std::mutex> lock(mutex_);if(check)check();
    const int sx=int(std::floor(x*geometry_.sx)),sy=int(std::floor(y*geometry_.sy));
    const int ex=std::min(geometry_.srcW,int(std::ceil((x+w)*geometry_.sx))),ey=std::min(geometry_.srcH,int(std::ceil((y+h)*geometry_.sy)));
    auto input=sourceWindow(source_,{sx,sy,ex-sx,ey-sy},inputTarget_,check);if(!input)return std::unexpected(input.error());
    auto output=std::make_shared<DeviceImageLease>(*target);output->width=w;output->height=h;output->sceneReferred=sceneReferred();output->transfers=transfers();
    output->completed=std::make_shared<std::atomic<bool>>(false);
    auto executed=execute(output->context,output->epoch,[&](Core&,hal::CommandList&,GpuRecorder& recorder)->Result<void>{
      auto view=external(recorder,*input);view.originX=sx;view.originY=sy;view.fullWidth=geometry_.srcW;view.fullHeight=geometry_.srcH;
      auto reduced=recordBox(recorder,view,{x,y,w,h},width(),height());
      View destination{recorder.g.external(output->image),w,h,hal::Format::RGBA32F};
      return recordCopyWindow(recorder,reduced,destination,{0,0,w,h},0,0)?Result<void>{}:fail(recorder.err);
    },{output},check);
    if(!executed)return std::unexpected(executed.error());return Image(std::move(output));
  }
  const float* window(int x,int y,int w,int h,std::size_t& pitch)override{
    auto image=deviceWindow(x,y,w,h);if(!image)return nullptr;auto pixels=download(*image);if(!pixels)return nullptr;
    std::lock_guard<std::mutex> lock(hostMutex_);host_=std::move(*pixels);pitch=std::size_t(w)*3;++transfers()->hostMaterializations;return host_.data();
  }
 private:
  mergeutil::Source source_;::dapple::resize::Geom geometry_;std::uint64_t identity_;
  std::mutex mutex_,hostMutex_;Image inputTarget_;std::vector<float> host_;
};
}
std::uint64_t sourcePreparationPeak(const std::filesystem::path& file,const DecodeOptions& options){
    // This is admission only. Unknown/unreadable input remains an ordered
    // loader error, never an error from speculative planning.
    try{
      const auto* decoder=sourceDecoders().find(file);if(!decoder)return 0;
      auto metadata=decoder->probe(file);if(!metadata||metadata->sensorWidth<=0||metadata->sensorHeight<=0)return 0;
      const char* forced=std::getenv("DAPPLE_DEMOSAIC_NODE");const bool forceCpu=forced&&std::strcmp(forced,"cpu")==0;
      if(options.quality==DecodeQuality::Full&&!forceCpu&&(metadata->cfa==CfaKind::Bayer||metadata->cfa==CfaKind::XTrans)){
        auto layout=probeRawPreparation(file);
        if(const char* trace=std::getenv("DAPPLE_PREFETCH_TIMING");trace&&std::strcmp(trace,"1")==0){
          if(layout)std::fprintf(stderr,"MERGE_SOURCE_ADMISSION kind=mosaic raw=%dx%d active=%dx%d pitch=%llu rawBytes=%llu copyBytes=%llu metaBytes=%llu planningPeak=%llu reason=%s\n",
            layout->rawWidth,layout->rawHeight,layout->activeWidth,layout->activeHeight,(unsigned long long)layout->rowBytes,
            (unsigned long long)layout->rawAllocationBytes,(unsigned long long)layout->mosaicCopyBytes,(unsigned long long)layout->metadataBytes,
            (unsigned long long)layout->planningPeakBytes,layout->reason.c_str());
          else std::fprintf(stderr,"MERGE_SOURCE_ADMISSION kind=mosaic planningPeak=0 reason=layout-unavailable\n");
        }
        return layout&&layout->scalar16?layout->planningPeakBytes:0;
      }
      auto w=std::uint64_t(metadata->sensorWidth),h=std::uint64_t(metadata->sensorHeight);
      if(!metadata->rawFormat.empty())if(auto layout=probeRawPreparation(file);layout){w=std::max(w,std::uint64_t(std::max(0,layout->rawWidth)));h=std::max(h,std::uint64_t(std::max(0,layout->rawHeight)));}
      if(w>UINT64_MAX/h||w*h>std::numeric_limits<std::size_t>::max()/30)return 0;
      return std::max<std::uint64_t>(64ull<<20,xstream::predictWholeDecodePeak(int(w),int(h)));
    }catch(...){return 0;}
}
Result<mergeutil::PreparedInput> prepareSource(const std::filesystem::path& file,
    const DecodeOptions& options,const MergeControl& control,const std::shared_ptr<SourceTransfers>& transfers,bool deferMosaicFallback){
  if(control.cancelled())return fail("cancelled");
  const auto* decoder=sourceDecoders().find(file);
  if(!decoder)return fail("Unsupported merge input: "+pathToUtf8(file));
  mergeutil::Source source;
  const char* forced=std::getenv("DAPPLE_DEMOSAIC_NODE");const bool forceCpu=forced&&std::strcmp(forced,"cpu")==0;
  const auto metadata=decoder->probe(file);
  const bool mightMosaic=!metadata||metadata->cfa!=CfaKind::None;
  const auto decodeHost=[decoder,file,options]()->Result<SourceImage>{
    auto result=decoder->decode(file,options);if(!result)return fail(pathToUtf8(file)+": "+result.error().message);return result;
  };
  if(options.quality==DecodeQuality::Full&&!forceCpu&&mightMosaic){
    std::string why;auto recipe=openFullLazy(file,options,&why);
    if(control.cancelled())return fail("cancelled");
    if(recipe){
      source.metadata=recipe->meta.meta;source.sceneReferred=recipe->meta.sceneReferred;
      auto store=canonicalWindowSource(*recipe,transfers);if(!store)return std::unexpected(store.error());source.pixels=std::move(*store);
      // Entries can be dropped while base/current/prefetch keep their own strong
      // recipes. Do not retain the process's old 700 MiB RAW cache as well.
      trimMosaicCacheExcept(recipe->mosaic->key);
    }
  }
  if(!source.pixels){
    if(deferMosaicFallback&&mightMosaic&&options.quality==DecodeQuality::Full&&!forceCpu)
      return mergeutil::PreparedInput{{},decodeHost};
    auto decoded=decodeHost();if(!decoded)return std::unexpected(decoded.error());
    if(control.cancelled())return fail("cancelled");
    auto host = hostSource(std::move(*decoded));
    if (!host) return std::unexpected(host.error());
    source = std::move(*host);
    trimMosaicCache(0);
  }
  return mergeutil::PreparedInput{std::move(source),{}};
}
Result<mergeutil::Source> completeSource(const std::shared_ptr<Context>& context,mergeutil::PreparedInput& input,
    const DecodeOptions& options,const MergeControl& control,const std::shared_ptr<SourceTransfers>& transfers,
    const std::function<std::uint64_t(int,int)>& consumerReserve){
  if(control.cancelled())return fail("cancelled");
  auto& source=input.source;
  if(input.deferredHost){
    auto decoded=input.deferredHost();if(control.cancelled())return fail("cancelled");
    if(!decoded)return std::unexpected(decoded.error());
    auto host = hostSource(std::move(*decoded));
    if (!host) return std::unexpected(host.error());
    source = std::move(*host);
    input.deferredHost = {};
  }
  if (source.host) {
    const auto& pixels=source.host->linear;
    const auto reserve=consumerReserve?consumerReserve(pixels.width,pixels.height):UINT64_MAX;
    const auto bytes=std::uint64_t(pixels.width)*pixels.height*16;
    const bool resident=bytes<=UINT64_MAX-(24ull<<20) &&
      xstream::fitsAdditional(xstream::gpuBudget().bytes,bytes+(24ull<<20),reserve);
    if (resident) {
      Result<Image> image;
      try {image=upload(context,pixels,source.sceneReferred,transfers,[&]{if(control.cancelled())throw SourceCancelled{};});}
      catch(const SourceCancelled&){return fail("cancelled");}
      if(!image)return std::unexpected(image.error());
      source.pixels=std::make_shared<DeviceSourceStore>(*image,source.metadata);
      source.host.reset(); // no second host allocation retained after successful transfer
    } else source.pixels=hostWindowSource(source.host,transfers);
  }
  if(options.wantLongEdge>0&&std::max(source.pixels->width(),source.pixels->height())>options.wantLongEdge){
    if(source.pixels->deviceImage()){
      try{auto working=residentWorkingSource(context,std::move(source),options.wantLongEdge,[&]{if(control.cancelled())throw SourceCancelled{};});
        if(!working)return std::unexpected(working.error());source=std::move(*working);return std::move(source);}
      catch(const SourceCancelled&){return fail("cancelled");}
    }
    source.pixels=std::make_shared<ResizedWindowSource>(source,options.wantLongEdge);
  }
  return std::move(source);
}
Result<mergeutil::Source> loadSource(const std::shared_ptr<Context>& context,const std::filesystem::path& file,
    const DecodeOptions& options,const MergeControl& control,const std::shared_ptr<SourceTransfers>& transfers){
  auto prepared=prepareSource(file,options,control,transfers);if(!prepared)return std::unexpected(prepared.error());
  return completeSource(context,*prepared,options,control,transfers);
}
Result<Image> deviceReducedL2(SourceStore& source,const std::shared_ptr<Context>& context,const Checkpoint& check){
  const int w=(source.width()+3)/4,h=(source.height()+3)/4;
  auto output=allocateDeviceImage(context,w,h,hal::Format::RGBA32F,source.sceneReferred(),source.transfers());
  if(!output)return std::unexpected(output.error());
  // A resident source needs one graph, not one producer/consumer round trip
  // for each bounded output block. Window sources keep the bounded path below.
  if(auto resident=source.deviceImage();resident&&resident->context==context&&
      resident->epoch==context->epoch()&&resident->width==source.width()&&resident->height==source.height()){
    auto reduced=execute(context,resident->epoch,[&](Core&,hal::CommandList&,GpuRecorder& recorder)->Result<void>{
      auto value=recordReducedL2(recorder,external(recorder,resident),{0,0,w,h});
      auto destination=external(recorder,*output);
      return recordCopyWindow(recorder,value,destination,{0,0,w,h},0,0)?Result<void>{}:fail(recorder.err);
    },{*output},check);
    if(!reduced)return std::unexpected(reduced.error());
    return *output;
  }
  Image inputTarget;
  for(int y=0;y<h;y+=128)for(int x=0;x<w;x+=128){
    if(check)check();const int ew=std::min(128,w-x),eh=std::min(128,h-y);
    const Window input{x*4,y*4,std::min(source.width()-x*4,ew*4),std::min(source.height()-y*4,eh*4)};
    if(auto target=reuseTarget(inputTarget,context,input.width,input.height,hal::Format::RGBA32F,source.sceneReferred(),source.transfers());!target)return std::unexpected(target.error());
    auto pixels=source.deviceWindowInto(input.x,input.y,input.width,input.height,inputTarget,check);if(!pixels)return std::unexpected(pixels.error());
    auto result=execute(context,(*output)->epoch,[&](Core&,hal::CommandList&,GpuRecorder& recorder)->Result<void>{
      auto view=external(recorder,*pixels);view.originX=input.x;view.originY=input.y;view.fullWidth=source.width();view.fullHeight=source.height();
      auto reduced=recordReducedL2(recorder,view,{x,y,ew,eh});auto target=external(recorder,*output);
      return recordCopyWindow(recorder,reduced,target,{0,0,ew,eh},x,y)?Result<void>{}:fail(recorder.err);
    },{},check);if(!result)return std::unexpected(result.error());
  }
  if(!completeDeviceImage(*output))return fail("source L2 generation changed");return *output;
}
namespace {
class GpuSourceLoader final : public mergeutil::SourceLoader {
 public:
  explicit GpuSourceLoader(std::shared_ptr<Context> context):context_(std::move(context)) {}
  Result<mergeutil::PreparedInput> prepare(const std::filesystem::path& file,const DecodeOptions& options,
      const MergeControl& control,bool defer) override {
    return prepareSource(file,options,control,transfers_,defer);
  }
  Result<mergeutil::Source> complete(mergeutil::PreparedInput& input,const DecodeOptions& options,
      const MergeControl& control) override {
    return completeSource(context_,input,options,control,transfers_,reserve_);
  }
  void setConsumerReserve(std::function<std::uint64_t(int,int)> forecast) override { reserve_=std::move(forecast); }
  std::uint64_t preparationPeak(const std::filesystem::path& file,const DecodeOptions& options) const override {
    return sourcePreparationPeak(file,options);
  }
 private:
  std::shared_ptr<Context> context_;
  std::function<std::uint64_t(int,int)> reserve_;
  std::shared_ptr<SourceTransfers> transfers_=std::make_shared<SourceTransfers>();
};
std::unique_ptr<mergeutil::SourceLoader> makeGpuSourceLoader() {
  if (!runtimeEnabled()) return {};
  std::string error;auto context=sharedContext(&error);
  return context?std::make_unique<GpuSourceLoader>(std::move(context)):nullptr;
}
}
namespace {
Result<double> registerGpu(const Image& base,const Image& frame,std::array<float,6>& affine,const MergeControl& control){
  try{return affineECCPyramid(base,frame,affine,[&]{if(control.cancelled())throw SourceCancelled{};});}
  catch(const SourceCancelled&){return fail("cancelled");}
}
}
void installSourceBackend() {
  mergeutil::installSourceLoaderFactory(&makeGpuSourceLoader);
  mergeutil::installRegistration(&registerGpu);
}
} // namespace dapple::engine::gpu::merge
