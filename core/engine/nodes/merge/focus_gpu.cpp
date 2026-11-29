#include "focus_gpu.h"
#include "source_gpu.h"
#include "merge_plane.h"
#include "engine/exec/gpu_executor.h"
#include "engine/exec/gpu_runtime.h"
#include "src/pipeline/export_stream.h"
#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstdio>
#include <cstring>
#include <optional>
#include <chrono>
#include <limits>

namespace dapple::engine::gpu::merge {
namespace {
using Source=mergeutil::Source;
struct Cancelled{};
void check(const MergeControl& control){if(control.cancelled())throw Cancelled{};}
template<class F> auto guarded(const MergeControl& control,F&& work)->decltype(work()){
  try{check(control);return work();}catch(const Cancelled&){return fail("cancelled");}
}
bool addBytes(std::uint64_t& total,std::uint64_t amount){if(amount>UINT64_MAX-total)return false;total+=amount;return true;}
View located(View image,int x,int y,int fullWidth,int fullHeight){image.originX=x;image.originY=y;image.fullWidth=fullWidth;image.fullHeight=fullHeight;return image;}
// Opt-in host spans and monotonically sampled counters. Producer wall contains
// its own GPU waits; these columns overlap and must not be added as a total.
struct PhaseTrace{
  const char* phase;std::shared_ptr<SourceTransfers> transfers;
  std::chrono::steady_clock::time_point start=std::chrono::steady_clock::now();
  Counters before=counters();std::uint64_t drains=deviceSourceCounters().drainSubmits;
  std::array<std::uint64_t,12> values{};
  std::array<std::uint64_t,12> snapshot()const{return {transfers->imageAllocations.load(),transfers->sourceWindows.load(),transfers->sourceWindowPixels.load(),
    transfers->sourceWindowNs.load(),transfers->mosaicUploads.load(),transfers->reconstructionPixels.load(),transfers->reconstructionSetupNs.load(),
    transfers->reconstructionPrepNs.load(),transfers->reconstructionQueueNs.load(),transfers->reconstructionWaitNs.load(),transfers->reconstructionTurnWaitNs.load(),transfers->sourceUploads.load()};}
  PhaseTrace(const char* label,const std::shared_ptr<SourceTransfers>& source):phase(label),transfers(source){values=snapshot();}
  ~PhaseTrace(){
    const char* trace=std::getenv("DAPPLE_PREFETCH_TIMING");if(!trace||std::strcmp(trace,"1"))return;
    const auto after=counters();auto delta=snapshot();for(std::size_t i=0;i<delta.size();++i)delta[i]-=values[i];
    const double wall=std::chrono::duration<double>(std::chrono::steady_clock::now()-start).count();
    std::fprintf(stderr,"FOCUS_PHASE phase=%s wall=%.9f record=%.9f queue=%.9f wait=%.9f turnWait=%.9f passes=%llu submits=%llu waits=%llu drains=%llu allocs=%llu sourceWindows=%llu sourcePixels=%llu producerWall=%.9f mosaicUploads=%llu reconstructionPixels=%llu reconstructionSetup=%.9f reconstructionPrep=%.9f reconstructionQueue=%.9f reconstructionWait=%.9f reconstructionTurnWait=%.9f uploads=%llu\n",
      phase,wall,(after.recordNs-before.recordNs)*1e-9,(after.queueNs-before.queueNs)*1e-9,(after.waitNs-before.waitNs)*1e-9,(after.turnWaitNs-before.turnWaitNs)*1e-9,
      (unsigned long long)(after.passes-before.passes),(unsigned long long)(after.submits-before.submits),(unsigned long long)(after.waits-before.waits),
      (unsigned long long)(deviceSourceCounters().drainSubmits-drains),(unsigned long long)delta[0],(unsigned long long)delta[1],(unsigned long long)delta[2],delta[3]*1e-9,
      (unsigned long long)delta[4],(unsigned long long)delta[5],delta[6]*1e-9,delta[7]*1e-9,delta[8]*1e-9,delta[9]*1e-9,delta[10]*1e-9,(unsigned long long)delta[11]);
    std::fprintf(stderr,"FOCUS_GRAPH phase=%s recordGraph=%.9f queueSubmit=%.9f poolCreated=%llu descriptorTrims=%llu\n",phase,
      (after.graphRecordNs-before.graphRecordNs)*1e-9,(after.queueSubmitNs-before.queueSubmitNs)*1e-9,
      (unsigned long long)(after.poolCreated-before.poolCreated),(unsigned long long)(after.descriptorTrims-before.descriptorTrims));
  }
};

class FocusOps final:public mergeutil::FocusImageOps{
 public:
  explicit FocusOps(std::shared_ptr<Context> context):context_(std::move(context)),epoch_(context_->epoch()){}
  ~FocusOps()override{
    // A failed/cancelled job may have no later editor frame to fence retirements.
    // Keep successful result leases alive in the returned SourceStore, release
    // only this job's private references, then use the existing bounded fence.
    inputTarget_.reset();baseTarget_.reset();rebuilt_.reset();sums_.clear();base_.pixels.reset();
    try{(void)collectDeviceSources(context_);}catch(...){/* destruction never replaces the original error */}
  }
  std::uint64_t futureScratchReserve() const override {
    std::uint64_t reserve=foregroundReserve_;
    return addBytes(reserve,128ull<<20)?reserve:UINT64_MAX;
  }
  std::uint64_t inputReserve(int width,int height) const override {
    if(!sums_.empty())return foregroundReserve_;
    if(width<=0||height<=0)return UINT64_MAX;
    std::uint64_t reserve=0;int levels=0;
    for(;;){const auto pixels=std::uint64_t(width)*height;
      if(pixels>UINT64_MAX/16||!addBytes(reserve,pixels*16))return UINT64_MAX;
      if(std::min(width,height)<=24||++levels>=9)break;
      width=(width+1)/2;height=(height+1)/2;
    }
    return addBytes(reserve,128ull<<20)?reserve:UINT64_MAX;
  }
  Result<void> initialize(const Source& base,const std::vector<std::pair<int,int>>& sizes,const MergeControl& control)override{
    PhaseTrace trace("initialize",transfers_);
    return guarded(control,[&]()->Result<void>{
      base_=base;if(base.pixels->transfers())transfers_=base.pixels->transfers();sizes_=sizes;if(sizes.empty())return fail("Focus pyramid is empty");
      width_=base.pixels->width();height_=base.pixels->height();
      split_=std::min(3,int(sizes.size())-1);tileEdge_=256;
      if(const char* tile=std::getenv("DAPPLE_FOCUS_TILE_EDGE")){int edge=std::atoi(tile);if(edge>=16&&edge<=1024&&(edge&(edge-1))==0)tileEdge_=edge;}
      if(const char* coarse=std::getenv("DAPPLE_FOCUS_COARSE_LEVEL")){int level=std::atoi(coarse);if(level>=0&&level<int(sizes.size()))split_=level;}
      tileEdge_=std::max(tileEdge_,1<<split_);
      std::uint64_t sums=0;for(auto [w,h]:sizes){if(w<=0||h<=0||std::uint64_t(w)*h>UINT64_MAX/16||!addBytes(sums,std::uint64_t(w)*h*16))return fail("Focus pyramid allocation overflow");}
      trimMosaicCache(0);
      auto choose = [&]() {
        const auto budget=xstream::gpuBudget().bytes;
        // Keep all original pyramid levels. Only the fine/coarse boundary and
        // exact halo-preserving tile layout vary with additional headroom.
        std::uint64_t resident=sums;
        for(int spilled=0;spilled<int(sizes.size());++spilled){
          bool supported=true;
          for(std::size_t i=std::size_t(spilled);i<sizes.size();++i)
            supported &= std::uint32_t(sizes[i].first)<=context_->caps().maxImage2D && std::uint32_t(sizes[i].second)<=context_->caps().maxImage2D;
          for (int level=std::max(split_,spilled);supported&&level<int(sizes.size());++level) {
            const int phase=1<<level;
            const int halo=((9+4*phase+phase-1)/phase)*phase;
            for (int tile=std::max(tileEdge_,phase);tile>=phase;tile/=2) {
              const auto edge=std::uint64_t(tile)+2*std::uint64_t(halo);
              const auto [cw,ch]=sizes_[level];
              if (edge>UINT64_MAX/edge || edge*edge>UINT64_MAX/128) continue;
              std::uint64_t reserve=std::uint64_t(cw)*ch*24;
              if (!addBytes(reserve,edge*edge*128)||!addBytes(reserve,std::uint64_t(tile)*tile*16*spilled)) continue;
              if (!xstream::fitsAdditional(budget,resident,reserve)) continue;
              split_=level;tileEdge_=tile;halo_=halo;spillCount_=spilled;
              foregroundReserve_=reserve;forecast_=resident+reserve+(128ull<<20);budget_=budget;
              return true;
            }
          }
          resident-=std::uint64_t(sizes[spilled].first)*sizes[spilled].second*16;
        }
        return false;
      };
      if (!choose()) {
        if (auto* provider=engine::gpuProvider()) provider->trimPool(0);
        if (!choose()) return fail("GPU focus working pyramid exceeds the current shared-memory budget");
      }
      for(std::size_t i=0;i<sizes.size();++i){const auto [w,h]=sizes[i];check(control);
        auto sum=Plane::create(context_,w,h,base.sceneReferred,transfers_,int(i)<spillCount_);
        if(!sum)return std::unexpected(sum.error());sums_.push_back(std::move(*sum));}
      return {};
    });
  }
  Result<mergeutil::ScalarGuide> registration(const Source& source,const MergeControl& control)override{
    PhaseTrace trace("registration",transfers_);
    return guarded(control,[&]()->Result<mergeutil::ScalarGuide>{
      const int width=source.pixels->width(),height=source.pixels->height();const double scale=std::min(1.,1024./std::max(width,height));
      const int w=std::max(1,int(std::nearbyint(width*scale))),h=std::max(1,int(std::nearbyint(height*scale)));
      auto grid=areaGrid(width,height,w,h,1./scale,1./scale);if(!grid)return std::unexpected(grid.error());
      auto guide=allocateDeviceImage(context_,w,h,hal::Format::R32F,source.sceneReferred,transfers_);if(!guide)return std::unexpected(guide.error());
      Image target;const auto resident=source.pixels->deviceImage();
      for(int y=0;y<h;y+=128)for(int x=0;x<w;x+=128){
        check(control);const int ew=std::min(128,w-x),eh=std::min(128,h-y);
        const int sx=int(std::floor(x/scale)),sy=int(std::floor(y/scale));
        const int ex=std::min(width,int(std::ceil((x+ew)/scale))),ey=std::min(height,int(std::ceil((y+eh)/scale)));
        Image input;
        if(!resident){auto loaded=sourceWindow(source,{sx,sy,ex-sx,ey-sy},target,[&]{check(control);});if(!loaded)return std::unexpected(loaded.error());input=*loaded;}
        auto result=execute(context_,epoch_,[&](Core& core,hal::CommandList& command,GpuRecorder& recorder)->Result<void>{
          if(!prepareArea(core,command,recorder,*grid))return fail(recorder.err);
          const auto full=resident?recordSourceWindow(recorder,resident,{sx,sy,ex-sx,ey-sy}):located(external(recorder,input),sx,sy,width,height);
          const auto log=recordLogLuma(recorder,full);const auto small=recordArea(recorder,log,{x,y,ew,eh},*grid);
          View output{recorder.g.external((*guide)->image),w,h,hal::Format::R32F};
          return recordCopyWindow(recorder,small,output,{0,0,ew,eh},x,y)?Result<void>{}:fail(recorder.err);
        },{},[&]{check(control);});if(!result)return std::unexpected(result.error());
      }
      if(!completeDeviceImage(*guide))return fail("Focus registration generation changed");
      auto smooth=gaussian(*guide,1.,2,[&]{check(control);});if(!smooth)return std::unexpected(smooth.error());
      auto values=download(*smooth,false,Readback::Guide);if(!values)return std::unexpected(values.error());
      target.reset();source.pixels->releaseDeviceWindows();
      return mergeutil::ScalarGuide{w,h,std::move(*values),*smooth};
    });
  }
  Result<bool> duplicate(const Source& source,const MergeControl& control)override{
    PhaseTrace trace("duplicate",transfers_);
    return guarded(control,[&]()->Result<bool>{
      if(source.pixels==base_.pixels)return true;
      for(int y=0;y<height_;y+=tileEdge_)for(int x=0;x<width_;x+=tileEdge_){
        const Window region{x,y,std::min(tileEdge_,width_-x),std::min(tileEdge_,height_-y)};
        auto a=sourceWindow(base_,region,baseTarget_,[&]{check(control);});if(!a)return std::unexpected(a.error());
        auto b=sourceWindow(source,region,inputTarget_,[&]{check(control);});if(!b)return std::unexpected(b.error());
        auto delta=binary(Binary::Subtract,*a,*b,0,[&]{check(control);});if(!delta)return std::unexpected(delta.error());
        auto range=statistics(*delta,[&]{check(control);});if(!range)return std::unexpected(range.error());
        if(range->nonfinite)return fail("Focus input contains non-finite colors");
        if(std::max(std::abs(range->minimum),std::abs(range->maximum))>=1e-7f)return false;
      }
      return true;
    });
  }
  Result<double> align(Source& source,const std::array<float,6>& inverse,const MergeControl& control)override{
    PhaseTrace trace("align-valid",transfers_);
    return guarded(control,[&]()->Result<double>{
      auto grid=affineGrid(width_,height_,inverse);if(!grid)return std::unexpected(grid.error());affine_=inverse;grid_=std::move(*grid);alignedIdentity_=source.pixels->identity();
      auto valid=affineValidCount(*grid_);if(!valid)return std::unexpected(valid.error());
      return double(*valid)/(double(width_)*height_);
    });
  }
  Result<void> accumulate(const Source& source,bool base,const MergeControl& control)override{
    PhaseTrace trace(base?"accumulate-base":"accumulate",transfers_);
    return guarded(control,[&]()->Result<void>{
      const char* setting=std::getenv("DAPPLE_FOCUS_FUSED_LAP");const bool fused=!setting||std::strcmp(setting,"off")!=0;
      const auto [cw,ch]=sizes_[split_];
      auto color=allocateDeviceImage(context_,cw,ch,hal::Format::RGBA32F,source.sceneReferred,transfers_);
      auto weight=allocateDeviceImage(context_,cw,ch,hal::Format::R32F,true,transfers_);
      auto validity=allocateDeviceImage(context_,cw,ch,hal::Format::R32F,true,transfers_);
      if(!color)return std::unexpected(color.error());if(!weight)return std::unexpected(weight.error());if(!validity)return std::unexpected(validity.error());
      const bool aligned=!base&&grid_&&alignedIdentity_==source.pixels->identity();const int phase=1<<split_;
      const auto residentInput=source.pixels->deviceImage(),residentBase=base_.pixels->deviceImage();
      std::vector<Image> fineTargets(static_cast<std::size_t>(spillCount_));
      for(int y=0;y<height_;y+=tileEdge_)for(int x=0;x<width_;x+=tileEdge_){
        check(control);const int coreW=std::min(tileEdge_,width_-x),coreH=std::min(tileEdge_,height_-y);
        const int ox=std::max(0,x-halo_)/phase*phase,oy=std::max(0,y-halo_)/phase*phase;
        const int ex=std::min(width_,((std::min(width_,x+coreW+halo_)+phase-1)/phase)*phase);
        const int ey=std::min(height_,((std::min(height_,y+coreH+halo_)+phase-1)/phase)*phase);
        const Window expanded{ox,oy,ex-ox,ey-oy};const Window inputRegion=aligned?mapped(expanded):expanded;
        Image input;
        if(!residentInput){auto pixels=sourceWindow(source,inputRegion,inputTarget_,[&]{check(control);});if(!pixels)return std::unexpected(pixels.error());input=*pixels;}
        Image basePixels;if(aligned&&!residentBase){auto pixels=sourceWindow(base_,expanded,baseTarget_,[&]{check(control);});if(!pixels)return std::unexpected(pixels.error());basePixels=std::move(*pixels);}
        std::vector<Window> fineRegions;
        for(int level=0;level<spillCount_;++level){const int factor=1<<level;
          Window region{x/factor,y/factor,(x+coreW+factor-1)/factor-x/factor,(y+coreH+factor-1)/factor-y/factor};
          auto loaded=sums_[level]->load(region,fineTargets[std::size_t(level)],[&]{check(control);});
          if(!loaded)return std::unexpected(loaded.error());fineRegions.push_back(region);
        }
        auto result=execute(context_,epoch_,[&](Core& core,hal::CommandList& command,GpuRecorder& recorder)->Result<void>{
          if(!prepareGaussian(core,command,recorder,2.,8))return fail(recorder.err);
          auto current=residentInput?recordSourceWindow(recorder,residentInput,inputRegion):located(external(recorder,input),inputRegion.x,inputRegion.y,width_,height_);View valid;
          if(aligned){
            if(!prepareAffine(core,command,recorder,*grid_))return fail(recorder.err);
            current=recordWarpAffine(recorder,current,expanded,*grid_);valid=recordValidMask(recorder,expanded,*grid_);
            const auto baseView=residentBase?recordSourceWindow(recorder,residentBase,expanded):located(external(recorder,basePixels),ox,oy,width_,height_);
            current=located(recordFillInvalid(recorder,current,baseView,valid),ox,oy,width_,height_);
          }else valid=located(recordConstant(recorder,expanded.width,expanded.height,true,1),ox,oy,width_,height_);
          auto weights=recordPowerWeight(recorder,recordGaussian(recorder,recordFocusEnergy(recorder,recordLogLuma(recorder,current)),8),base);
          if(!base)weights=recordBinary(recorder,Binary::Multiply,weights,valid);
          for(int level=0;level<split_;++level){
            auto next=recordPyrDown(recorder,current);View up;if(!fused)up=recordPyrUp(recorder,next,current.width,current.height);
            const int factor=1<<level;const Window local{(x-ox)/factor,(y-oy)/factor,(x+coreW+factor-1)/factor-x/factor,(y+coreH+factor-1)/factor-y/factor};
            const bool spilled=level<spillCount_;
            const auto sum=spilled?external(recorder,fineTargets[std::size_t(level)]):sums_[level]->recordView(recorder);
            const int dx=spilled?0:x/factor,dy=spilled?0:y/factor;
            if(!(fused?recordAccumulatePyramidWindow(recorder,sum,current,weights,valid,next,local,dx,dy):
                recordAccumulateWindow(recorder,sum,current,weights,valid,up,local,dx,dy)))return fail(recorder.err);
            current=next;weights=recordPyrDown(recorder,weights);valid=recordPyrDown(recorder,valid);
          }
          const Window local{(x-ox)/phase,(y-oy)/phase,(x+coreW+phase-1)/phase-x/phase,(y+coreH+phase-1)/phase-y/phase};
          const std::array<std::pair<View,Image>,3> planes{{{current,*color},{weights,*weight},{valid,*validity}}};
          for(const auto& [plane,image]:planes){View target{recorder.g.external(image->image),cw,ch,image->image.fmt};
            if(!recordCopyWindow(recorder,plane,target,local,x/phase,y/phase))return fail(recorder.err);}
          return {};
        },{},[&]{check(control);});if(!result)return std::unexpected(result.error());
        for(int level=0;level<spillCount_;++level)
          if(auto written=sums_[level]->store(fineRegions[std::size_t(level)],fineTargets[std::size_t(level)],[&]{check(control);});!written)
            return std::unexpected(written.error());
      }
      if(!completeDeviceImage(*color)||!completeDeviceImage(*weight)||!completeDeviceImage(*validity))return fail("Focus coarse input generation changed");
      auto result=execute(context_,epoch_,[&](Core&,hal::CommandList&,GpuRecorder& recorder)->Result<void>{
        auto current=external(recorder,*color),weights=external(recorder,*weight),valid=external(recorder,*validity);
        for(std::size_t level=std::size_t(split_);level<sizes_.size();++level){
          View next,up;if(level+1<sizes_.size()){next=recordPyrDown(recorder,current);if(!fused)up=recordPyrUp(recorder,next,current.width,current.height);}
          if(!(fused?recordAccumulatePyramidWindow(recorder,sums_[level]->recordView(recorder),current,weights,valid,next,{0,0,current.width,current.height},0,0):
              recordAccumulate(recorder,sums_[level]->recordView(recorder),current,weights,valid,up)))return fail(recorder.err);
          if(next){current=next;weights=recordPyrDown(recorder,weights);valid=recordPyrDown(recorder,valid);}
        }return {};
      },{},[&]{check(control);});
      source.pixels->releaseDeviceWindows();base_.pixels->releaseDeviceWindows();inputTarget_.reset();baseTarget_.reset();return result;
    });
  }
  Result<void> finishLevel(int level,const MergeControl& control)override{
    PhaseTrace trace("reconstruct-level",transfers_);
    return guarded(control,[&]()->Result<void>{if(level<0||std::size_t(level)>=sums_.size())return fail("invalid focus reconstruction level");
      auto result=sums_[level]->normalize(rebuilt_,[&]{check(control);});if(!result)return result;
      rebuilt_=sums_[level];if(std::size_t(level+1)<sums_.size())sums_[level+1].reset();return {};});
  }
  Result<Source> finish(double& maximum,const MergeControl& control)override{
    PhaseTrace trace("finish",transfers_);
    return guarded(control,[&]()->Result<Source>{
      auto range=rebuilt_->range([&]{check(control);});if(!range)return std::unexpected(range.error());
      if(range->nonfinite)return fail("Focus result contains non-finite colors");maximum=std::max(0.,double(range->maximum));
      Source result;result.metadata=base_.metadata;result.sceneReferred=base_.sceneReferred;
      auto published=rebuilt_->publish(result.metadata,SourceRange{range->minimum,range->maximum,range->finite});
      if(!published)return std::unexpected(published.error());result.pixels=std::move(*published);
      if(const char* trace=std::getenv("DAPPLE_PREFETCH_TIMING");trace&&std::strcmp(trace,"1")==0)
        std::fprintf(stderr,"dapple_focus_gpu input=%dx%d levels=%zu fine=%d tile=%d halo=%d forecast=%llu budget=%llu uploads=%llu mosaicUploads=%llu\n",
          width_,height_,sizes_.size(),split_,tileEdge_,halo_,static_cast<unsigned long long>(forecast_),static_cast<unsigned long long>(budget_),
          static_cast<unsigned long long>(transfers_->sourceUploads.load()),static_cast<unsigned long long>(transfers_->mosaicUploads.load()));
      trimMosaicCache(0);return result;
    });
  }
 private:
  Window mapped(Window output)const{
    double minX=INFINITY,minY=INFINITY,maxX=-INFINITY,maxY=-INFINITY;
    for(int y:{output.y,output.y+output.height-1})for(int x:{output.x,output.x+output.width-1}){
      const double sx=double(affine_[0])*x+double(affine_[1])*y+affine_[2],sy=double(affine_[3])*x+double(affine_[4])*y+affine_[5];
      minX=std::min(minX,sx);maxX=std::max(maxX,sx);minY=std::min(minY,sy);maxY=std::max(maxY,sy);
    }
    const int x=std::clamp(int(std::floor(minX))-2,0,width_-1),y=std::clamp(int(std::floor(minY))-2,0,height_-1);
    const int ex=std::clamp(int(std::ceil(maxX))+3,x+1,width_),ey=std::clamp(int(std::ceil(maxY))+3,y+1,height_);return {x,y,ex-x,ey-y};
  }
  std::shared_ptr<Context> context_;std::uint64_t epoch_;std::shared_ptr<SourceTransfers> transfers_=std::make_shared<SourceTransfers>();
  Source base_;std::vector<std::pair<int,int>> sizes_;std::vector<std::shared_ptr<Plane>> sums_;int width_=0,height_=0,split_=0,tileEdge_=256,halo_=0,spillCount_=0;
  Image inputTarget_,baseTarget_;std::shared_ptr<Plane> rebuilt_;std::optional<AffineGrid> grid_;std::array<float,6> affine_{};std::uint64_t alignedIdentity_=0,forecast_=0,budget_=0,foregroundReserve_=0;
};
std::unique_ptr<mergeutil::FocusImageOps> makeFocusOps(){
  if(!runtimeEnabled())return {};std::string error;auto context=sharedContext(&error);if(!context)return {};
  return std::make_unique<FocusOps>(std::move(context));
}
}
void installFocusBackend(){mergeutil::installFocusImageOpsFactory(&makeFocusOps);}
} // namespace dapple::engine::gpu::merge
