#include "engine/nodes/merge/merge_gpu.h"
#include "engine/exec/gpu_executor.h"
#include "engine/exec/gpu_runtime.h"
#include <opencv2/imgproc.hpp>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <stdexcept>

namespace {
using namespace dapple;
namespace eg = engine::gpu;
namespace mg = eg::merge;
int checks = 0, failures = 0;
void check(bool ok, const char* message) { ++checks; if (!ok) { ++failures; std::fprintf(stderr, "FAIL %s\n", message); } }
template<class T> T require(Result<T> result, const char* message) {
  check(bool(result), message);
  if (!result) throw std::runtime_error(std::string(message) + ": " + result.error().message);
  return std::move(*result);
}
void close(const mg::Image& image, const cv::Mat& reference, double absolute, double relative, const char* label) {
  auto actual = require(mg::download(image), "explicit primitive oracle readback");
  check(reference.cols == image->width && reference.rows == image->height && actual.size() == reference.total() * reference.channels(), "operator/reference extent and channels");
  double maximum = 0, maxRelative = 0, interiorMaximum = 0, worstActual = 0, worstReference = 0; int worstX = 0, worstY = 0, worstChannel = 0; bool within = true;
  for (int y = 0; y < reference.rows; ++y) {
    const float* row = reference.ptr<float>(y);
    for (int x = 0; x < reference.cols * reference.channels(); ++x) {
      const double a = actual[std::size_t(y) * reference.cols * reference.channels() + x], b = row[x];
      const double error = std::abs(a - b);
      if (error > maximum) { maximum = error; worstX = x / reference.channels(); worstY = y; worstChannel = x % reference.channels(); worstActual = a; worstReference = b; }
      if (y > 2 && y + 3 < reference.rows && x / reference.channels() > 2 && x / reference.channels() + 3 < reference.cols) interiorMaximum = std::max(interiorMaximum, error);
      maxRelative = std::max(maxRelative, error / std::max(1e-30, std::abs(b)));
      within &= std::isfinite(a) && error <= absolute + relative * std::abs(b);
    }
  }
  std::printf("OP %s %dx%d maxAbs=%.12g maxRelative=%.12g worst=(%d,%d,%d) actual=%.12g reference=%.12g interiorMax=%.12g\n",
              label, image->width, image->height, maximum, maxRelative, worstX, worstY, worstChannel, worstActual, worstReference, interiorMaximum);
  check(within, label);
}
cv::Mat asMat(const ImageF& image) { return cv::Mat(image.height, image.width, CV_32FC3, const_cast<float*>(image.data.data())); }
ImageF fixture(int w, int h) {
  ImageF image(w, h);
  for (int y = 0; y < h; ++y) for (int x = 0; x < w; ++x) {
    float* p = image.row(y) + 3 * x;
    p[0] = -.4f + .009f * ((x * 17 + y * 11) % 181);
    p[1] = .03f + .021f * ((x * 7 + y * 23) % 117);
    p[2] = -.05f + .017f * ((x * 29 + y * 3) % 133);
  }
  return image;
}
void pyramids(const std::shared_ptr<eg::Context>& context) {
  for (const auto size : {cv::Size(1,1), cv::Size(1,9), cv::Size(9,1), cv::Size(31,24), cv::Size(32,25), cv::Size(129,97)}) {
    const auto host = fixture(size.width, size.height);
    auto source = require(mg::upload(context, host, true), "FP32 RGB upload");
    close(source, asMat(host), 0, 0, "upload preserves every negative/headroom RGB float bit");
    auto stats = require(mg::statistics(source), "bounded GPU reduction");
    check(stats.nonfinite == 0 && stats.finite == host.data.size(), "bounded reduction finite counts");
    check(stats.minimum < 0 && (host.data.size() == 3 || stats.maximum > 1), "bounded reduction observes signed RGB and highlight headroom");
    std::vector<mg::Image> bands; std::vector<cv::Mat> references;
    auto current = source; cv::Mat cpu = asMat(host).clone();
    for (int level = 0; level < 3; ++level) {
      auto down = require(mg::pyrDown(current), "pyrDown"); cv::Mat cpuDown; cv::pyrDown(cpu, cpuDown);
      close(down, cpuDown, 3e-6, 2e-6, "pyrDown reflect101 level");
      auto up = require(mg::pyrUp(down, current->width, current->height), "pyrUp exact odd/even target");
      cv::Mat cpuUp; cv::pyrUp(cpuDown, cpuUp, cpu.size());
      close(up, cpuUp, 3e-6, 2e-6, "pyrUp doubled-lattice reflect101 level");
      bands.push_back(require(mg::binary(mg::Binary::Subtract, current, up), "Laplacian subtraction"));
      references.push_back(cpu - cpuUp); close(bands.back(), references.back(), 5e-6, 2e-6, "Laplacian band");
      current = down; cpu = cpuDown;
    }
    for (int level = int(bands.size()) - 1; level >= 0; --level) {
      auto expanded = require(mg::pyrUp(current, bands[level]->width, bands[level]->height), "reconstruction expansion");
      current = require(mg::binary(mg::Binary::Add, expanded, bands[level]), "Laplacian reconstruction");
    }
    close(current, asMat(host), 1e-5, 3e-6, "full Laplacian reconstruction");
    auto blurred = require(mg::gaussian(source, 2, 8), "shared reflect101 Gaussian");
    cv::Mat blur; cv::GaussianBlur(asMat(host), blur, cv::Size(17,17), 2, 2, cv::BORDER_REFLECT_101);
    close(blurred, blur, 4e-6, 2e-6, "existing sepconv explicit reflect101 color math");
  }
}
void focus(const std::shared_ptr<eg::Context>& context) {
  auto host = fixture(65, 49); auto source = require(mg::upload(context, host, true), "focus upload");
  cv::Mat gray(host.height, host.width, CV_32F);
  for (int y = 0; y < host.height; ++y) for (int x = 0; x < host.width; ++x) {
    const float* p = host.row(y) + x * 3;
    gray.at<float>(y,x) = float(std::log1p(std::max(0., .2880402 * p[0] + .7118741 * p[1] + .0000857 * p[2])));
  }
  auto luma = require(mg::logLuma(source), "ProPhoto log luma"); close(luma, gray, 3e-7, 1e-6, "focus CPU log-luma reference");
  cv::Mat lap, dx, dy, gradient, energy;
  cv::Laplacian(gray, lap, CV_32F, 3); cv::Sobel(gray, dx, CV_32F, 1,0,3); cv::Sobel(gray,dy,CV_32F,0,1,3);
  cv::magnitude(dx,dy,gradient); energy = cv::abs(lap) + gradient * .25f;
  auto raw = require(mg::focusEnergy(luma), "focus Laplacian/Sobel energy"); close(raw, energy, 8e-6, 3e-6, "focus derivative reflect101 math");
  auto smooth = require(mg::gaussian(raw,2,8), "focus sigma2 energy smoothing");
  cv::GaussianBlur(energy,energy,cv::Size(),2.); close(smooth,energy,8e-6,3e-6,"focus energy smoothing original kernel");
  cv::Mat weight(energy.size(),CV_32F);
  for (int y=0;y<energy.rows;++y) for(int x=0;x<energy.cols;++x){double e=std::max(0.f,energy.at<float>(y,x));weight.at<float>(y,x)=float(e*e*e*e);}
  auto w = require(mg::powerWeight(smooth,false), "focus fourth-power weight"); close(w,weight,2e-5,2e-5,"focus weight CPU reference");
  auto valid = require(mg::constant(context,host.width,host.height,true,1),"valid mask");
  auto sum = require(mg::Accumulator::create(context,host.width,host.height,false),"color accumulator");
  auto denominator = require(mg::Accumulator::create(context,host.width,host.height,true),"weight accumulator");
  auto down = require(mg::pyrDown(source),"accumulation down"); auto expanded=require(mg::pyrUp(down,host.width,host.height),"accumulation expanded");
  cv::Mat cpuDown,cpuExpanded,cpuLap;cv::pyrDown(asMat(host),cpuDown);cv::pyrUp(cpuDown,cpuExpanded,asMat(host).size());cpuLap=asMat(host)-cpuExpanded;
  auto accumulated=sum.add(source,w,valid,expanded);check(bool(accumulated),"in-place fused weighted-Laplacian accumulation");
  auto accumulatedWeight=denominator.addWeight(w,valid);check(bool(accumulatedWeight),"in-place weight accumulation");
  auto numerator = sum.finish(), den = denominator.finish();
  check(!sum.add(source,w,valid,expanded),"published accumulator cannot be mutated under stable source identity");
  auto normalized=require(mg::binary(mg::Binary::Divide,numerator,den),"weight normalization");
  close(normalized,cpuLap,2e-5,2e-5,"weighted normalized Laplacian retains signed colors");
  struct Cancelled{};bool exact=false;
  try{(void)mg::pyrDown(source,[]{throw Cancelled{};});}catch(const Cancelled&){exact=true;}
  check(exact,"caller cancellation preserves private non-std exception type");
  auto zero=require(mg::constant(context,host.width,host.height,true,0),"zero denominator fixture");
  check(!mg::binary(mg::Binary::Divide,source,zero),"non-positive denominator is an explicit failure");
  auto nan=require(mg::constant(context,host.width,host.height,true,NAN),"NaN denominator fixture");
  check(!mg::binary(mg::Binary::Divide,source,nan,1e-30f),"denominator floor cannot hide non-finite input");
  check(!mg::pyrUp(w,w->width*2+1,w->height*2),"unsupported pyrUp plus-one extent explicitly rejected");
}
void geometry(const std::shared_ptr<eg::Context>& context) {
  auto host=fixture(57,43);auto source=require(mg::upload(context,host,true),"warp upload");
  const std::array<float,9> matrix{1,0,.25f,0,1,-.375f,0,0,1};
  for(auto interpolation:{mg::Interpolation::Linear,mg::Interpolation::Lanczos4}){
    auto result=require(mg::warp(source,{3,5,37,29},matrix,interpolation),"off-origin inverse warp");
    cv::Mat inverse(3,3,CV_32F,const_cast<float*>(matrix.data()));inverse=inverse.clone();
    inverse.at<float>(0,2)+=3;inverse.at<float>(1,2)+=5;
    cv::Mat reference;cv::warpPerspective(asMat(host),reference,inverse,cv::Size(37,29),
      (interpolation==mg::Interpolation::Linear?cv::INTER_LINEAR:cv::INTER_LANCZOS4)|cv::WARP_INVERSE_MAP,cv::BORDER_CONSTANT);
    close(result,reference,interpolation==mg::Interpolation::Linear?2e-6:8e-6,3e-6,"OpenCV inverse warp original interpolation");
  }
  const std::array<float,6> affine{1.0137f,.0271f,-3.1429f,-.0183f,.9921f,2.7183f};
  const auto grid=require(mg::affineGrid(host.width,host.height,affine),"original affine fixed-point metadata");
  for(const mg::Window output:{mg::Window{0,0,host.width,host.height},mg::Window{3,5,37,29}}){
    auto result=require(eg::allocateDeviceImage(context,output.width,output.height,hal::Format::RGBA32F,true),"affine oracle output");
    auto executed=mg::execute(context,source->epoch,[&](eg::Core& core,hal::CommandList& command,eg::GpuRecorder& recorder)->Result<void>{
      if(!mg::prepareAffine(core,command,recorder,grid))return fail(recorder.err);
      auto warped=mg::recordWarpAffine(recorder,mg::external(recorder,source),output,grid);
      if(!warped)return fail(recorder.err);
      recorder.g.copyImage(warped.handle,recorder.g.external(result->image),output.width,output.height);return {};
    },{result});
    check(bool(executed),"original warpAffine coordinate convention recorded");
    cv::Mat inverse(2,3,CV_32F,const_cast<float*>(affine.data())),whole;
    cv::warpAffine(asMat(host),whole,inverse,cv::Size(host.width,host.height),cv::INTER_LINEAR|cv::WARP_INVERSE_MAP,cv::BORDER_CONSTANT);
    close(result,whole(cv::Rect(output.x,output.y,output.width,output.height)),2e-6,3e-6,
          "warpAffine non-1/32 scale/shear/rotation preserves CPU fixed-point coordinates and borders");
  }
}
void grouped(const std::shared_ptr<eg::Context>& context) {
  auto host=fixture(65,49);auto source=require(mg::upload(context,host,true),"group source FP32 upload");
  auto result=require(eg::allocateDeviceImage(context,host.width,host.height,hal::Format::RGBA32F,true),"group final unpublished lease");
  check(!result->completed->load(),"group output is not published before submit");
  const auto before=mg::counters();
  auto executed=mg::execute(context,source->epoch,[&](eg::Core& core,hal::CommandList& command,eg::GpuRecorder& recorder)->Result<void>{
    if(!mg::prepareGaussian(core,command,recorder,2.,8))return fail(recorder.err);
    auto current=mg::external(recorder,source);
    const auto luma=mg::recordLogLuma(recorder,current);
    const auto energy=mg::recordGaussian(recorder,mg::recordFocusEnergy(recorder,luma),8);
    const auto weight=mg::recordPowerWeight(recorder,energy,true);
    const auto valid=mg::recordConstant(recorder,host.width,host.height,true,1);
    const auto sum=mg::recordConstant(recorder,host.width,host.height,false,0);
    if(!mg::recordAccumulate(recorder,sum,current,weight,valid))return fail(recorder.err);
    const auto normalized=mg::recordNormalizePacked(recorder,sum);
    auto down=mg::recordPyrDown(recorder,normalized);
    auto up=mg::recordPyrUp(recorder,down,host.width,host.height);
    auto lap=mg::recordBinary(recorder,mg::Binary::Subtract,normalized,up);
    auto rebuilt=mg::recordBinary(recorder,mg::Binary::Add,up,lap);
    if(!rebuilt)return fail(recorder.err);
    recorder.g.copyImage(rebuilt.handle,recorder.g.external(result->image),host.width,host.height);return {};
  },{result});
  check(bool(executed),"whole focus weight/accumulate/pyramid group on existing graph");
  if(!executed)std::fprintf(stderr,"GROUP %s\n",executed.error().message.c_str());
  const auto after=mg::counters();
  std::printf("GROUP submits=%llu waits=%llu passes=%llu parts=%llu\n",static_cast<unsigned long long>(after.submits-before.submits),
    static_cast<unsigned long long>(after.waits-before.waits),static_cast<unsigned long long>(after.passes-before.passes),static_cast<unsigned long long>(after.parts-before.parts));
  check(after.waits-before.waits==1&&after.submits-before.submits==1&&after.passes-before.passes>10,
        "batched dependent operators use one submission/wait rather than one CPU fence per operator");
  check(result->completed->load(),"group publication follows final successful fence");
  check(after.parts-before.parts==1,"small graph stays below the backend's default bounded-work split threshold");
  if(executed)close(result,asMat(host),1e-5,3e-6,"packed RGB/denominator group preserves signed FP32 reconstruction");
}
void windowPyramids(const std::shared_ptr<eg::Context>& context){
  const auto host=fixture(257,193);auto source=require(mg::upload(context,host,true),"window pyramid source");
  eg::DeviceSourceStore store(source,{});auto lease=require(store.deviceWindow(100,36,120,120),"aligned expanded source window");
  std::vector<mg::Image> outputs;
  for(int level=0;level<=2;++level)outputs.push_back(require(eg::allocateDeviceImage(context,64>>level,64>>level,hal::Format::R32F,true),"window weight oracle destination"));
  auto execute=mg::execute(context,source->epoch,[&](eg::Core& core,hal::CommandList& command,eg::GpuRecorder& recorder)->Result<void>{
    if(!mg::prepareGaussian(core,command,recorder,2.,8))return fail(recorder.err);
    auto input=mg::external(recorder,lease);input.originX=100;input.originY=36;input.fullWidth=257;input.fullHeight=193;
    auto weight=mg::recordPowerWeight(recorder,mg::recordGaussian(recorder,mg::recordFocusEnergy(recorder,mg::recordLogLuma(recorder,input)),8),true);
    for(int level=0;level<=2;++level){
      mg::View destination{recorder.g.external(outputs[level]->image),64>>level,64>>level,hal::Format::R32F};
      if(!mg::recordCopyWindow(recorder,weight,destination,{28>>level,28>>level,64>>level,64>>level},0,0))return fail(recorder.err);
      if(level<2)weight=mg::recordPyrDown(recorder,weight);
    }
    return {};
  },outputs);
  check(bool(execute),"global-phase window weight pyramid group");
  cv::Mat gray(host.height,host.width,CV_32F);
  for(int y=0;y<host.height;++y)for(int x=0;x<host.width;++x){const auto* p=host.row(y)+3*x;gray.at<float>(y,x)=float(std::log1p(std::max(0.,.2880402*p[0]+.7118741*p[1]+.0000857*p[2])));}
  cv::Mat lap,dx,dy,gradient,weight;cv::Laplacian(gray,lap,CV_32F,3);cv::Sobel(gray,dx,CV_32F,1,0,3);cv::Sobel(gray,dy,CV_32F,0,1,3);cv::magnitude(dx,dy,gradient);
  weight=cv::abs(lap)+gradient*.25f;cv::GaussianBlur(weight,weight,cv::Size(),2.);
  for(int y=0;y<weight.rows;++y)for(int x=0;x<weight.cols;++x){double e=std::max(0.f,weight.at<float>(y,x));weight.at<float>(y,x)=std::max(1e-30f,float(e*e*e*e));}
  for(int level=0;level<=2;++level){if(execute)close(outputs[level],weight(cv::Rect(128>>level,64>>level,64>>level,64>>level)),2e-5,2e-5,"halo-cropped pyramid matches whole-frame phase and original math");
    if(level<2){cv::Mat next;cv::pyrDown(weight,next);weight=next;}}
}
void fusedReconstruction(const std::shared_ptr<eg::Context>& context){
  auto host=fixture(65,49);auto source=require(mg::upload(context,host,true),"fused reconstruction source");
  std::vector<mg::Accumulator> sums;std::vector<mg::Image> colors{source};
  for(int i=0;i<3;++i)colors.push_back(require(mg::pyrDown(colors.back()),"fused reference color pyramid"));
  for(std::size_t i=0;i<colors.size();++i){
    auto sum=require(mg::Accumulator::create(context,colors[i]->width,colors[i]->height,false),"private packed pyramid accumulator");
    auto mask=require(mg::constant(context,colors[i]->width,colors[i]->height,true,1),"unit pyramid weight/validity");mg::Image expanded;
    if(i+1<colors.size())expanded=require(mg::pyrUp(colors[i+1],colors[i]->width,colors[i]->height),"reference expansion for packed band");
    check(bool(sum.add(colors[i],mask,mask,expanded)),"packed Laplacian band accumulation");sums.push_back(std::move(sum));
  }
  mg::Image rebuilt;for(int i=int(sums.size())-1;i>=0;--i)rebuilt=require(sums[i].finishNormalized(rebuilt),"in-place packed normalization and fused up-add");
  close(rebuilt,asMat(host),1e-5,3e-6,"fused reconstruction avoids full expanded/add images without changing pyramid edge math");
  std::vector<mg::Accumulator> fused;
  for(const auto& color:colors)fused.push_back(require(mg::Accumulator::create(context,color->width,color->height,false),"fused accumulation private band"));
  const auto before=mg::counters();
  auto grouped=mg::execute(context,context->epoch(),[&](eg::Core&,hal::CommandList&,eg::GpuRecorder& recorder)->Result<void>{
    for(std::size_t i=0;i<colors.size();++i){
      const auto current=mg::external(recorder,colors[i]);const auto unit=mg::recordConstant(recorder,current.width,current.height,true,1);
      const auto next=i+1<colors.size()?mg::external(recorder,colors[i+1]):mg::View{};
      if(!mg::recordAccumulatePyramidWindow(recorder,fused[i].recordView(recorder),current,unit,unit,next,{0,0,current.width,current.height},0,0))return fail(recorder.err);
    }return {};
  });
  check(bool(grouped),"pyrUp Laplacian accumulation shares one existing graph submission");
  const auto after=mg::counters();
  check(after.submits-before.submits==1&&after.passes-before.passes==2*colors.size(),"fused accumulation records one fill and one accumulation per level");
  mg::Image fusedResult;for(int i=int(fused.size())-1;i>=0;--i)fusedResult=require(fused[i].finishNormalized(fusedResult),"fused weighted band reconstruction");
  close(fusedResult,asMat(host),1e-5,3e-6,"one-pass pyrUp Laplacian accumulation preserves signed RGB and headroom");
}
void darkFocus(const std::shared_ptr<eg::Context>& context){
  for(double amplitude:{1e-9,1e-7,1e-5}){
    ImageF host;host.width=33;host.height=25;host.data.resize(33*25*3);
    cv::Mat reference(25,33,CV_32F);
    for(int y=0;y<25;++y)for(int x=0;x<33;++x){
      const float value=float(amplitude*(1.+((x/2+y/2)%2)));auto* pixel=host.row(y)+3*x;pixel[0]=pixel[1]=pixel[2]=value;
      reference.at<float>(y,x)=float(std::log1p(double(value)));
    }
    auto source=require(mg::upload(context,host,true),"sub-epsilon dark source");
    auto log=require(mg::logLuma(source),"stable dark log1p");
    close(log,reference,1e-15,3e-6,"dark log-luma keeps relative detail below float epsilon");
    auto energy=require(mg::focusEnergy(log),"dark focus derivative");
    auto smooth=require(mg::gaussian(energy,2.,8),"dark focus smoothing");
    auto weights=require(mg::powerWeight(smooth,false),"dark incoming focus weights");
    const auto values=require(mg::download(weights),"dark weight oracle");
    const float peak=*std::max_element(values.begin(),values.end());
    check(peak>0&&std::isfinite(peak),"sub-epsilon dark incoming focus contributes a positive finite weight");
    std::printf("DARK_FOCUS amplitude=%.12g peakWeight=%.12g\n",amplitude,peak);
    // At 1e-5 the incoming energy is well above the unchanged 1e-30 base
    // floor. Verify the real packed normalization does not select flat base.
    if(amplitude==1e-5){
      auto sum=require(mg::Accumulator::create(context,33,25,false),"dark packed accumulator");
      auto base=require(mg::constant(context,33,25,false,float(amplitude)),"flat dark base");
      auto floor=require(mg::constant(context,33,25,true,1e-30f),"original base floor");
      auto valid=require(mg::constant(context,33,25,true,1),"dark valid mask");
      check(bool(sum.add(base,floor,valid))&&bool(sum.add(source,weights,valid)),"dark incoming packed accumulation");
      auto result=require(sum.finishNormalized({}),"dark normalized contribution");
      close(result,asMat(host),1e-9,1e-4,"dark incoming sharp signal survives actual weighted fusion");
    }
  }
}
void affineCoverage(){
  const std::array<std::array<float,6>,6> transforms{{
    {1,0,.371f,0,1,-.217f},{1.03f,.017f,-2.41f,-.023f,.97f,1.83f},
    {-.98f,.031f,64.27f,.019f,1.02f,-1.17f},{1,-.047f,.581f,.021f,-1.03f,48.1f},
    {1,0,63.97f,0,1,48.03f},{1,0,-90.f,0,1,0}}};
  for(const auto& transform:transforms){
    auto grid=require(mg::affineGrid(65,49,transform),"affine coverage coordinate table");
    auto count=require(mg::affineValidCount(grid),"bounded affine valid coverage");
    cv::Mat ones(49,65,CV_32F,cv::Scalar(1)),warped,valid;
    cv::Mat matrix(2,3,CV_32F,const_cast<float*>(transform.data()));
    cv::warpAffine(ones,warped,matrix,ones.size(),cv::INTER_LINEAR|cv::WARP_INVERSE_MAP,cv::BORDER_CONSTANT,cv::Scalar(0));
    cv::compare(warped,.999,valid,cv::CMP_GT);cv::erode(valid,valid,cv::Mat(),cv::Point(-1,-1),1);
    const auto reference=cv::countNonZero(valid);
    std::printf("AFFINE_COVERAGE actual=%llu reference=%d\n",(unsigned long long)count,reference);
    check(count==std::uint64_t(reference),"O(H logW) count exactly matches original warp threshold and erosion");
  }
}
void glesPolicy(){
#ifdef DAPPLE_HAL_GLES
  const char* old=std::getenv("DAPPLE_GPU_SPLIT_GROUPS");const bool had=old!=nullptr;const std::string saved=old?old:"";
#ifdef _WIN32
  _putenv_s("DAPPLE_GPU_SPLIT_GROUPS","");
#else
  unsetenv("DAPPLE_GPU_SPLIT_GROUPS");
#endif
  for(int option:{0,12345}){
    hal::DeviceOptions options;options.allowSoftware=true;options.splitGroups=option;options.poolBudgetBytes=option?64u<<20:0;
    std::string error;auto device=hal::createDevice(hal::Api::Gles31,options,error);
    check(bool(device),"explicit GLES policy test device");if(!device){std::fprintf(stderr,"GLES_POLICY %s\n",error.c_str());continue;}
    check(device->splitGroups()==(option?12345:250000),"GLES option0 selects bounded device default and explicit option remains honored");
    const auto& caps=device->caps();const auto expected=std::size_t(std::min<std::uint64_t>(std::max<std::uint64_t>(caps.deviceLocalBytes/4,256u<<20),std::uint64_t(caps.unifiedMemory?512u:1024u)<<20));
    check(device->poolBudget()==(option?64u<<20:expected),"GLES uses the existing common device-default or explicit pool budget");
    const auto memoryBefore=hal::g_liveMemBytes.load();hal::ImageH trackedImage;hal::BufferH trackedBuffer;
    check(device->createImage({hal::Format::RGBA32F,17,19,1},&trackedImage)==hal::Status::Ok&&
      device->createBuffer({4096,hal::MemKind::DeviceLocal,false},&trackedBuffer)==hal::Status::Ok,"GLES logical resource accounting fixture");
    check(hal::g_liveMemBytes.load()==memoryBefore+17*19*16+4096,"GLES resources contribute to the shared owned-memory budget");
    device->destroy(trackedImage);device->destroy(trackedBuffer);
    check(hal::g_liveMemBytes.load()==memoryBefore,"GLES destroy returns shared owned-memory accounting to the exact baseline");
  }
#ifdef _WIN32
  _putenv_s("DAPPLE_GPU_SPLIT_GROUPS","0");
#else
  setenv("DAPPLE_GPU_SPLIT_GROUPS","0",1);
#endif
  {hal::DeviceOptions options;options.allowSoftware=true;options.splitGroups=12345;std::string error;auto device=hal::createDevice(hal::Api::Gles31,options,error);
    check(device&&device->splitGroups()>1e29,"explicit env0 overrides options and disables splitting");}
#ifdef _WIN32
  _putenv_s("DAPPLE_GPU_SPLIT_GROUPS",had?saved.c_str():"");
#else
  if(had)setenv("DAPPLE_GPU_SPLIT_GROUPS",saved.c_str(),1);else unsetenv("DAPPLE_GPU_SPLIT_GROUPS");
#endif
#endif
}
}
int main(){
  eg::setRuntimeEnabled(1);eg::installProvider();std::string error;auto context=eg::sharedContext(&error);
  if(!context){std::printf("GPU unavailable: %s\n",error.c_str());return 77;}
  try{pyramids(context);focus(context);geometry(context);grouped(context);windowPyramids(context);fusedReconstruction(context);darkFocus(context);affineCoverage();glesPolicy();}catch(const std::exception& e){std::fprintf(stderr,"ERROR %s\n",e.what());++failures;}
  std::printf("%d checks, %d failures\n",checks,failures);return failures?1:0;
}
