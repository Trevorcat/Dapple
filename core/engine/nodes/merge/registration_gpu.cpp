#include "registration_gpu.h"
#include "engine/exec/gpu_executor.h"
#include <algorithm>
#include <cmath>
#ifdef DAPPLE_HAVE_OPENCV
#include <opencv2/core.hpp>
#endif

namespace dapple::engine::gpu::merge {
namespace {
struct Uniform { std::int32_t shape[4]{},op[4]{};float params[4]{},residual[4]{}; };
View record(GpuRecorder& r,View a,View b,int mode,int w,int h,
            double meanI=0,double meanT=0,float lambda=0,H destination=-1,View means={}) {
  if(!a||!b)return {};
  Uniform u;u.shape[0]=w;u.shape[1]=h;u.shape[2]=a.width;u.shape[3]=a.height;
  u.params[0]=float(meanI);u.params[1]=float(meanT);u.params[2]=lambda;
  u.residual[0]=float(meanI-double(u.params[0]));u.residual[1]=float(meanT-double(u.params[1]));
  auto pl=r.pl("registration_ecc",{{0,mode}});if(!pl)return {};
  H out=destination>=0?destination:r.g.transient(hal::Format::RGBA32F,w,h);
  r.g.dispatch("registration_ecc",pl,{GpuGraph::R(a.handle),GpuGraph::R(b.handle),
    GpuGraph::R(means?means.handle:a.handle),GpuGraph::R(b.handle),GpuGraph::W(out),GpuGraph::R(r.g.externalBuf(r.taps))},
    r.gx(w),r.gy(h),&u,sizeof u);
  return {out,w,h,hal::Format::RGBA32F};
}
Result<Image> allocate(const Image& source,int w,int h) {
  return allocateDeviceImage(source->context,w,h,hal::Format::RGBA32F,false,source->transfers);
}
Result<Image> prepare(const Image& source,bool gradient,const Checkpoint& check) {
  auto out=allocate(source,source->width,source->height);if(!out)return std::unexpected(out.error());
  auto result=execute(source->context,source->epoch,[&](Core&,hal::CommandList&,GpuRecorder& r)->Result<void>{
    View a=external(r,source);
    a=record(r,a,a,0,a.width,a.height);a=record(r,a,a,1,a.width,a.height);
    if(gradient)a=record(r,a,a,2,a.width,a.height);
    if(!a)return fail(r.err);
    r.g.copyImage(a.handle,r.g.external((*out)->image),source->width,source->height);return {};
  },{*out},check);
  if(!result)return std::unexpected(result.error());return *out;
}
// Each graph recursively reduces all pixel partials before the only readback:
// Mean/count reduction directly feeds centered moments in the same graph.
Result<std::vector<double>> reduce(const Image& a,const Image& b,int mode,int metrics,
    double meanI,double meanT,float lambda,const Checkpoint& check,const AffineGrid* grid=nullptr,
    const Image& warped={},const Image& output={}) {
  Result<Image> out=output?Result<Image>{output}:allocate(a,metrics,1);if(!out)return std::unexpected(out.error());
  auto result=execute(a->context,a->epoch,[&](Core& core,hal::CommandList& cmd,GpuRecorder& r)->Result<void>{
    View source=external(r,a),base=external(r,b);
    if(grid) {
      if(!prepareAffine(core,cmd,r,*grid))return fail(r.err);
      source=record(r,source,source,3,grid->width,grid->height,0,0,0,r.g.external(warped->image));
    }
    View means;
    if(grid) {
      means=record(r,source,base,4,3,(source.width*source.height+255)/256);
      while(means&&means.height>1)means=record(r,means,means,6,3,(means.height+255)/256);
      means=record(r,means,means,8,3,1);
      if(!means)return fail(r.err);
    }
    auto partial=record(r,source,base,mode,metrics,(source.width*source.height+255)/256,meanI,meanT,lambda,-1,means);
    while(partial&&partial.height>1)partial=record(r,partial,partial,6,metrics,(partial.height+255)/256);
    if(!partial)return fail(r.err);
    r.g.copyImage(partial.handle,r.g.external((*out)->image),metrics,1);return {};
  },warped?std::vector<Image>{*out,warped}:std::vector<Image>{*out},check);
  if(!result)return std::unexpected(result.error());
  auto data=download(*out,true,Readback::Scalars);if(!data)return std::unexpected(data.error());
  std::vector<double> values(metrics);
  for(int k=0;k<metrics;++k)values[k]=double((*data)[k*4])+double((*data)[k*4+1]);
  return values;
}
}
Result<double> affineECC(const Image& templ,const Image& input,std::array<float,6>& warp,
                         int iterations,double epsilon,const Checkpoint& check) {
#ifndef DAPPLE_HAVE_OPENCV
  return fail("affine ECC requires the existing OpenCV small-matrix solver");
#else
  if(!templ||!input||templ->context!=input->context||templ->epoch!=input->epoch||
     templ->width!=input->width||templ->height!=input->height||
     templ->image.fmt!=hal::Format::R32F||input->image.fmt!=hal::Format::R32F||iterations<0)
    return fail("invalid affine ECC scalar guides");
  for(float v:warp)if(!std::isfinite(v))return fail("non-finite affine ECC initialization");
  auto a=prepare(templ,false,check);if(!a)return std::unexpected(a.error());
  auto b=prepare(input,true,check);if(!b)return std::unexpected(b.error());
  auto warped=allocate(input,templ->width,templ->height);if(!warped)return std::unexpected(warped.error());
  // Reuse the two bounded result leases for the entire level; no per-iteration
  // source allocation/retirement. Graph transients remain in Core's pool.
  auto dotsOutput=allocate(input,39,1);if(!dotsOutput)return std::unexpected(dotsOutput.error());
  auto errorsOutput=allocate(input,6,1);if(!errorsOutput)return std::unexpected(errorsOutput.error());
  double rho=-1,lastRho=-epsilon;
  // Same six FP32 parameters and cv::Mat inverse/GEMM as pinned ecc.cpp. The
  // host does no per-pixel warp, Jacobian, covariance, Hessian or projection.
  for(int iteration=1;iteration<=iterations&&std::abs(rho-lastRho)>=epsilon;++iteration) {
    if(check)check();
    auto grid=affineGrid(templ->width,templ->height,warp);if(!grid)return std::unexpected(grid.error());
    // Warp -> mask means -> centered norms/Jacobian products is one graph.
    // CPU first observes it at the actual score / 6x6 solve boundary.
    auto dots=reduce(*b,*a,5,39,0,0,0,check,&*grid,*warped,*dotsOutput);
    if(!dots)return std::unexpected(dots.error());
    const double meanI=(*dots)[36],meanT=(*dots)[37],n=(*dots)[38];
    const double sdI=std::sqrt(std::max(0.,n?(*dots)[34]/n:0));
    const double sdT=std::sqrt(std::max(0.,n?(*dots)[35]/n:0));
    const double imgNorm=std::sqrt(n*sdI*sdI),tmpNorm=std::sqrt(n*sdT*sdT);
    cv::Mat hessian(6,6,CV_32F),imageProjection(6,1,CV_32F),templateProjection(6,1,CV_32F);
    int k=1;
    for(int row=0;row<6;++row)for(int col=row;col<6;++col) {
      hessian.at<float>(row,col)=hessian.at<float>(col,row)=float((*dots)[k++]);
    }
    for(int row=0;row<6;++row) {
      imageProjection.at<float>(row)=float((*dots)[22+row]);
      templateProjection.at<float>(row)=float((*dots)[28+row]);
    }
    cv::Mat hessianInv=hessian.inv();
    const double correlation=(*dots)[0];lastRho=rho;rho=correlation/(imgNorm*tmpNorm);
    if(std::isnan(rho))return fail("NaN encountered.");
    cv::Mat imageProjectionHessian=hessianInv*imageProjection;
    const double lambdaN=imgNorm*imgNorm-imageProjection.dot(imageProjectionHessian);
    const double lambdaD=correlation-templateProjection.dot(imageProjectionHessian);
    if(lambdaD<=0)return fail("The algorithm stopped before its convergence. The correlation is going to be minimized. Images may be uncorrelated or non-overlapped");
    const double lambda=lambdaN/lambdaD;
    auto errors=reduce(*warped,*a,7,6,meanI,meanT,float(lambda),check,nullptr,{},*errorsOutput);
    if(!errors)return std::unexpected(errors.error());
    cv::Mat errorProjection(6,1,CV_32F);
    for(int row=0;row<6;++row)errorProjection.at<float>(row)=float((*errors)[row]);
    cv::Mat delta=hessianInv*errorProjection;
    warp[0]+=delta.at<float>(0);warp[3]+=delta.at<float>(1);
    warp[1]+=delta.at<float>(2);warp[4]+=delta.at<float>(3);
    warp[2]+=delta.at<float>(4);warp[5]+=delta.at<float>(5);
  }
  return rho;
#endif
}
namespace {
Result<Image> resizeGuide(const Image& source,int w,int h,double scaleX,double scaleY,const Checkpoint& check) {
  if(w==source->width&&h==source->height)return source;
  auto grid=areaGrid(source->width,source->height,w,h,scaleX,scaleY);
  if(!grid)return std::unexpected(grid.error());
  auto out=allocateDeviceImage(source->context,w,h,hal::Format::R32F,false,source->transfers);
  if(!out)return std::unexpected(out.error());
  auto result=execute(source->context,source->epoch,[&](Core& core,hal::CommandList& cmd,GpuRecorder& r)->Result<void>{
    if(!prepareArea(core,cmd,r,*grid))return fail(r.err);
    auto v=recordArea(r,external(r,source),{0,0,w,h},*grid);
    if(!v)return fail(r.err);
    r.g.copyImage(v.handle,r.g.external((*out)->image),w,h);return {};
  },{*out},check);
  if(!result)return std::unexpected(result.error());return *out;
}
}
Result<double> affineECCPyramid(const Image& templ,const Image& input,std::array<float,6>& warp,const Checkpoint& check) {
  if(!templ||!input)return fail("missing affine ECC guides");
  double previousScale=1,score=0;
  for(double scale:{.25,.5,1.}) {
    if(std::min(templ->width,templ->height)*scale<24)continue;
    const int w=int(std::nearbyint(templ->width*scale)),h=int(std::nearbyint(templ->height*scale));
    auto a=resizeGuide(templ,w,h,1/scale,1/scale,check);if(!a)return std::unexpected(a.error());
    // Explicit fx/fy for template, dsize-derived scale for input (odd extents).
    auto b=resizeGuide(input,w,h,double(input->width)/w,double(input->height)/h,check);
    if(!b)return std::unexpected(b.error());
    warp[2]*=float(scale/previousScale);warp[5]*=float(scale/previousScale);
    auto result=affineECC(*a,*b,warp,100,1e-6,check);if(!result)return std::unexpected(result.error());
    score=*result;previousScale=scale;
  }
  if(previousScale!=1) { warp[2]/=float(previousScale);warp[5]/=float(previousScale); }
  return score;
}
} // namespace dapple::engine::gpu::merge



