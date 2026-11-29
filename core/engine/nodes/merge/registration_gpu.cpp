#include "registration_gpu.h"
#include "engine/exec/gpu_executor.h"
#include <algorithm>
#include <cmath>
#ifdef DAPPLE_HAVE_OPENCV
#include <opencv2/core.hpp>
#endif

namespace dapple::engine::gpu::merge {
namespace {
struct Uniform { std::int32_t shape[4]{},op[4]{};float params[4]{},residual[4]{},matrix[3][4]{}; };
View record(GpuRecorder& r,View a,View b,int mode,int w,int h,
            double meanI=0,double meanT=0,double lambda=0,H destination=-1,View means={},int parameters=6,const std::array<float,9>* warp=nullptr,View mask={},bool masked=false,View jacobian={}) {
  if(!a||!b)return {};
  Uniform u;u.shape[0]=w;u.shape[1]=h;u.shape[2]=a.width;u.shape[3]=a.height;
  u.op[1]=parameters;u.op[2]=bool(mask);
  u.op[3]=bool(jacobian);
  if(warp)for(int row=0;row<3;++row)std::copy_n(warp->data()+3*row,3,u.matrix[row]);
  // Same per-row block decomposition as OpenCV warpPerspective's 32x32 tile.
  u.matrix[0][3]=float(std::min(1024/std::min(16,std::max(1,h)),w));
  u.params[0]=float(meanI);u.params[1]=float(meanT);u.params[2]=lambda;
  u.residual[0]=float(meanI-double(u.params[0]));u.residual[1]=float(meanT-double(u.params[1]));
  u.residual[2]=float(lambda-double(u.params[2]));
  auto pl=r.pl("registration_ecc",{{0,mode},{1,parameters},{2,int(bool(mask)||masked)}});if(!pl)return {};
  H out=destination>=0?destination:r.g.transient(hal::Format::RGBA32F,w,h);
  r.g.dispatch("registration_ecc",pl,{GpuGraph::R(a.handle),GpuGraph::R(b.handle),
    GpuGraph::R(means?means.handle:a.handle),GpuGraph::R(jacobian?jacobian.handle:mask?mask.handle:b.handle),GpuGraph::W(out),GpuGraph::R(r.g.externalBuf(r.taps))},
    r.gx(w),r.gy(h),&u,sizeof u);
  return {out,w,h,hal::Format::RGBA32F};
}
Result<Image> allocate(const Image& source,int w,int h) {
  return allocateDeviceImage(source->context,w,h,hal::Format::RGBA32F,false,source->transfers);
}
Result<Image> prepare(const Image& source,bool gradient,const Checkpoint& check,const Image& inputMask={}) {
  auto out=allocate(source,source->width,source->height);if(!out)return std::unexpected(out.error());
  auto result=execute(source->context,source->epoch,[&](Core&,hal::CommandList&,GpuRecorder& r)->Result<void>{
    View a=external(r,source);
    a=record(r,a,a,0,a.width,a.height);a=record(r,a,a,1,a.width,a.height);
    if(gradient) {
      View mask;
      if(inputMask) {
        mask=external(r,inputMask);mask=record(r,mask,mask,9,mask.width,mask.height);
        mask=record(r,mask,mask,0,mask.width,mask.height);mask=record(r,mask,mask,1,mask.width,mask.height);
        mask=record(r,mask,mask,10,mask.width,mask.height);
        if(!mask)return fail(r.err);
      }
      a=record(r,a,a,2,a.width,a.height,0,0,0,-1,{},6,nullptr,mask);
    }
    if(!a)return fail(r.err);
    r.g.copyImage(a.handle,r.g.external((*out)->image),source->width,source->height);return {};
  },{*out},check);
  if(!result)return std::unexpected(result.error());return *out;
}
// Each graph recursively reduces all pixel partials before the only readback:
// Mean/count reduction directly feeds centered moments in the same graph.
Result<std::vector<double>> reduce(const Image& a,const Image& b,int mode,int metrics,
    double meanI,double meanT,double lambda,const Checkpoint& check,const AffineGrid* grid=nullptr,
    const Image& warped={},const Image& output={},int parameters=6,const std::array<float,9>* warp=nullptr,bool masked=false,const Image& jacobian={}) {
  Result<Image> out=output?Result<Image>{output}:allocate(a,metrics,1);if(!out)return std::unexpected(out.error());
  auto result=execute(a->context,a->epoch,[&](Core& core,hal::CommandList& cmd,GpuRecorder& r)->Result<void>{
    View source=external(r,a),base=external(r,b);
    if(warped) {
      if(grid&&!prepareAffine(core,cmd,r,*grid))return fail(r.err);
      source=record(r,source,source,3,warped->width,warped->height,0,0,0,r.g.external(warped->image),{},parameters,warp,{},masked);
    }
    View resolvedJacobian;
    if(jacobian) {
      resolvedJacobian=warped?record(r,source,source,17,jacobian->width,jacobian->height,0,0,0,
          r.g.external(jacobian->image),{},parameters,warp):external(r,jacobian);
      if(!resolvedJacobian)return fail(r.err);
    }
    View means;
    if(warped) {
      means=record(r,source,base,4,3,(source.width*source.height+255)/256);
      while(means&&means.height>1)means=record(r,means,means,6,3,(means.height+255)/256);
      means=record(r,means,means,8,3,1);
      if(!means)return fail(r.err);
    }
    auto partial=record(r,source,base,mode,metrics,(source.width*source.height+255)/256,
                        meanI,meanT,lambda,-1,means,parameters,warp,{},false,resolvedJacobian);
    while(partial&&partial.height>1)partial=record(r,partial,partial,6,metrics,(partial.height+255)/256);
    if(!partial)return fail(r.err);
    r.g.copyImage(partial.handle,r.g.external((*out)->image),metrics,1);return {};
  },warped?std::vector<Image>{*out,warped,jacobian}:std::vector<Image>{*out},check);
  if(!result)return std::unexpected(result.error());
  auto data=download(*out,true,Readback::Scalars);if(!data)return std::unexpected(data.error());
  std::vector<double> values(metrics);
  for(int k=0;k<metrics;++k)values[k]=double((*data)[k*4])+double((*data)[k*4+1]);
  return values;
}
}
Result<double> transformECC(const Image& templ,const Image& input,const Image& inputMask,
    std::array<float,9>& warp,EccMotion motion,int iterations,double epsilon,const Checkpoint& check) {
#ifndef DAPPLE_HAVE_OPENCV
  return fail("ECC requires the existing OpenCV small-matrix solver");
#else
  if(!templ||!input||templ->context!=input->context||templ->epoch!=input->epoch||
     templ->width!=input->width||templ->height!=input->height||
     templ->image.fmt!=hal::Format::R32F||input->image.fmt!=hal::Format::R32F||iterations<0)
    return fail("invalid ECC scalar guides");
  if(inputMask&&(inputMask->context!=input->context||inputMask->epoch!=input->epoch||
      inputMask->width!=input->width||inputMask->height!=input->height||inputMask->image.fmt!=hal::Format::R32F))
    return fail("invalid ECC input mask");
  if(motion!=EccMotion::Affine&&motion!=EccMotion::Homography)return fail("unsupported ECC motion");
  for(float v:warp)if(!std::isfinite(v))return fail("non-finite ECC initialization");
  const int parameters=motion==EccMotion::Homography?8:6;
  const int projection=1+parameters*(parameters+1)/2;
  const int norm=projection+parameters*2,means=norm+2,metrics=means+5;
  auto a=prepare(templ,false,check);if(!a)return std::unexpected(a.error());
  auto b=prepare(input,true,check,inputMask);if(!b)return std::unexpected(b.error());
  auto warped=allocate(input,templ->width,templ->height);if(!warped)return std::unexpected(warped.error());
  // Only these private bounded leases are mutable; no SourceStore is published.
  auto dotsOutput=allocate(input,metrics,1);if(!dotsOutput)return std::unexpected(dotsOutput.error());
  auto errorsOutput=allocate(input,parameters,1);if(!errorsOutput)return std::unexpected(errorsOutput.error());
  auto jacobian=allocate(input,input->width*2,input->height);if(!jacobian)return std::unexpected(jacobian.error());
  double rho=-1,lastRho=-epsilon;
  for(int iteration=1;iteration<=iterations&&std::abs(rho-lastRho)>=epsilon;++iteration) {
    if(check)check();
    AffineGrid grid;
    if(parameters==6) {
      std::array<float,6> affine;std::copy_n(warp.begin(),6,affine.begin());
      auto generated=affineGrid(templ->width,templ->height,affine);if(!generated)return std::unexpected(generated.error());
      grid=std::move(*generated);
    }
    // Warp, nearest mask, means, centered moments and all projections stay in
    // one graph up to the actual score / 6x6 or 8x8 solve boundary.
    auto dots=reduce(*b,*a,5,metrics,0,0,0,check,parameters==6?&grid:nullptr,*warped,*dotsOutput,parameters,&warp,bool(inputMask),*jacobian);
    if(!dots)return std::unexpected(dots.error());
    const double n=(*dots)[means+2];
    const double scale=n?1./n:0.;
    const double meanI=(*dots)[means+3]*scale,meanT=(*dots)[means+4]*scale;
    const double sdI=std::sqrt(std::max(0.,(*dots)[norm]*scale-meanI*meanI));
    const double sdT=std::sqrt(std::max(0.,(*dots)[norm+1]*scale-meanT*meanT));
    const double imgNorm=std::sqrt(n*sdI*sdI),tmpNorm=std::sqrt(n*sdT*sdT);
    cv::Mat hessian(parameters,parameters,CV_32F),imageProjection(parameters,1,CV_32F),templateProjection(parameters,1,CV_32F);
    int k=1;
    for(int row=0;row<parameters;++row)for(int col=row;col<parameters;++col)
      hessian.at<float>(row,col)=hessian.at<float>(col,row)=float((*dots)[k++]);
    for(int row=0;row<parameters;++row) {
      imageProjection.at<float>(row)=float((*dots)[projection+row]);
      templateProjection.at<float>(row)=float((*dots)[projection+parameters+row]);
    }
    cv::Mat hessianInv=hessian.inv();
    const double correlation=(*dots)[0];lastRho=rho;rho=correlation/(imgNorm*tmpNorm);
    if(std::isnan(rho))return fail("NaN encountered.");
    cv::Mat imageProjectionHessian=hessianInv*imageProjection;
    const double lambdaN=imgNorm*imgNorm-imageProjection.dot(imageProjectionHessian);
    const double lambdaD=correlation-templateProjection.dot(imageProjectionHessian);
    if(lambdaD<=0)return fail("The algorithm stopped before its convergence. The correlation is going to be minimized. Images may be uncorrelated or non-overlapped");
    const double lambda=lambdaN/lambdaD;
    // Keep the original per-pixel FP32 error rounding before J^T error.
    auto errors=reduce(*warped,*a,7,parameters,meanI,meanT,lambda,check,nullptr,{},*errorsOutput,parameters,&warp,false,*jacobian);
    if(!errors)return std::unexpected(errors.error());
    cv::Mat errorProjection(parameters,1,CV_32F);
    for(int row=0;row<parameters;++row)errorProjection.at<float>(row)=float((*errors)[row]);
    cv::Mat delta=hessianInv*errorProjection;
    if(parameters==6) {
      warp[0]+=delta.at<float>(0);warp[3]+=delta.at<float>(1);
      warp[1]+=delta.at<float>(2);warp[4]+=delta.at<float>(3);
      warp[2]+=delta.at<float>(4);warp[5]+=delta.at<float>(5);
    } else {
      // ecc.cpp's column-major eight-parameter update; h22 stays unchanged.
      for(int j=0;j<8;++j)warp[(j%3)*3+j/3]+=delta.at<float>(j);
    }
  }
  return rho;
#endif
}
Result<double> affineECC(const Image& templ,const Image& input,std::array<float,6>& warp,
                         int iterations,double epsilon,const Checkpoint& check) {
  std::array<float,9> matrix{warp[0],warp[1],warp[2],warp[3],warp[4],warp[5],0,0,1};
  auto result=transformECC(templ,input,{},matrix,EccMotion::Affine,iterations,epsilon,check);
  std::copy_n(matrix.begin(),6,warp.begin());return result;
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



