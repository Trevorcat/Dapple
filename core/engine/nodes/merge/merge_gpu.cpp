#include "merge_gpu.h"
#include "engine/exec/gpu_executor.h"
#include "engine/nodes/gpu_common.h"
#include <algorithm>
#include <cmath>
#include <limits>
#include <cstring>
#include <chrono>

namespace dapple::engine::gpu::merge {
namespace {
constexpr std::uint64_t waitNs = 30ull * 1000 * 1000 * 1000;
std::atomic<std::uint64_t> totalSubmits{0}, totalWaits{0}, totalPasses{0}, totalParts{0};
std::atomic<std::uint64_t> totalRecordNs{0},totalQueueNs{0},totalWaitNs{0},totalTurnWaitNs{0};
std::atomic<std::uint64_t> totalGraphRecordNs{0},totalQueueSubmitNs{0},totalPoolCreated{0},totalDescriptorTrims{0};
using Clock=std::chrono::steady_clock;
std::uint64_t elapsedNs(Clock::time_point start){return std::chrono::duration_cast<std::chrono::nanoseconds>(Clock::now()-start).count();}
struct Uniform {
  std::int32_t shape[4]{}, op[4]{};
  float params[4]{}, matrix[3][4]{};
  std::int32_t window[4]{}, place[4]{};
  float lowMatrix[3][4]{};
};
bool valid(const Image& image) {
  return image && image->context && image->lifetime && image->image && image->completed &&
         image->completed->load(std::memory_order_acquire) && image->epoch == image->context->epoch();
}
bool scalar(const Image& image) { return image->image.fmt == hal::Format::R32F; }
bool scalar(View image) { return image.format == hal::Format::R32F; }
View dispatch(GpuRecorder& recorder, const std::array<View, 5>& input, Uniform u, int width, int height,
                hal::Format format, H destination = -1) {
  for (const auto& image : input) if (!image) return {};
  if (width <= 0 || height <= 0) { recorder.err = "invalid merge operator extent"; return {}; }
  const char* shader = format == hal::Format::R32F ? "merge_scalar" : "merge_color";
  const auto pipeline = recorder.pl(shader, {{0, u.op[0]}}); if (!pipeline) return {};
  const H output = destination >= 0 ? destination : recorder.g.transient(format, width, height);
  u.shape[0] = width; u.shape[1] = height; u.shape[2] = input[0].width; u.shape[3] = input[0].height;
  u.window[0]=input[0].originX;u.window[1]=input[0].originY;
  u.window[2]=input[0].fullWidth?input[0].fullWidth:input[0].width;u.window[3]=input[0].fullHeight?input[0].fullHeight:input[0].height;
  int ox=input[0].originX,oy=input[0].originY,fw=u.window[2],fh=u.window[3];
  if(u.op[0]==0){ox/=2;fw=(fw+1)/2;}else if(u.op[0]==1){oy/=2;fh=(fh+1)/2;}
  else if(u.op[0]==2){ox*=2;fw*=2;}else if(u.op[0]==3){oy*=2;fh*=2;}
  if(u.op[0]<=3){u.op[1]=ox;u.op[2]=oy;}
  if(u.op[0]==4||u.op[0]==17||u.op[0]==18||u.op[0]==21||u.op[0]==23||u.op[0]==24){ox=u.op[1];oy=u.op[2];}
  if(u.op[0]==15){ox=oy=0;fw=width;fh=height;}
  recorder.g.dispatch(shader, pipeline, {GpuGraph::R(input[0].handle), GpuGraph::R(input[1].handle), GpuGraph::R(input[2].handle),
        GpuGraph::R(input[3].handle), GpuGraph::R(input[4].handle), GpuGraph::W(output), GpuGraph::R(recorder.g.externalBuf(recorder.taps))}, recorder.gx(width), recorder.gy(height), &u, sizeof u);
  return {output,width,height,format,ox,oy,fw,fh};
}
View unary(GpuRecorder& recorder, View source, int mode, int w, int h, hal::Format format) {
  Uniform u; u.op[0] = mode; return dispatch(recorder, {source,source,source,source,source}, u, w,h,format);
}
Result<void> pass(const Image& output, const std::array<Image, 5>& inputs, Uniform u, const Checkpoint& check) {
  if (check) check();
  if (!output || !output->context || !output->lifetime) return fail("merge output has no owner");
  for (const auto& input : inputs)
    if (!valid(input) || input->context != output->context || input->epoch != output->epoch)
      return fail("merge input has a foreign or stale device owner");
  return execute(output->context, output->epoch, [&](Core&, hal::CommandList&, GpuRecorder& recorder) -> Result<void> {
    std::array<View, 5> in; for (int i = 0; i < 5; ++i) in[i] = external(recorder, inputs[i]);
    auto result = dispatch(recorder, in, u, output->width, output->height, output->image.fmt, recorder.g.external(output->image));
    return result ? Result<void>{} : fail(recorder.err);
  }, {output}, check);
}
Result<Image> operation(const Image& source, int w, int h, bool scalarOutput, Uniform u,
                         const Checkpoint& check, const Image& b = {}) {
  if (!valid(source) || w <= 0 || h <= 0) return fail("invalid merge source or extent");
  auto output = allocateDeviceImage(source->context, w, h, scalarOutput ? hal::Format::R32F : hal::Format::RGBA32F,
                                    source->sceneReferred, source->transfers);
  if (!output) return std::unexpected(output.error());
  const auto other = b ? b : source;
  if (auto result = pass(*output, {source, other, source, source, source}, u, check); !result)
    return std::unexpected(result.error());
  return *output;
}
}

Counters counters() { return {totalSubmits.load(),totalWaits.load(),totalPasses.load(),totalParts.load(),
  totalRecordNs.load(),totalQueueNs.load(),totalWaitNs.load(),totalTurnWaitNs.load(),
  totalGraphRecordNs.load(),totalQueueSubmitNs.load(),totalPoolCreated.load(),totalDescriptorTrims.load()}; }
View external(GpuRecorder& recorder, const Image& image) {
  if (!valid(image) || &image->context->core().dev() != &recorder.dev) { recorder.err="foreign or stale merge source";return {}; }
  return {recorder.g.external(image->image),image->width,image->height,image->image.fmt,0,0,image->width,image->height};
}
View recordSourceWindow(GpuRecorder& recorder,const Image& source,Window region){
  if(!valid(source)||region.x<0||region.y<0||region.width<=0||region.height<=0||
     region.width>source->width-region.x||region.height>source->height-region.y){recorder.err="invalid resident source window";return {};}
  if(source->transfers){++source->transfers->recordedSourceWindows;source->transfers->recordedSourcePixels+=std::uint64_t(region.width)*region.height;}
  auto input=external(recorder,source);
  if(region.x==0&&region.y==0&&region.width==source->width&&region.height==source->height)return input;
  View target{recorder.g.transient(hal::Format::RGBA32F,region.width,region.height),region.width,region.height,hal::Format::RGBA32F};
  if(!recordCopyWindow(recorder,input,target,region,0,0))return {};
  target.originX=region.x;target.originY=region.y;target.fullWidth=source->width;target.fullHeight=source->height;
  return target;
}
View recordReducedL2(GpuRecorder& recorder,View source,Window output){
  Uniform u;u.op[0]=26;u.op[1]=output.x;u.op[2]=output.y;
  return dispatch(recorder,{source,source,source,source,source},u,output.width,output.height,hal::Format::RGBA32F);
}
View recordPyrDown(GpuRecorder& recorder, View source) {
  auto horizontal=unary(recorder,source,0,(source.width+1)/2,source.height,source.format);
  return unary(recorder,horizontal,1,horizontal.width,(source.height+1)/2,source.format);
}
View recordPyrUp(GpuRecorder& recorder, View source, int width, int height) {
  if(width>source.width*2||height>source.height*2||std::abs(width-source.width*2)!=(width&1)||std::abs(height-source.height*2)!=(height&1)){
    recorder.err="unsupported merge pyrUp extent (only 2N or 2N-1)";return {};
  }
  auto horizontal=unary(recorder,source,2,width,source.height,source.format);
  return unary(recorder,horizontal,3,width,height,source.format);
}
View recordBinary(GpuRecorder& recorder, Binary op, View a, View b, float floor) {
  if(a.width!=b.width||a.height!=b.height){recorder.err="merge arithmetic extent mismatch";return {};}
  Uniform u;u.op[0]=5+int(op);u.params[0]=floor;u.params[1]=scalar(b);
  return dispatch(recorder,{a,b,a,a,a},u,a.width,a.height,a.format);
}
View recordWarp(GpuRecorder& recorder, View source, Window output, const std::array<float,9>& inverse, Interpolation interpolation){
  Uniform u;u.op[0]=4;u.op[1]=output.x;u.op[2]=output.y;u.op[3]=int(interpolation);
  for(int row=0;row<3;++row)std::copy_n(inverse.data()+row*3,3,u.matrix[row]);
  return dispatch(recorder,{source,source,source,source,source},u,output.width,output.height,source.format);
}
Result<AffineGrid> affineGrid(int width,int height,const std::array<float,6>& inverse){
  if(width<=0||height<=0||width>32767||height>32767)return fail("invalid affine coordinate extent");
  for(float v:inverse)if(!std::isfinite(v))return fail("non-finite affine mapping");
  for(int row=0;row<2;++row)if((std::abs(double(inverse[row*3]))*(width-1)+std::abs(double(inverse[row*3+1]))*(height-1)+std::abs(double(inverse[row*3+2])))*1024.>double(INT32_MAX-32))
    return fail("affine coordinate table overflows fixed-point range");
  AffineGrid grid;grid.width=width;grid.height=height;grid.coordinates.resize(std::size_t(width+height)*2);
  auto rounded=[](double v)->std::int32_t{return std::int32_t(std::nearbyint(v));};
  for(int x=0;x<width;++x){grid.coordinates[2*x]=rounded(double(inverse[0])*x*1024.);grid.coordinates[2*x+1]=rounded(double(inverse[3])*x*1024.);}
  for(int y=0;y<height;++y){grid.coordinates[2*width+2*y]=rounded((double(inverse[1])*y+inverse[2])*1024.)+16;
    grid.coordinates[2*width+2*y+1]=rounded((double(inverse[4])*y+inverse[5])*1024.)+16;}
  return grid;
}
Result<AreaGrid> areaGrid(int sourceWidth,int sourceHeight,int width,int height,double scaleX,double scaleY){
  if(sourceWidth<=0||sourceHeight<=0||width<=0||height<=0||!std::isfinite(scaleX)||!std::isfinite(scaleY)||scaleX<1||scaleY<1)
    return fail("invalid INTER_AREA grid");
  AreaGrid grid;grid.width=width;grid.height=height;grid.sourceWidth=sourceWidth;grid.sourceHeight=sourceHeight;grid.scaleX=scaleX;grid.scaleY=scaleY;
  grid.taps.resize(std::size_t(width+height)*2);
  auto build=[&](int source,int destination,double scale,int metadataBase){
    for(int d=0;d<destination;++d){
      const double a=d*scale,b=(d+1)*scale,den=std::min(scale,source-a);
      const int metadata=metadataBase+2*d;grid.taps[metadata]=int(grid.taps.size());int count=0;
      if(den<=0){grid.taps[metadata+1]=0;continue;}
      // Preserve the CPU INTER_AREA table's normalized footprint and small
      // boundary contribution policy; supplied fx/fy survives size rounding.
      int first=std::min(int(std::ceil(a)),source-1),last=std::min(int(std::floor(b)),source-1);first=std::min(first,last);
      auto add=[&](int coordinate,double weight){float value=float(weight);std::int32_t bits;std::memcpy(&bits,&value,sizeof bits);grid.taps.push_back(coordinate);grid.taps.push_back(bits);++count;};
      if(first-a>1e-3)add(first-1,(first-a)/den);
      for(int i=first;i<last;++i)add(i,1./den);
      if(b-last>1e-3)add(last,std::min(std::min(b-last,1.),den)/den);
      grid.taps[metadata+1]=count;
    }
  };
  build(sourceWidth,width,scaleX,0);build(sourceHeight,height,scaleY,width*2);return grid;
}
bool prepareArea(Core& core,hal::CommandList& command,GpuRecorder& recorder,const AreaGrid& grid){
  auto& taps=core.slot(command.slot()).taps;const auto bytes=grid.taps.size()*sizeof(std::int32_t);
  if(bytes>taps.bytes){recorder.err="INTER_AREA table exceeds existing frame-slot capacity";return false;}
  std::memcpy(taps.mapped,grid.taps.data(),bytes);recorder.dev.flush(taps,0,bytes);recorder.taps=taps;return true;
}
View recordArea(GpuRecorder& recorder,View source,Window output,const AreaGrid& grid){
  Uniform u;u.op[0]=23;u.op[1]=output.x;u.op[2]=source.originY;u.params[2]=float(grid.width);u.params[3]=float(grid.height);
  auto horizontal=dispatch(recorder,{source,source,source,source,source},u,output.width,source.height,source.format);
  horizontal.fullWidth=grid.width;horizontal.fullHeight=grid.sourceHeight;horizontal.originY=source.originY;
  u.op[0]=24;u.op[1]=output.x;u.op[2]=output.y;
  auto vertical=dispatch(recorder,{horizontal,horizontal,horizontal,horizontal,horizontal},u,output.width,output.height,source.format);
  vertical.fullWidth=grid.width;vertical.fullHeight=grid.height;return vertical;
}
bool prepareAffine(Core& core,hal::CommandList& command,GpuRecorder& recorder,const AffineGrid& grid){
  auto& taps=core.slot(command.slot()).taps;const auto bytes=grid.coordinates.size()*sizeof(std::int32_t);
  if(bytes>taps.bytes){recorder.err="affine coordinate table exceeds existing frame-slot capacity";return false;}
  std::memcpy(taps.mapped,grid.coordinates.data(),bytes);recorder.dev.flush(taps,0,bytes);recorder.taps=taps;return true;
}
Result<std::uint64_t> affineValidCount(const AffineGrid& grid){
  if(grid.width<=0||grid.height<=0||grid.coordinates.size()!=std::size_t(grid.width+grid.height)*2)return fail("invalid affine coordinate metadata");
  struct Interval{int left,right;};std::vector<Interval> rows(grid.height);
  auto lower=[&](const auto& predicate){int a=0,b=grid.width;while(a<b){const int mid=a+(b-a)/2;if(predicate(mid))b=mid;else a=mid+1;}return a;};
  for(int y=0;y<grid.height;++y){
    int left=0,right=grid.width-1;
    for(int coordinate=0;coordinate<2;++coordinate){
      const auto row=grid.coordinates[2*grid.width+2*y+coordinate];
      auto fixed=[&](int x){return (std::int64_t(grid.coordinates[2*x+coordinate])+row)>>5;};
      const std::int64_t maximum=std::int64_t((coordinate==0?grid.width:grid.height)-1)*32;
      const bool ascending=fixed(0)<=fixed(grid.width-1);
      const int first=ascending?lower([&](int x){return fixed(x)>=0;}):lower([&](int x){return fixed(x)<=maximum;});
      const int last=(ascending?lower([&](int x){return fixed(x)>maximum;}):lower([&](int x){return fixed(x)<0;}))-1;
      left=std::max(left,first);right=std::min(right,last);
    }
    // Float bilinear coverage with 1/32 taps is either 1 or <=31/32 at an
    // image edge. Thus >.999 is exactly this integer-coordinate containment.
    // Erosion's outside-canvas default is +infinity, so borders are ignored.
    if(left<=right){if(left>0)++left;if(right<grid.width-1)--right;}
    rows[y]={left,right};
  }
  std::uint64_t count=0;
  for(int y=0;y<grid.height;++y){int left=rows[y].left,right=rows[y].right;
    for(int j=std::max(0,y-1);j<=std::min(grid.height-1,y+1);++j){left=std::max(left,rows[j].left);right=std::min(right,rows[j].right);}
    if(left<=right)count+=std::uint64_t(right-left+1);
  }
  return count;
}
View recordWarpAffine(GpuRecorder& recorder,View source,Window output,const AffineGrid& grid){
  if(output.x<0||output.y<0||output.width<=0||output.height<=0||output.x>grid.width-output.width||output.y>grid.height-output.height){recorder.err="invalid affine output window";return {};}
  Uniform u;u.op[0]=4;u.op[1]=output.x;u.op[2]=output.y;u.op[3]=2;u.params[2]=float(grid.width);
  return dispatch(recorder,{source,source,source,source,source},u,output.width,output.height,source.format);
}
View recordValidMask(GpuRecorder& recorder,Window output,const AffineGrid& grid){
  View dummy{recorder.g.external(recorder.dev.dummyImage(hal::Format::RGBA32F)),1,1,hal::Format::RGBA32F};
  Uniform u;u.op[0]=21;u.op[1]=output.x;u.op[2]=output.y;u.params[2]=float(grid.width);u.params[3]=float(grid.height);
  auto mask=dispatch(recorder,{dummy,dummy,dummy,dummy,dummy},u,output.width,output.height,hal::Format::R32F);
  mask.originX=output.x;mask.originY=output.y;mask.fullWidth=grid.width;mask.fullHeight=grid.height;return mask;
}
View recordFillInvalid(GpuRecorder& recorder,View warped,View base,View validMask){
  if(warped.width!=base.width||warped.height!=base.height||validMask.width!=base.width||validMask.height!=base.height){recorder.err="invalid base-fill extent";return {};}
  Uniform u;u.op[0]=22;return dispatch(recorder,{warped,base,validMask,warped,warped},u,warped.width,warped.height,warped.format);
}
View recordWarp(GpuRecorder& recorder,View source,Window output,const std::array<double,9>& inverse,Interpolation interpolation){
  Uniform u;u.op[0]=4;u.op[1]=output.x;u.op[2]=output.y;u.op[3]=interpolation==Interpolation::Linear?3:4;
  for(int i=0;i<9;++i){
    if(!std::isfinite(inverse[std::size_t(i)])||std::abs(inverse[std::size_t(i)])>double(std::numeric_limits<float>::max())){
      recorder.err="unsupported non-finite or extreme perspective transform";return {};
    }
    const float high=float(inverse[std::size_t(i)]);
    u.matrix[i/3][i%3]=high;u.lowMatrix[i/3][i%3]=float(inverse[std::size_t(i)]-double(high));
  }
  const int fullWidth=source.fullWidth?source.fullWidth:source.width;
  const int fullHeight=source.fullHeight?source.fullHeight:source.height;
  u.matrix[0][3]=float(std::min(1024/std::min(16,std::max(1,fullHeight)),fullWidth));
  return dispatch(recorder,{source,source,source,source,source},u,output.width,output.height,source.format);
}
View recordLogLuma(GpuRecorder& recorder, View source){return unary(recorder,source,9,source.width,source.height,hal::Format::R32F);}
View recordFocusEnergy(GpuRecorder& recorder, View source){return unary(recorder,source,10,source.width,source.height,hal::Format::R32F);}
View recordPowerWeight(GpuRecorder& recorder, View source, bool base){
  Uniform u;u.op[0]=11;u.params[0]=base?1e-30f:0;return dispatch(recorder,{source,source,source,source,source},u,source.width,source.height,hal::Format::R32F);
}
View recordConstant(GpuRecorder& recorder, int width, int height, bool scalarOutput, float value,H destination){
  View dummy{recorder.g.external(recorder.dev.dummyImage(hal::Format::RGBA32F)),1,1,hal::Format::RGBA32F};
  Uniform u;u.op[0]=13;u.params[0]=value;return dispatch(recorder,{dummy,dummy,dummy,dummy,dummy},u,width,height,scalarOutput?hal::Format::R32F:hal::Format::RGBA32F,destination);
}
bool prepareGaussian(Core& core, hal::CommandList& command, GpuRecorder& recorder, double sigma, int radius){
  if(sigma<=0||radius<1||radius>64){recorder.err="invalid merge Gaussian kernel";return false;}
  std::vector<double> coefficients(radius+1);double total=0;
  for(int i=0;i<=radius;++i){const double v=std::exp(-.5*i*i/(sigma*sigma));coefficients[i]=v;total+=i?v*2:v;}
  std::vector<float> kernel(radius+1);
  for(int i=0;i<=radius;++i)kernel[i]=float(coefficients[i]/total);
  auto& slot=core.slot(command.slot());std::memcpy(slot.weights.mapped,kernel.data(),kernel.size()*sizeof(float));
  recorder.dev.flush(slot.weights,0,kernel.size()*sizeof(float));recorder.weights=slot.weights;return true;
}
View recordGaussian(GpuRecorder& recorder, View source, int radius){
  if(!source||radius<1||radius>64||!recorder.weights){recorder.err="merge Gaussian requires prepared group kernel";return {};}
  const std::array<int,4> radii{radius,radius,radius,radius};const int kind=scalar(source)?3:2;
  H horizontal=recorder.sep(kind,source.handle,source.width,source.height,0,1,radii,source.format,1);
  if(horizontal<0)return {};
  H vertical=recorder.sep(kind,horizontal,source.width,source.height,1,1,radii,source.format,1);
  return {vertical,source.width,source.height,source.format,source.originX,source.originY,source.fullWidth,source.fullHeight};
}
bool recordAccumulate(GpuRecorder& recorder,View sum,View source,View weight,View validMask,View expanded){
  if(!sum||!source||!weight||!validMask)return false;
  Uniform u;u.op[0]=12;u.params[0]=bool(expanded);
  return bool(dispatch(recorder,{expanded?expanded:source,source,weight,validMask,sum},u,sum.width,sum.height,sum.format,sum.handle));
}
bool recordAccumulateWindow(GpuRecorder& recorder,View sum,View source,View weight,View validMask,View expanded,Window core,int destinationX,int destinationY){
  if(!sum||!source||!weight||!validMask||core.x<0||core.y<0||core.width<=0||core.height<=0||core.x>source.width-core.width||core.y>source.height-core.height||
      destinationX<0||destinationY<0||destinationX>sum.width-core.width||destinationY>sum.height-core.height){recorder.err="invalid accumulation core window";return false;}
  Uniform u;u.op[0]=12;u.params[0]=bool(expanded);u.place[0]=destinationX;u.place[1]=destinationY;u.place[2]=core.x;u.place[3]=core.y;
  return bool(dispatch(recorder,{expanded?expanded:source,source,weight,validMask,sum},u,core.width,core.height,sum.format,sum.handle));
}
bool recordAccumulatePyramidWindow(GpuRecorder& recorder,View sum,View source,View weight,View validMask,View coarse,Window core,int destinationX,int destinationY){
  if(!coarse)return recordAccumulateWindow(recorder,sum,source,weight,validMask,{},core,destinationX,destinationY);
  if(!sum||!source||!weight||!validMask||core.x<0||core.y<0||core.width<=0||core.height<=0||core.x>source.width-core.width||core.y>source.height-core.height||
      destinationX<0||destinationY<0||destinationX>sum.width-core.width||destinationY>sum.height-core.height||
      coarse.width!=(source.width+1)/2||coarse.height!=(source.height+1)/2){recorder.err="invalid fused accumulation window or pyramid extent";return false;}
  Uniform u;u.op[0]=25;u.op[1]=source.originX;u.op[2]=source.originY;
  u.place[0]=destinationX;u.place[1]=destinationY;u.place[2]=core.x;u.place[3]=core.y;
  return bool(dispatch(recorder,{coarse,source,weight,validMask,sum},u,core.width,core.height,sum.format,sum.handle));
}
bool recordCopyWindow(GpuRecorder& recorder,View source,View destination,Window core,int destinationX,int destinationY){
  if(!source||!destination||core.x<0||core.y<0||core.width<=0||core.height<=0||core.x>source.width-core.width||core.y>source.height-core.height||
      destinationX<0||destinationY<0||destinationX>destination.width-core.width||destinationY>destination.height-core.height){recorder.err="invalid merge copy window";return false;}
  Uniform u;u.op[0]=19;u.place[0]=destinationX;u.place[1]=destinationY;u.place[2]=core.x;u.place[3]=core.y;
  return bool(dispatch(recorder,{source,source,source,source,source},u,core.width,core.height,destination.format,destination.handle));
}
View recordReconstructUpAdd(GpuRecorder& recorder,View fine,View coarse){
  Uniform u;u.op[0]=20;u.place[0]=fine.originX;u.place[1]=fine.originY;return dispatch(recorder,{coarse,fine,fine,fine,fine},u,fine.width,fine.height,fine.format,fine.handle);
}
View recordBox(GpuRecorder& recorder,View source,Window output,int fullWidth,int fullHeight){
  if(!source||fullWidth<=0||fullHeight<=0){recorder.err="invalid box reduction extent";return {};}
  const auto outputFormat = source.format == hal::Format::R32F ? hal::Format::R32F : hal::Format::RGBA32F;
  Uniform u;u.op[0]=17;u.op[1]=output.x;u.op[2]=source.originY;u.params[0]=float(fullWidth);u.params[1]=float(fullHeight);
  auto horizontal=dispatch(recorder,{source,source,source,source,source},u,output.width,source.height,outputFormat);
  horizontal.fullWidth=fullWidth;horizontal.fullHeight=source.fullHeight;horizontal.originY=source.originY;
  u.op[0]=18;u.op[1]=output.x;u.op[2]=output.y;
  auto vertical=dispatch(recorder,{horizontal,horizontal,horizontal,horizontal,horizontal},u,output.width,output.height,outputFormat);
  vertical.fullWidth=fullWidth;vertical.fullHeight=fullHeight;return vertical;
}
View recordNormalizePacked(GpuRecorder& recorder,View source,H destination){Uniform u;u.op[0]=16;return dispatch(recorder,{source,source,source,source,source},u,source.width,source.height,hal::Format::RGBA32F,destination); }
View recordStatistics(GpuRecorder& recorder,View source,int component){
  Uniform u;u.op[0]=15;u.params[0]=component<0?(scalar(source)?1:3):1;u.params[1]=std::max(0,component);
  return dispatch(recorder,{source,source,source,source,source},u,(source.width+15)/16,(source.height+15)/16,hal::Format::RGBA32F);
}
Result<void> execute(const std::shared_ptr<Context>& context,std::uint64_t epoch,
  const std::function<Result<void>(Core&,hal::CommandList&,GpuRecorder&)>& record,const std::vector<Image>& published,const Checkpoint& check){
  if(check)check();if(!context)return fail("merge group has no context");
  const auto turnStart=Clock::now();
  DeviceTurn turn(context->gate(),DeviceGate::Prio::Background,"merge graph group");
  totalTurnWaitNs+=elapsedNs(turnStart);
  if(context->epoch()!=epoch)return fail("merge device generation changed");
  for(const auto& image:published)if(!image||image->context!=context||image->epoch!=epoch||!image->lifetime)return fail("invalid merge publication owner");
  auto& core=context->core();auto& dev=core.dev();core.collect();auto command=dev.begin();if(!command)return fail(dev.lastError());
  const auto poolBefore=core.pool().created(),trimsBefore=dev.descriptorTrimCount();
  GpuGraph graph(dev,core.pool());std::string error;GpuRecorder recorder(dev,graph,error);recorder.taps=core.slot(command->slot()).taps;
  const auto recordStart=Clock::now();auto recorded=record(core,*command,recorder);totalRecordNs+=elapsedNs(recordStart);if(!recorded)return recorded;
  totalPasses+=graph.passCount();hal::FenceH fence;const auto queueStart=Clock::now();auto status=runGraph(dev,graph,*command,&fence,error);totalQueueNs+=elapsedNs(queueStart);
  totalGraphRecordNs+=std::uint64_t(lastRunGraphSplit().recordMs*1e6);totalQueueSubmitNs+=std::uint64_t(lastRunGraphSplit().queueMs*1e6);
  totalPoolCreated+=core.pool().created()-poolBefore;totalDescriptorTrims+=dev.descriptorTrimCount()-trimsBefore;
  if(status==hal::Status::Ok){++totalSubmits;totalParts+=std::max(1,dev.stats(fence).parts);++totalWaits;const auto waitStart=Clock::now();status=dev.wait(fence,waitNs);totalWaitNs+=elapsedNs(waitStart);}
  if(status!=hal::Status::Ok)return fail(error.empty()?dev.lastError():error);
  core.submitted(fence);core.collect();for(const auto& image:published)image->completed->store(true,std::memory_order_release);
  // Same free-working-image budget as Executor::trimPool, between groups only.
  if(core.pool().freeBytes()>dev.poolBudget())core.pool().trim(dev.poolBudget());
  command.reset();turn.release();if(check)check();return {};
}

Result<Image> upload(const std::shared_ptr<Context>& context, const ImageF& source, bool scene,
                     std::shared_ptr<SourceTransfers> transfers, const Checkpoint& check) {
  if (source.width <= 0 || source.height <= 0 || source.data.size() != std::size_t(source.width) * source.height * 3)
    return fail("invalid merge RGB storage");
  if (check) check();
  auto output = allocateDeviceImage(context, source.width, source.height, hal::Format::RGBA32F, scene, std::move(transfers));
  if (!output) return std::unexpected(output.error());
  DeviceTurn turn(context->gate(), DeviceGate::Prio::Background, "merge FP32 upload");
  if ((*output)->epoch != context->epoch()) return fail("merge device generation changed");
  std::string error;
  auto between = [&] { turn.release(); if (check) check(); turn.acquire(); return (*output)->epoch == context->epoch(); };
  if (!context->core().uploadRgbF32(source.data.data(), std::size_t(source.width) * 3, source.width, source.height,
                                  (*output)->image, 0, 0, error, between)) return fail(error);
  (*output)->completed->store(true, std::memory_order_release);
  if ((*output)->transfers) { ++(*output)->transfers->sourceUploads; (*output)->transfers->sourceUploadBytes += source.data.size() * sizeof(float); }
  turn.release(); if (check) check(); return *output;
}

Result<void> uploadDeviceFloats(const Image& target,std::span<const float> pixels,const Checkpoint& check){
  if(check)check();
  if(!target||!target->context||!target->lifetime||!target->completed||target->width<=0||target->height<=0||
      (target->image.fmt!=hal::Format::R32F&&target->image.fmt!=hal::Format::RGBA32F))
    return fail("invalid float upload target");
  const std::uint64_t components=target->image.fmt==hal::Format::R32F?1:4;
  const std::uint64_t values=std::uint64_t(target->width)*target->height*components;
  if(values!=pixels.size()||target->image.w<std::uint32_t(target->width)||target->image.h<std::uint32_t(target->height))
    return fail("float upload storage/extent mismatch");
  if(target->lifetime.use_count()!=1||(target->completed->load()&&target.use_count()!=1))
    return fail("float upload target remains borrowed");
  DeviceTurn turn(target->context->gate(),DeviceGate::Prio::Background,"bounded float producer upload");
  if(target->epoch!=target->context->epoch())return fail("float upload generation changed");
  auto& core=target->context->core();auto& dev=core.dev();core.collect();target->completed->store(false,std::memory_order_release);
  hal::BufferH buffer;const std::uint64_t bytes=values*sizeof(float);
  auto status=dev.createBuffer({bytes,hal::MemKind::Upload,false},&buffer);
  if(status!=hal::Status::Ok)return fail(dev.lastError());
  struct Retire{Core& core;hal::BufferH buffer;~Retire(){core.retire(buffer);}}retire{core,buffer};
  std::memcpy(buffer.mapped,pixels.data(),std::size_t(bytes));dev.flush(buffer,0,bytes);
  auto command=dev.begin();if(!command)return fail(dev.lastError());
  command->copyBufferToImage(buffer,target->image,target->width,target->height,1,0);
  hal::FenceH fence;status=dev.submit(*command,&fence);
  if(status==hal::Status::Ok)status=dev.wait(fence,waitNs);
  if(status!=hal::Status::Ok)return fail(dev.lastError());
  core.submitted(fence);core.collect();target->completed->store(true,std::memory_order_release);
  command.reset();turn.release();if(check)check();return {};
}

Result<std::vector<float>> download(const Image& source, bool includeAlpha, Readback reason) {
  if (!valid(source)) return fail("invalid merge readback source");
  const auto turnStart=Clock::now();
  DeviceTurn turn(source->context->gate(), DeviceGate::Prio::Background, "explicit merge CPU boundary");
  totalTurnWaitNs+=elapsedNs(turnStart);
  if (source->epoch != source->context->epoch()) return fail("merge device generation changed");
  auto& core = source->context->core(); auto& dev = core.dev();
  const auto bytes = std::uint64_t(source->width) * source->height * hal::bytesPerTexel(source->image.fmt);
  hal::BufferH buffer;
  if (dev.createBuffer({bytes, hal::MemKind::Readback, false}, &buffer) != hal::Status::Ok) return fail(dev.lastError());
  struct Retire { Core& owner; hal::BufferH image; ~Retire() { owner.retire(image); } } retire{core, buffer};
  auto command = dev.begin(); if (!command) return fail(dev.lastError());
  command->copyImageToBuffer(source->image,buffer,{0,0,std::uint32_t(source->width),std::uint32_t(source->height)},0);
  const auto queueStart=Clock::now();hal::FenceH fence; auto status = dev.submit(*command, &fence);totalQueueNs+=elapsedNs(queueStart);
  if (status == hal::Status::Ok) {++totalSubmits;++totalWaits;totalParts+=std::max(1,dev.stats(fence).parts);
    const auto waitStart=Clock::now();status = dev.wait(fence, waitNs);totalWaitNs+=elapsedNs(waitStart);}
  if (status != hal::Status::Ok) return fail(dev.lastError());
  core.submitted(fence); core.collect(); dev.invalidate(buffer, 0, bytes);
  command.reset(); turn.release();
  const int channels = scalar(source) ? 1 : includeAlpha ? 4 : 3;
  std::vector<float> output(std::size_t(source->width) * source->height * channels);
  const auto* pixels = static_cast<const float*>(buffer.mapped);
  if (channels == 1 || channels == 4) std::copy_n(pixels, output.size(), output.begin());
  else for (std::size_t i = 0; i < output.size() / 3; ++i) std::copy_n(pixels + i * 4, 3, output.data() + i * 3);
  if (source->transfers) {
    if(reason==Readback::Source){++source->transfers->sourceReadbacks;source->transfers->sourceReadbackBytes+=bytes;}
    else if(reason==Readback::Guide){++source->transfers->guideReadbacks;source->transfers->guideReadbackBytes+=bytes;}
    else if(reason==Readback::Scalars){++source->transfers->scalarReadbacks;source->transfers->scalarReadbackBytes+=bytes;}
  }
  return output;
}

Result<Image> pyrDown(const Image& source, const Checkpoint& check) {
  if (!valid(source)) return fail("invalid merge pyramid source");
  Uniform u; u.op[0] = 0;
  auto horizontal = operation(source, (source->width + 1) / 2, source->height, scalar(source), u, check);
  if (!horizontal) return std::unexpected(horizontal.error());
  u.op[0] = 1; return operation(*horizontal, (*horizontal)->width, (source->height + 1) / 2, scalar(source), u, check);
}
Result<Image> pyrUp(const Image& source, int w, int h, const Checkpoint& check) {
  if (!valid(source) || w > source->width * 2 || h > source->height * 2 ||
      std::abs(w - source->width * 2) != (w & 1) || std::abs(h - source->height * 2) != (h & 1))
    return fail("invalid merge pyramid expansion extent");
  Uniform u; u.op[0] = 2;
  auto horizontal = operation(source, w, source->height, scalar(source), u, check);
  if (!horizontal) return std::unexpected(horizontal.error());
  u.op[0] = 3; return operation(*horizontal, w, h, scalar(source), u, check);
}
Result<Image> binary(Binary op, const Image& a, const Image& b, float floor, const Checkpoint& check) {
  if (!valid(a) || !valid(b) || a->width != b->width || a->height != b->height) return fail("merge arithmetic extent mismatch");
  if (op == Binary::Divide) {
    const auto denominator = statistics(b, check);
    if (!denominator) return std::unexpected(denominator.error());
    if (denominator->nonfinite || (floor <= 0 && denominator->minimum <= 0))
      return fail("merge normalization has a non-positive or non-finite denominator");
  }
  Uniform u; u.op[0] = 5 + int(op); u.params[0] = floor; u.params[1] = scalar(b);
  return operation(a, a->width, a->height, scalar(a), u, check, b);
}
Result<Image> warp(const Image& source, Window output, const std::array<float, 9>& inverse, Interpolation interpolation, const Checkpoint& check) {
  Uniform u; u.op[0] = 4; u.op[1] = output.x; u.op[2] = output.y; u.op[3] = int(interpolation);
  for (int row = 0; row < 3; ++row) std::copy_n(inverse.data() + row * 3, 3, u.matrix[row]);
  return operation(source, output.width, output.height, scalar(source), u, check);
}
Result<Image> logLuma(const Image& source, const Checkpoint& check) {
  Uniform u; u.op[0] = 9; return operation(source, source->width, source->height, true, u, check);
}
Result<Image> logLumaCompensatedProbe(const Image& source,const Checkpoint& check){
  Uniform u;u.op[0]=27;return operation(source,source->width,source->height,true,u,check);
}
Result<Image> logLumaComponentsProbe(const Image& source,bool productProbe,const Checkpoint& check){
  Uniform u;u.op[0]=productProbe?29:28;return operation(source,source->width,source->height,false,u,check);
}

Result<Image> focusEnergy(const Image& luma, const Checkpoint& check) {
  Uniform u; u.op[0] = 10; return operation(luma, luma->width, luma->height, true, u, check);
}
Result<Image> powerWeight(const Image& energy, bool base, const Checkpoint& check) {
  Uniform u; u.op[0] = 11; u.params[0] = base ? 1e-30f : 0;
  return operation(energy, energy->width, energy->height, true, u, check);
}
Result<void> Accumulator::add(const Image& source, const Image& weight, const Image& validMask,
                               const Image& expanded, const Checkpoint& check) {
  const auto& sum = image_;
  if (!valid(sum) || !valid(source) || !valid(weight) || !valid(validMask) ||
      sum->width != source->width || sum->height != source->height || weight->width != sum->width || weight->height != sum->height ||
      validMask->width != sum->width || validMask->height != sum->height ||
      (expanded && (expanded->width != sum->width || expanded->height != sum->height))) return fail("merge accumulation extent mismatch");
  Uniform u; u.op[0] = 12; u.params[0] = bool(expanded);
  return pass(sum, {expanded ? expanded : source, source, weight, validMask, sum}, u, check);
}
Result<void> Accumulator::addWeight(const Image& weight, const Image& validMask, const Checkpoint& check) {
  const auto& sum = image_;
  if (!valid(sum) || !valid(weight) || !valid(validMask) || !scalar(sum) || !scalar(weight) || !scalar(validMask) ||
      weight->width != sum->width || weight->height != sum->height || validMask->width != sum->width || validMask->height != sum->height)
    return fail("merge weight accumulation extent mismatch");
  Uniform u; u.op[0] = 14; return pass(sum, {sum, weight, validMask, sum, sum}, u, check);
}
Result<Image> constant(const std::shared_ptr<Context>& context, int w, int h, bool scalarOutput, float value, std::shared_ptr<SourceTransfers> transfers,bool scene) {
  auto output = allocateDeviceImage(context,w,h,scalarOutput?hal::Format::R32F:hal::Format::RGBA32F,scene,std::move(transfers));
  if (!output) return std::unexpected(output.error());
  auto result = execute(context, (*output)->epoch, [&](Core&, hal::CommandList&, GpuRecorder& recorder) -> Result<void> {
    const auto image = recordConstant(recorder,w,h,scalarOutput,value,recorder.g.external((*output)->image));
    if (!image) return fail(recorder.err);
    return {};
  }, {*output});
  if (!result) return std::unexpected(result.error()); return *output;
}
Result<Accumulator> Accumulator::create(const std::shared_ptr<Context>& context, int width, int height, bool scalarOutput,
                                       std::shared_ptr<SourceTransfers> transfers,bool scene) {
  auto image = constant(context,width,height,scalarOutput,0,std::move(transfers),scene);
  if (!image) return std::unexpected(image.error());
  return Accumulator(std::move(*image));
}
View Accumulator::recordView(GpuRecorder& recorder) const{return external(recorder,image_);}
Result<Image> Accumulator::finishNormalized(const Image& coarse,const Checkpoint& check){
  if(!valid(image_)||scalar(image_))return fail("normalization requires an unpublished packed color accumulator");
  auto den=statistics(image_,check,3);if(!den)return std::unexpected(den.error());
  if(den->nonfinite||!(den->minimum>0))return fail("Focus weights are not finite and positive");
  auto result=execute(image_->context,image_->epoch,[&](Core&,hal::CommandList&,GpuRecorder& recorder)->Result<void>{
    auto fine=external(recorder,image_);View finished;
    if(coarse){if(!valid(coarse)||coarse->context!=image_->context)return fail("invalid coarse reconstruction source");
      finished=recordReconstructUpAdd(recorder,fine,external(recorder,coarse));}
    else {Uniform u;u.op[0]=16;finished=dispatch(recorder,{fine,fine,fine,fine,fine},u,fine.width,fine.height,fine.format,fine.handle);}
    return finished?Result<void>{}:fail(recorder.err);
  },{},check);
  if(!result)return std::unexpected(result.error());return finish();
}

Result<Image> gaussian(const Image& source, double sigma, int radius, const Checkpoint& check) {
  if (!valid(source) || sigma <= 0 || radius < 1 || radius > 64) return fail("invalid merge Gaussian kernel");
  auto output = allocateDeviceImage(source->context, source->width, source->height, source->image.fmt, source->sceneReferred, source->transfers);
  if (!output) return std::unexpected(output.error());
  auto result = execute(source->context, source->epoch, [&](Core& core, hal::CommandList& command, GpuRecorder& recorder) -> Result<void> {
    if (!prepareGaussian(core, command, recorder, sigma, radius)) return fail(recorder.err);
    const auto image = recordGaussian(recorder, external(recorder, source), radius);
    if (!image) return fail(recorder.err);
    recorder.g.copyImage(image.handle, recorder.g.external((*output)->image), source->width, source->height); return {};
  }, {*output}, check);
  if (!result) return std::unexpected(result.error()); return *output;
}

Result<Statistics> statistics(const Image& source, const Checkpoint& check, int component) {
  if (!valid(source)) return fail("invalid merge statistics source");
  Uniform u; u.op[0] = 15; u.params[0] = component<0?(scalar(source)?1:3):1;u.params[1]=std::max(0,component);
  if(component>3)return fail("invalid reduction component");
  auto partials = operation(source, (source->width + 15) / 16, (source->height + 15) / 16, false, u, check);
  if (!partials) return std::unexpected(partials.error());
  auto data = download(*partials,true,Readback::Scalars); if (!data) return std::unexpected(data.error());
  Statistics result; result.minimum = INFINITY; result.maximum = -INFINITY;
  for (std::size_t i = 0; i < data->size(); i += 4) {
    result.minimum = std::min(result.minimum, (*data)[i]); result.maximum = std::max(result.maximum, (*data)[i + 1]);
    result.sum += (*data)[i + 2]; result.finite += std::uint64_t((*data)[i + 3]);
  }
  result.nonfinite = std::uint64_t(source->width) * source->height * (component<0?(scalar(source)?1:3):1) - result.finite;
  return result;
}
}  // namespace dapple::engine::gpu::merge
