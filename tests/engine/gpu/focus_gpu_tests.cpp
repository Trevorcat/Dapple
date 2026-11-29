// Cold public CAPI -> the existing focus orchestration -> device source -> frame
// and explicit host consumer. No private backend installation or initial open.
#define main focus_gpu_embedded_dng_writer_main
#include "../../dng_opcode_tests.cpp"
#undef main
#undef CHECK
#include "dapple/dapple_c.h"
#include "dapple/merge.h"
#include "capi/session.h"
#include "engine/exec/device_source.h"
#include "engine/exec/gpu_executor.h"
#include "engine/nodes/merge/merge_gpu.h"
#include "engine/nodes/merge/source_gpu.h"
#include "engine/nodes/demosaic/demosaic_session.h"
#include "engine/hal/select.h"
#include "parity.h"
#include "src/pipeline/frame_prefetch.h"
#include <opencv2/imgproc.hpp>
#include <stb_image_write.h>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <random>

namespace {
using namespace dapple;namespace eg=engine::gpu;namespace fs=std::filesystem;
int checks=0,failures=0;
void check(bool ok,const char* label){++checks;if(!ok){++failures;std::fprintf(stderr,"FAIL %s (%s)\n",label,dapple_last_error());}}
void environment(const char* key,const char* value){
#ifdef _WIN32
  _putenv_s(key,value);
#else
  setenv(key,value,1);
#endif
}
std::vector<fs::path> fixtures(const fs::path& dir,int width,int height){
  std::mt19937 random(20261129);cv::Mat sharp(height,width,CV_8UC3);
  for(int y=0;y<height;++y)for(int x=0;x<width;++x){auto& p=sharp.at<cv::Vec3b>(y,x);const auto v=std::uint8_t(25+random()%200);p={v,std::uint8_t(std::min(250,int(v)+7)),std::uint8_t(std::max(0,int(v)-5))};}
  cv::Mat blur;cv::GaussianBlur(sharp,blur,cv::Size(9,9),2.);std::vector<fs::path> files;
  for(int frame=0;frame<3;++frame){cv::Mat image=blur.clone();const int left=frame*width/3,right=(frame+1)*width/3;
    sharp(cv::Rect(left,0,right-left,height)).copyTo(image(cv::Rect(left,0,right-left,height)));
    auto file=dir/("focus-"+std::to_string(width)+"-"+std::to_string(height)+"-"+std::to_string(frame)+".png");
    check(stbi_write_png(file.string().c_str(),width,height,3,image.data,int(image.step))!=0,"write three distinct complementary-focus fixtures");files.push_back(file);
  }return files;
}
std::vector<fs::path> alignedFixtures(const fs::path& dir,int width,int height){
  // Same nonperiodic, textured scene with mild focus changes and known small
  // affine camera motion. Complementary sharp bands are retained separately
  // as the difficult rejection case, not assumed to satisfy ECC's objective.
  std::mt19937 random(20161129);cv::Mat scene(height,width,CV_8UC3);
  for(int y=0;y<height;++y)for(int x=0;x<width;++x){
    const auto value=std::uint8_t(35+random()%180);
    scene.at<cv::Vec3b>(y,x)={value,std::uint8_t(value+9),std::uint8_t(value-7)};
  }
  cv::GaussianBlur(scene,scene,cv::Size(5,5),.8);
  for(int i=0;i<22;++i){const int x=25+random()%(width-50),y=25+random()%(height-50);
    cv::circle(scene,{x,y},5+random()%18,cv::Scalar(45+random()%160,45+random()%160,45+random()%160),-1,cv::LINE_AA);}
  std::vector<fs::path> files;
  for(int i=0;i<3;++i){
    cv::Mat focused,moved;cv::GaussianBlur(scene,focused,cv::Size(5,5),.6+.1*i);
    auto transform=cv::getRotationMatrix2D(cv::Point2f(float(width)*.5f,float(height)*.5f),.06*i,1.+.0005*i);
    transform.at<double>(0,2)+=.7*i;transform.at<double>(1,2)-=.4*i;
    cv::warpAffine(focused,moved,transform,scene.size(),cv::INTER_LINEAR,cv::BORDER_REFLECT_101);
    const auto file=dir/("aligned-"+std::to_string(i)+".png");
    check(stbi_write_png(file.string().c_str(),width,height,3,moved.data,int(moved.step))!=0,"write same-scene affine alignment positive");files.push_back(file);
  }
  return files;
}
std::vector<fs::path> rawFixtures(const fs::path& dir,int width,int height){
  std::mt19937 random(60261129);cv::Mat sharp(height,width,CV_32F);
  for(int y=0;y<height;++y)for(int x=0;x<width;++x)sharp.at<float>(y,x)=float(random()%1000)/1000;
  cv::Mat blur;cv::GaussianBlur(sharp,blur,cv::Size(9,9),2.);std::vector<fs::path> files;
  const auto saved=g_color;g_color.neutral[0]=.15;g_color.neutral[1]=1;g_color.neutral[2]=.25;
  for(int frame=0;frame<3;++frame){
    std::vector<std::uint16_t> pixels(std::size_t(width)*height);
    for(int y=0;y<height;++y)for(int x=0;x<width;++x){
      const float value=(x>=frame*width/3&&x<(frame+1)*width/3)?sharp.at<float>(y,x):blur.at<float>(y,x);
      const bool red=(y%2==0&&x%2==0),blue=(y%2!=0&&x%2!=0);
      pixels[std::size_t(y)*width+x]=std::uint16_t(red?2200+1300*value:blue?200+250*value:500+400*value);
    }
    const auto file=dir/("focus-signed-"+std::to_string(frame)+".dng");writeDng(file,width,height,1,false,{},{},std::move(pixels));files.push_back(file);
  }
  g_color=saved;return files;
}
DappleSession* merged(const std::vector<fs::path>& files,DappleProgressFn callback=nullptr,void* user=nullptr,char** report=nullptr,int longEdge=0,bool aligned=false){
  std::vector<std::string> names;std::vector<const char*> paths;for(const auto& file:files)names.push_back(file.string());for(const auto& name:names)paths.push_back(name.c_str());
  const auto options="{\"base\":0,\"align\":"+std::string(aligned?"true":"false")+",\"longEdge\":"+std::to_string(longEdge)+"}";
  return dapple_session_open_merged(paths.data(),int(paths.size()),"focus",options.c_str(),callback,user,nullptr,report);
}
void compare(const ImageF& actual,const ImageF& reference,const char* label){
  check(actual.width==reference.width&&actual.height==reference.height&&actual.data.size()==reference.data.size(),"full CPU/GPU result extent");
  if(actual.data.size()!=reference.data.size())return;
  double max=0,square=0;bool finite=true;
  for(std::size_t i=0;i<actual.data.size();++i){finite&=std::isfinite(actual.data[i]);const double d=double(actual.data[i])-reference.data[i];max=std::max(max,std::abs(d));square+=d*d;}
  const double rms=std::sqrt(square/std::max(std::size_t(1),actual.data.size()));
  std::printf("FOCUS_FLOAT %s %dx%d maxAbs=%.17g rms=%.17g\n",label,actual.width,actual.height,max,rms);
  check(finite&&max<=5e-5&&rms<=5e-6,label);
}
void quality(const fs::path& dir,int width,int height,int coarse,int tileEdge=64,bool raw=false,const std::vector<fs::path>* provided=nullptr,int longEdge=0,bool aligned=false){
  const auto tile=std::to_string(tileEdge);environment("DAPPLE_FOCUS_TILE_EDGE",tile.c_str());const auto split=std::to_string(coarse);environment("DAPPLE_FOCUS_COARSE_LEVEL",split.c_str());
  const auto files=provided?*provided:raw?rawFixtures(dir,width,height):fixtures(dir,width,height);char* report=nullptr;
  // First source/GPU work in the process is this public merged-open.
  const auto mergeStart=std::chrono::steady_clock::now();
  std::unique_ptr<DappleSession,decltype(&dapple_session_close)> session(merged(files,nullptr,nullptr,&report,longEdge,aligned),dapple_session_close);
  const auto mergeWall=std::chrono::duration<double>(std::chrono::steady_clock::now()-mergeStart).count();
  check(bool(session),"cold public CAPI focus merge");
  if(!session){
    if(aligned){
      FocusOptions original;original.baseIndex=0;original.align=true;original.longEdge=longEdge;
      auto cpuAlignment=mergeFocus(files,original);
      std::printf("FOCUS_ALIGNMENT_CPU_CLASSIFICATION success=%d error=%s\n",int(bool(cpuAlignment)),cpuAlignment?"":cpuAlignment.error().message.c_str());
    }
    dapple_free_string(report);return;
  }
  if(provided){width=session->store->width();height=session->store->height();}
  std::printf("FOCUS_WALL %dx%d tile=%d coarse=%d aligned=%d seconds=%.9f\n",width,height,tileEdge,coarse,int(aligned),mergeWall);
  // Inspect only after merged-open: querying sharedContext before it would hide
  // a missing cold-entry provider installation.
  std::string contextError;auto context=eg::sharedContext(&contextError);
  check(bool(context),"cold merge installed the shared runtime context");
  if(context){eg::DeviceTurn turn(context->gate(),eg::DeviceGate::Prio::Background,"focus actual device report");
    const auto& caps=context->caps();
    std::printf("FOCUS_DEVICE api=%s name=%s driver=%s software=%d epoch=%llu vendor=%u device=%u\n",
      hal::apiName(context->api()),caps.name.c_str(),caps.driver.c_str(),int(caps.software),
      static_cast<unsigned long long>(context->epoch()),caps.vendorId,caps.deviceId);
  }
  check(session->storeSourcePending&&session->deviceSourceBacked&&session->source.linear.empty()&&session->store&&session->store->deviceImage(),
    "production focus returns a real completed device source without a host result");
  check((provided||session->source.sceneReferred==raw)&&session->store->sceneReferred()==session->source.sceneReferred&&
    session->store->deviceImage()->sceneReferred==session->source.sceneReferred,
    "base scene semantics agree across CAPI result, store and completed device lease");
  check(report&&std::string(report).find("\"framesUsed\":"+std::to_string(files.size()))!=std::string::npos&&std::string(report).find("\"base\":0")!=std::string::npos,
    "all three real inputs and original base/report semantics retained");
  const auto counters=session->sourceTransfers;
  const int expectedUploads=provided?-1:(raw?0:3);
  check(counters&&counters->hostMaterializations==0&&counters->sourceReadbacks==0&&
    (expectedUploads<0?counters->sourceUploads<=files.size():counters->sourceUploads==std::uint64_t(expectedUploads))&&(!raw||counters->mosaicUploads>0),
    "canonical RAW windows or one upload per decoded RGB input, without merged RGB host roundtrip");
  const auto inputUploads=counters->sourceUploads.load();
  const auto beforeFrames=engine::gpuCounters().frames;DappleFrameRequest request{};request.size=sizeof request;request.long_edge=96;DappleImage image{};
  check(dapple_session_render_frame(session.get(),"{}",nullptr,&request,&image,nullptr)==DAPPLE_OK&&image.rgba,
    "cold focus result is directly consumable by the ordinary CAPI GPU frame");
  check(engine::gpuCounters().frames==beforeFrames+1&&counters->finalReadbacks==1&&counters->hostMaterializations==0&&
    counters->sourceUploads==inputUploads&&
    (expectedUploads<0?inputUploads<=files.size():inputUploads==std::uint64_t(expectedUploads)),
    "merge-to-frame adopts the same source without implicit full materialization or a fourth upload");
  FocusOptions options;options.baseIndex=0;options.align=aligned;options.longEdge=longEdge;
  const char* node=std::getenv("DAPPLE_DEMOSAIC_NODE");const bool hadNode=node!=nullptr;const std::string savedNode=node?node:"";
  if(raw||provided)environment("DAPPLE_DEMOSAIC_NODE","cpu");
  auto cpu=mergeFocus(files,options);
  if(raw||provided){
#ifdef _WIN32
    _putenv_s("DAPPLE_DEMOSAIC_NODE",savedNode.c_str());
#else
    if(hadNode)setenv("DAPPLE_DEMOSAIC_NODE",savedNode.c_str(),1);else unsetenv("DAPPLE_DEMOSAIC_NODE");
#endif
  }
  check(bool(cpu),"existing independently decoded complete-host CPU focus reference");
  // A decoder's CPU and GPU reconstructions are numerically equivalent, not
  // bit-identical. Focus's fourth-power weights are ill-conditioned at nearly
  // zero local energy. Test each stage's unchanged contract independently:
  // reconstruction against the independent CPU decoder, then fusion against
  // the original CPU algorithm given exactly the canonical input pixels.
  // The independently decoded end-to-end RGBA gate is retained below as well.
  auto fileCpu=std::move(cpu);
  if(raw||provided){
    const auto registry=DecoderRegistry::withBuiltins();
    std::vector<SourceImage> canonicalInputs;
    for(std::size_t i=0;i<files.size();++i){
      DecodeOptions decode;decode.quality=options.quality;decode.wantLongEdge=options.longEdge;
      decode.computeExposureAnchor=i==0;
      auto source=eg::merge::loadSource(context,files[i],decode,{},std::make_shared<engine::SourceTransfers>());
      check(bool(source),"fusion oracle prepares the same canonical input capability");
      if(!source)continue;
      eg::merge::Image target;
      auto pixels=eg::merge::sourceWindow(*source,{0,0,source->pixels->width(),source->pixels->height()},target);
      check(bool(pixels),"fusion oracle obtains canonical GPU reconstruction, not fused output");
      if(!pixels)continue;
      eg::DeviceSourceStore canonicalStore(*pixels,source->metadata);
      auto canonical=canonicalStore.materializeHost();
      check(bool(canonical),"explicit canonical input materialization preserves the live source pixels");
      if(!canonical)continue;
      environment("DAPPLE_DEMOSAIC_NODE","cpu");
      const auto* decoder=registry.find(files[i]);
      auto decoded=decoder?decoder->decode(files[i],decode):Result<SourceImage>(fail("input decoder unavailable"));
#ifdef _WIN32
      _putenv_s("DAPPLE_DEMOSAIC_NODE",savedNode.c_str());
#else
      if(hadNode)setenv("DAPPLE_DEMOSAIC_NODE",savedNode.c_str(),1);else unsetenv("DAPPLE_DEMOSAIC_NODE");
#endif
      check(bool(decoded),"independent forced-CPU RAW reconstruction remains available");
      if(decoded){
        if(options.longEdge>0)decoded->linear=resizeToLongEdge(decoded->linear,options.longEdge);
        const auto label="independent canonical reconstruction frame "+std::to_string(i);
        compare((*canonical)->linear,decoded->linear,label.c_str());
      }
      canonicalInputs.push_back(**canonical);
    }
    check(canonicalInputs.size()==files.size(),"CPU fusion oracle receives every canonical input in original order");
    if(canonicalInputs.size()==files.size())cpu=mergeFocusImages(std::move(canonicalInputs),options);
    else cpu=fail("canonical oracle input preparation failed");
  }else cpu=std::move(fileCpu);
  check(bool(cpu),"original CPU-only fusion oracle on the same canonical input pixels");
  check(capi::ensureSource(session.get()),"explicit full RGB oracle materialization");
  if(cpu)compare(session->source.linear,cpu->image.linear,"cross-tile same-input CPU fusion reference with exact original layers");
  if((raw||provided)&&fileCpu){
    // Retain the historical compound error as evidence, without mislabelling
    // independent decoder differences as a failure of same-input fusion.
    const auto& actual=session->source.linear;const auto& expected=fileCpu->image.linear;
    if(actual.data.size()==expected.data.size()){
      double maximum=0,square=0;
      for(std::size_t i=0;i<actual.data.size();++i){const double d=double(actual.data[i])-expected.data[i];maximum=std::max(maximum,std::abs(d));square+=d*d;}
      std::printf("FOCUS_INDEPENDENT_DECODE_END_TO_END maxAbs=%.17g rms=%.17g\n",maximum,std::sqrt(square/std::max(std::size_t(1),actual.data.size())));
    }
    std::unique_ptr<DappleSession,decltype(&dapple_session_close)> independent(new DappleSession,dapple_session_close);
    independent->source=std::move(fileCpu->image);
    independent->cameraOwned=effectiveCamera(capi::cameras(),independent->source.meta);independent->camera=&independent->cameraOwned;
    DappleImage rendered{};
    check(dapple_session_render_frame(independent.get(),"{}",nullptr,&request,&rendered,nullptr)==DAPPLE_OK&&rendered.rgba,
      "independently CPU-decoded and CPU-fused RAW result renders through the same public frame");
    check(image.rgba&&rendered.rgba&&image.width==rendered.width&&image.height==rendered.height,
      "independent end-to-end RAW editor frame extent");
    if(image.rgba&&rendered.rgba&&image.width==rendered.width&&image.height==rendered.height){
      const auto delta=gpu::compareRgba8(image.rgba,rendered.rgba,std::size_t(image.width)*image.height);
      std::printf("FOCUS_INDEPENDENT_DECODE_RGBA mean=%.12g p99=%.12g max=%.12g\n",delta.mean,delta.p99,delta.max);
      check(delta.mean<=.5&&delta.p99<=2,"independent CPU RAW decode plus CPU fusion preserves original end-to-end RGBA gates");
    }
    dapple_free_image(&rendered);
  }
  if(raw&&cpu){const auto [low,high]=std::minmax_element(cpu->image.linear.data.begin(),cpu->image.linear.data.end());
    std::printf("FOCUS_SIGNED minimum=%.12g maximum=%.12g\n",double(*low),double(*high));
    // makeDesc deliberately keeps the legacy clampOut=true contract. Signed
    // source preservation requires a separate explicitly unclamped
    // typed input, not asserted for this normal decoded RAW fixture.
  }
  if(cpu){
    std::unique_ptr<DappleSession,decltype(&dapple_session_close)> reference(new DappleSession,dapple_session_close);
    reference->source=cpu->image;
    reference->cameraOwned=effectiveCamera(capi::cameras(),reference->source.meta);
    reference->camera=&reference->cameraOwned;
    DappleImage rendered{};
    check(dapple_session_render_frame(reference.get(),"{}",nullptr,&request,&rendered,nullptr)==DAPPLE_OK&&rendered.rgba,
      "original CPU result is rendered through the same frame request");
    check(image.rgba&&rendered.rgba&&image.width==rendered.width&&image.height==rendered.height,"GPU/CPU result editor frame extent");
    if(image.rgba&&rendered.rgba&&image.width==rendered.width&&image.height==rendered.height){
      const auto difference=gpu::compareRgba8(image.rgba,rendered.rgba,std::size_t(image.width)*image.height);
      std::printf("FOCUS_RGBA %dx%d mean=%.12g p99=%.12g max=%.12g\n",width,height,difference.mean,difference.p99,difference.max);
      check(difference.mean<=.5&&difference.p99<=2,"GPU result and CPU result preserve existing editor RGBA parity limits");
    }
    dapple_free_image(&rendered);
  }
  dapple_free_image(&image);
  if(cpu)check(session->source.sceneReferred==cpu->image.sceneReferred&&session->store->sceneReferred()==cpu->image.sceneReferred,"display/scene-referred contract remains identical to the CPU result");
  check(counters->hostMaterializations==1&&session->store->hostBacking().get()==session->sourceOwned.get(),"one shared backing for explicit host consumption");
  std::printf("FOCUS_REPORT %s\n",report?report:"");dapple_free_string(report);
}
void alignedDifficult(const fs::path& dir){
  auto files=fixtures(dir,1025,769);
  FocusOptions options;options.baseIndex=0;options.align=true;
  auto cpu=mergeFocus(files,options);
  std::unique_ptr<DappleSession,decltype(&dapple_session_close)> gpu(merged(files,nullptr,nullptr,nullptr,0,true),dapple_session_close);
  const std::string gpuError=dapple_last_error();
  const auto expected=[](const std::string& error){return error.find("alignment")!=std::string::npos&&
    (error.find("converge")!=std::string::npos||error.find("correlation")!=std::string::npos||error.find("ECC")!=std::string::npos);};
  std::printf("ALIGNMENT_DIFFICULT cpuSuccess=%d gpuSuccess=%d cpuError=%s gpuError=%s\n",int(bool(cpu)),int(bool(gpu)),cpu?"":cpu.error().message.c_str(),gpuError.c_str());
  check(!cpu&&expected(cpu.error().message),"original complementary-stripe fixture remains an explicit CPU ECC rejection case");
  check(!gpu&&expected(gpuError),"same difficult fixture is explicitly rejected by GPU ECC rather than silently merged");
}
struct Cancel{float fraction;};
void rawMetric(const char* stage,int frame,const cv::Mat& a,const cv::Mat& b){
  if(a.size()!=b.size()||a.type()!=b.type()){std::printf("RAW_DIAG frame=%d stage=%s extentMismatch=1\n",frame,stage);return;}
  double maximum=0,square=0,relative=0;std::size_t changed=0;int worstX=0,worstY=0,worstC=0;float va=0,vb=0;
  for(int y=0;y<a.rows;++y)for(int x=0;x<a.cols*a.channels();++x){const float av=a.ptr<float>(y)[x],bv=b.ptr<float>(y)[x];
    const double delta=std::abs(double(av)-bv);square+=delta*delta;changed+=av!=bv;relative=std::max(relative,delta/std::max(1e-30,std::abs(double(bv))));
    if(delta>maximum){maximum=delta;worstX=x/a.channels();worstY=y;worstC=x%a.channels();va=av;vb=bv;}}
  std::printf("RAW_DIAG frame=%d stage=%s maxAbs=%.17g rms=%.17g maxRelative=%.17g changed=%zu worst=%d,%d,%d actual=%.17g reference=%.17g\n",
    frame,stage,maximum,std::sqrt(square/(a.total()*a.channels())),relative,changed,worstX,worstY,worstC,double(va),double(vb));
}
void rawDiagnostics(const fs::path& dir){
  const auto files=rawFixtures(dir,257,193);std::string error;auto context=eg::sharedContext(&error);if(!context){check(false,"RAW diagnostic context");return;}
  const auto registry=DecoderRegistry::withBuiltins();DecodeOptions options;options.quality=DecodeQuality::Full;options.computeExposureAnchor=false;
  for(int frame=0;frame<int(files.size());++frame){
    const char* node=std::getenv("DAPPLE_DEMOSAIC_NODE");const bool had=node!=nullptr;const std::string saved=node?node:"";
    environment("DAPPLE_DEMOSAIC_NODE","cpu");const auto* decoder=registry.find(files[frame]);
    auto cpu=decoder?decoder->decode(files[frame],options):Result<SourceImage>(fail("diagnostic decoder unavailable"));
#ifdef _WIN32
    _putenv_s("DAPPLE_DEMOSAIC_NODE",saved.c_str());
#else
    if(had)setenv("DAPPLE_DEMOSAIC_NODE",saved.c_str(),1);else unsetenv("DAPPLE_DEMOSAIC_NODE");
#endif
    check(bool(cpu),"RAW diagnostic complete CPU canonical input");if(!cpu)continue;
    // The standalone stage mode has not opened a merge first. Use the real
    // public FULL open so provider/demosaic registration and canonical finalize
    // are identical to production, rather than an uninstalled private recipe.
    std::unique_ptr<DappleSession,decltype(&dapple_session_close)> canonicalSession(
      dapple_session_open(files[frame].string().c_str(),DAPPLE_QUALITY_FULL,0),dapple_session_close);
    check(bool(canonicalSession),"RAW diagnostic public canonical FULL source");
    if(!canonicalSession)continue;
    auto store=capi::sourceStoreShared(canonicalSession.get());
    check(bool(store),"RAW diagnostic actual canonical store");if(!store)continue;
    eg::merge::Image whole=store->deviceImage();
    if(!whole){
      auto window=store->deviceWindow(0,0,store->width(),store->height());
      if(!window){std::fprintf(stderr,"RAW_DIAG_SOURCE_ERROR frame=%d error=%s\n",frame,window.error().message.c_str());check(false,"RAW diagnostic full GPU reconstruction");continue;}
      whole=std::move(*window);
    }
    check(bool(whole),"RAW diagnostic full GPU reconstruction");
    auto pixels=eg::merge::download(whole);check(bool(pixels),"RAW diagnostic explicit source readback");if(!pixels)continue;
    cv::Mat actual(193,257,CV_32FC3,pixels->data()),reference(193,257,CV_32FC3,cpu->linear.data.data());
    rawMetric("canonical-gpu-whole-vs-cpu",frame,actual,reference);
    auto recipe=openFullLazy(files[frame],options);check(bool(recipe),"RAW diagnostic CPU window recipe");
    for(const cv::Rect roi:{cv::Rect(32,24,128,96),cv::Rect(51,37,129,97),cv::Rect(192,128,65,65)}){
      auto tile=store->deviceWindow(roi.x,roi.y,roi.width,roi.height);
      if(!tile){check(false,"RAW diagnostic GPU window");continue;}auto values=eg::merge::download(*tile);if(!values){check(false,"RAW diagnostic window readback");continue;}
      cv::Mat gpuWindow(roi.height,roi.width,CV_32FC3,values->data());
      rawMetric("gpu-window-vs-gpu-whole",frame,gpuWindow,actual(roi));
      rawMetric("gpu-window-vs-cpu-whole",frame,gpuWindow,reference(roi));
      if(recipe){auto window=demosaic::demosaicOrientedRegionOn(*recipe->mosaic,roi.x,roi.y,roi.x+roi.width,roi.y+roi.height,false);
        cv::Mat cpuWindow(roi.height,roi.width,CV_32FC3,window.data.data());rawMetric("cpu-window-vs-cpu-whole",frame,cpuWindow,reference(roi));}
    }
    // Separate reconstruction error from focus math: upload the exact CPU RGB
    // then compare each original CPU guide/weight operation, without fusion.
    auto uploaded=eg::merge::upload(context,cpu->linear,true);if(!uploaded){check(false,"RAW diagnostic CPU RGB upload");continue;}
    auto log=eg::merge::logLuma(*uploaded);auto energy=log?eg::merge::focusEnergy(*log):Result<eg::merge::Image>(fail("no log"));
    auto smooth=energy?eg::merge::gaussian(*energy,2.,8):Result<eg::merge::Image>(fail("no energy"));
    auto weight=smooth?eg::merge::powerWeight(*smooth,frame==0):Result<eg::merge::Image>(fail("no smooth"));
    cv::Mat gray(193,257,CV_32F);
    for(int y=0;y<193;++y)for(int x=0;x<257;++x){const float* p=cpu->linear.row(y)+3*x;gray.at<float>(y,x)=float(std::log1p(std::max(0.,.2880402*p[0]+.7118741*p[1]+.0000857*p[2])));}
    cv::Mat lap,dx,dy,magnitude,expectedEnergy,expectedSmooth,expectedWeight;
    cv::Laplacian(gray,lap,CV_32F,3);cv::Sobel(gray,dx,CV_32F,1,0,3);cv::Sobel(gray,dy,CV_32F,0,1,3);cv::magnitude(dx,dy,magnitude);
    expectedEnergy=cv::abs(lap)+magnitude*.25f;cv::GaussianBlur(expectedEnergy,expectedSmooth,cv::Size(),2.);expectedWeight=expectedSmooth.clone();
    for(int y=0;y<193;++y)for(int x=0;x<257;++x){double e=std::max(0.f,expectedSmooth.at<float>(y,x));expectedWeight.at<float>(y,x)=std::max(frame==0?1e-30f:0.f,float(e*e*e*e));}
    const std::array<std::pair<Result<eg::merge::Image>*,cv::Mat*>,4> stages{{{&log,&gray},{&energy,&expectedEnergy},{&smooth,&expectedSmooth},{&weight,&expectedWeight}}};
    const char* names[]={"log-exact-cpu-input","energy-exact-cpu-input","smooth-exact-cpu-input","weight-exact-cpu-input"};
    for(int i=0;i<4;++i){if(!*stages[i].first){check(false,"RAW diagnostic focus math stage");continue;}
      auto values=eg::merge::download(**stages[i].first);if(values){cv::Mat gpu(193,257,CV_32F,values->data());rawMetric(names[i],frame,gpu,*stages[i].second);}}
    // Isolate each operation's arithmetic from errors in its predecessor.
    // RGB replication transports the exact scalar's bits; operators read .x.
    auto exactScalar=[&](const cv::Mat& scalar)->Result<eg::merge::Image>{
      ImageF packed(scalar.cols,scalar.rows);
      for(int y=0;y<scalar.rows;++y)for(int x=0;x<scalar.cols;++x)
        std::fill_n(packed.row(y)+x*3,3,scalar.at<float>(y,x));
      return eg::merge::upload(context,packed,true);
    };
    auto inspect=[&](const char* name,const Result<eg::merge::Image>& image,const cv::Mat& expected){
      check(bool(image),"isolated focus stage executes on exact CPU predecessor");if(!image)return;
      auto values=eg::merge::download(*image);if(!values){check(false,"isolated focus stage readback");return;}
      cv::Mat actual(expected.rows,expected.cols,CV_32F);
      const int channels=(*image)->image.fmt==hal::Format::R32F?1:3;
      for(int y=0;y<expected.rows;++y)for(int x=0;x<expected.cols;++x)
        actual.at<float>(y,x)=(*values)[(std::size_t(y)*expected.cols+x)*channels];
      rawMetric(name,frame,actual,expected);
    };
    auto components=eg::merge::logLumaComponentsProbe(*uploaded,false);
    auto products=eg::merge::logLumaComponentsProbe(*uploaded,true);
    check(bool(components)&&bool(products),"compensated Y/log and error-free-product probes execute");
    if(components&&products){
      auto parts=eg::merge::download(*components,true,eg::merge::Readback::Scalars);
      auto product=eg::merge::download(*products,true,eg::merge::Readback::Scalars);
      if(parts&&product){
        double yMax=0,logMax=0;int printed=0;
        for(int y=0;y<193;++y)for(int x=0;x<257;++x){
          const auto offset=(std::size_t(y)*257+x)*4;const float* rgb=cpu->linear.row(y)+x*3;
          const double Y=.2880402*rgb[0]+.7118741*rgb[1]+.0000857*rgb[2];
          const double logarithm=std::log1p(std::max(0.,Y));
          const double gpuY=double((*parts)[offset])+(*parts)[offset+1];
          const double gpuLog=double((*parts)[offset+2])+(*parts)[offset+3];
          yMax=std::max(yMax,std::abs(gpuY-Y));logMax=std::max(logMax,std::abs(gpuLog-logarithm));
          if(printed<8&&float(gpuLog)!=float(logarithm)){
            const double inputProduct=double((*product)[offset+3])*(1.-std::ldexp(1.,-23));
            const double expectedResidual=inputProduct-double(float(inputProduct));
            std::printf("RAW_PAIR_DETAIL frame=%d xy=%d,%d rgb=%.17g,%.17g,%.17g CPUY=%.17g Yhi=%.17g Ylo=%.17g CPUlog=%.17g Lhi=%.17g Llo=%.17g expectedProductResidual=%.17g actualProductResidual=%.17g\n",
              frame,x,y,double(rgb[0]),double(rgb[1]),double(rgb[2]),Y,double((*parts)[offset]),double((*parts)[offset+1]),logarithm,
              double((*parts)[offset+2]),double((*parts)[offset+3]),expectedResidual,double((*product)[offset+1]));++printed;
          }
        }
        std::printf("RAW_PAIR_COMPONENTS frame=%d maxYError=%.17g maxLogError=%.17g\n",frame,yMax,logMax);
        const double exact=double((*product)[3])*(1.-std::ldexp(1.,-23));
        const double expected=exact-double(float(exact));
        std::printf("RAW_FMA_PROBE frame=%d inputA=%.17g product=%.17g expected=%.17g fmaResidual=%.17g splitResidual=%.17g\n",frame,double((*product)[3]),double((*product)[0]),expected,double((*product)[1]),double((*product)[2]));
      }else check(false,"component probe explicit bounded diagnostic readback");
    }
    auto compensatedLog=eg::merge::logLumaCompensatedProbe(*uploaded);
    inspect("compensated-log-exact-cpu-input",compensatedLog,gray);
    if(compensatedLog){
      auto candidateEnergy=eg::merge::focusEnergy(*compensatedLog);
      inspect("energy-from-compensated-log",candidateEnergy,expectedEnergy);
      if(candidateEnergy){
        auto candidateSmooth=eg::merge::gaussian(*candidateEnergy,2.,8);
        inspect("smooth-from-compensated-log",candidateSmooth,expectedSmooth);
        if(candidateSmooth)inspect("weight-from-compensated-log",eg::merge::powerWeight(*candidateSmooth,frame==0),expectedWeight);
      }
    }
    auto exactGray=exactScalar(gray);
    if(exactGray)inspect("energy-exact-cpu-gray",eg::merge::focusEnergy(*exactGray),expectedEnergy);
    auto exactEnergy=exactScalar(expectedEnergy);
    if(exactEnergy)inspect("smooth-exact-cpu-energy",eg::merge::gaussian(*exactEnergy,2.,8),expectedSmooth);
    auto exactSmooth=exactScalar(expectedSmooth);
    if(exactSmooth)inspect("weight-exact-cpu-smooth",eg::merge::powerWeight(*exactSmooth,frame==0),expectedWeight);
  }
}
void signedSources() {
  // This explicitly unclamped input is independent of makeDesc's legacy RAW
  // clipping contract. It enters the same production merge orchestration.
  eg::installProvider();
  std::string error;
  auto context=eg::sharedContext(&error);
  check(bool(context),"signed typed source shared context");
  if(!context)return;
  constexpr int width=129,height=97;
  std::mt19937 random(22661129);
  cv::Mat sharp(height,width,CV_32FC3);
  for(int y=0;y<height;++y)for(int x=0;x<width;++x){
    const float value=float(random()%1000)/1000;
    sharp.at<cv::Vec3f>(y,x)={-.6f+.2f*value,.3f+1.2f*value,1.2f+.5f*value};
  }
  cv::Mat blur;
  cv::GaussianBlur(sharp,blur,cv::Size(9,9),2.);
  std::vector<SourceImage> hostInputs;
  std::vector<mergeutil::Source> sources;
  for(int frame=0;frame<3;++frame){
    cv::Mat pixels=blur.clone();
    const cv::Rect band(frame*width/3,0,(frame+1)*width/3-frame*width/3,height);
    sharp(band).copyTo(pixels(band));
    SourceImage host;
    host.linear=ImageF(width,height);
    std::memcpy(host.linear.data.data(),pixels.data,host.linear.data.size()*sizeof(float));
    host.sceneReferred=true;
    host.meta.sensorWidth=width;host.meta.sensorHeight=height;host.meta.cfa=CfaKind::None;
    auto image=eg::merge::upload(context,host.linear,true);
    check(bool(image),"signed typed FP32 source upload");
    if(!image)return;
    mergeutil::Source source;
    source.metadata=host.meta;source.sceneReferred=true;
    source.pixels=std::make_shared<eg::DeviceSourceStore>(*image,source.metadata);
    sources.push_back(std::move(source));hostInputs.push_back(std::move(host));
  }
  FocusOptions options;options.baseIndex=0;options.align=false;
  // This typed fixture explicitly uploaded its input before invoking merge.
  // Source/result counters share the base source ledger: retain that baseline,
  // then forbid any additional full RGB upload by fusion or editor adoption.
  const auto inputTransfers=sources.front().pixels->transfers();
  const auto uploadedInputs=inputTransfers->sourceUploads.load();
  check(uploadedInputs==1,"signed fixture ledger records its one explicit base input upload");
  const auto starts=mergeutil::framePrefetchStarts();
  auto result=mergeutil::mergeFocusSources(sources,options,{});
  check(bool(result),"signed stores enter the unique production GPU focus orchestration");
  check(mergeutil::framePrefetchStarts()==starts,"already prepared input stores do not create a decode worker");
  if(!result)return;
  check(result->source.sceneReferred&&result->source.pixels->sceneReferred()&&result->source.pixels->deviceImage()->sceneReferred,
    "signed source result and device lease retain real scene semantics");
  auto reference=mergeFocusImages(std::move(hostInputs),options);
  check(bool(reference),"signed original complete-host CPU focus oracle");
  std::unique_ptr<DappleSession,decltype(&dapple_session_close)> session(new DappleSession,dapple_session_close);
  session->source.meta=result->source.metadata;session->source.sceneReferred=result->source.sceneReferred;
  session->store=result->source.pixels;session->sourceTransfers=session->store->transfers();
  check(session->store->attachHostBacking(session->sourceOwned),"signed result shares its eventual host backing with session");
  session->storeSourcePending=true;session->deviceSourceBacked=true;
  session->cameraOwned=effectiveCamera(capi::cameras(),session->source.meta);session->camera=&session->cameraOwned;
  DappleFrameRequest request{};request.size=sizeof request;request.long_edge=96;DappleImage actual{};
  check(dapple_session_render_frame(session.get(),"{}",nullptr,&request,&actual,nullptr)==DAPPLE_OK&&actual.rgba,
    "signed GPU merged source feeds the ordinary public editor frame");
  std::printf("SIGNED_SOURCE_TRANSFERS setupUploads=%llu afterFrameUploads=%llu hostMaterializations=%llu\n",
    static_cast<unsigned long long>(uploadedInputs),static_cast<unsigned long long>(session->sourceTransfers->sourceUploads.load()),
    static_cast<unsigned long long>(session->sourceTransfers->hostMaterializations.load()));
  check(session->sourceTransfers==inputTransfers&&session->sourceTransfers->hostMaterializations==0&&
    session->sourceTransfers->sourceUploads==uploadedInputs,
    "signed merged result reaches frame without host materialization or reupload");
  check(capi::ensureSource(session.get()),"signed explicit host oracle materialization");
  if(reference){
    compare(session->source.linear,reference->image.linear,"signed whole-GPU merge preserves original full-float result");
    const auto [low,high]=std::minmax_element(session->source.linear.data.begin(),session->source.linear.data.end());
    std::printf("SIGNED_TYPED min=%.12g max=%.12g\n",double(*low),double(*high));
    check(*low<0&&*high>1,"actual complete GPU result retains negative color and headroom");
    std::unique_ptr<DappleSession,decltype(&dapple_session_close)> cpu(new DappleSession,dapple_session_close);
    cpu->source=std::move(reference->image);
    cpu->cameraOwned=effectiveCamera(capi::cameras(),cpu->source.meta);cpu->camera=&cpu->cameraOwned;
    DappleImage expected{};
    check(dapple_session_render_frame(cpu.get(),"{}",nullptr,&request,&expected,nullptr)==DAPPLE_OK&&expected.rgba,
      "signed CPU reference feeds the same public frame request");
    if(actual.rgba&&expected.rgba&&actual.width==expected.width&&actual.height==expected.height){
      const auto delta=gpu::compareRgba8(actual.rgba,expected.rgba,std::size_t(actual.width)*actual.height);
      std::printf("SIGNED_TYPED_RGBA mean=%.12g p99=%.12g max=%.12g\n",delta.mean,delta.p99,delta.max);
      check(delta.mean<=.5&&delta.p99<=2,"signed merged editor frame preserves existing CPU-result RGBA parity limits");
    }else check(false,"signed frame reference extent matches");
    dapple_free_image(&expected);
  }
  dapple_free_image(&actual);
}
struct ArchiveCancel { DappleSession* session=nullptr; bool triggered=false; };
int32_t cancelArchive(float fraction,const char*,void* user){
  auto& state=*static_cast<ArchiveCancel*>(user);
  if(!state.triggered&&fraction>0&&fraction<1){state.triggered=true;dapple_session_cancel(state.session);}
  return 0; // cancellation must propagate through the public session ticket
}
void archiveRecovery(const fs::path& dir){
  auto files=fixtures(dir,129,193);
  std::unique_ptr<DappleSession,decltype(&dapple_session_close)> session(merged(files),dapple_session_close);
  check(bool(session),"recovery fixture uses public GPU merged-open");if(!session)return;
  auto store=capi::sourceStoreShared(session.get());auto lease=store?store->deviceImage():nullptr;
  check(bool(store)&&bool(lease)&&session->source.linear.empty(),"unmaterialized merged source before archive");if(!lease)return;
  const auto identity=store->identity();auto original=store->readRows(0,store->height());
  check(bool(original),"explicit original pixels for independent epoch-recovery comparison");if(!original)return;
  DappleFrameRequest request{};request.size=sizeof request;request.long_edge=96;DappleImage before{};
  check(dapple_session_render_frame(session.get(),"{}",nullptr,&request,&before,nullptr)==DAPPLE_OK&&before.rgba,
    "live merged result renders before archive and device epoch change");
  ArchiveCancel state{session.get(),false};
  check(dapple_session_set_export_progress(session.get(),cancelArchive,&state)==DAPPLE_OK,"bind archive cancellation to existing public session API");
  const auto partial=dir/"cancelled-recovery.dng";
  const auto cancelled=dapple_session_save_linear(session.get(),partial.string().c_str(),"dng");
  check(state.triggered&&cancelled!=DAPPLE_OK&&std::string(dapple_last_error())=="cancelled",
    "bounded archive cancellation preserves exact cancelled error");
  check(!fs::exists(partial)&&!store->hasRecoveryBacking()&&session->source.linear.empty(),
    "cancelled archive removes partial output and never publishes incomplete recovery or full host source");
  check(capi::sourceStoreShared(session.get())==store&&store->identity()==identity&&store->deviceImage()==lease,
    "archive cancellation keeps the live immutable source identity and lease");
  dapple_session_set_export_progress(session.get(),nullptr,nullptr);
  const auto archive=dir/"completed-recovery.dng";
  check(dapple_session_save_linear(session.get(),archive.string().c_str(),"dng")==DAPPLE_OK&&fs::exists(archive),
    "same source can archive successfully after cancellation");
  check(store->hasRecoveryBacking()&&session->source.linear.empty()&&store->transfers()->hostMaterializations==0,
    "successful bounded archive retains exact recovery without full host materialization");
  auto context=lease->context;const auto oldEpoch=lease->epoch;std::string why;
  const bool rebuilt=context->rebuild(why);
  if(!rebuilt)std::fprintf(stderr,"RECOVERY rebuild failed: %s\n",why.c_str());
  check(rebuilt&&context->epoch()!=oldEpoch,"merged-source recovery crosses a real shared Context generation change");
  if(rebuilt){
    check(capi::sourceStoreShared(session.get())==store&&store->identity()==identity&&!store->deviceImage(),
      "stale completed lease is rejected while canonical store identity remains unchanged");
    auto restored=store->readRows(0,store->height());
    check(bool(restored)&&restored->width==original->width&&restored->height==original->height&&restored->data==original->data,
      "archive recovery preserves every original FP32 pixel exactly, not DNG quantized pixels");
    DappleImage after{};const auto frames=engine::gpuCounters().frames;
    check(dapple_session_render_frame(session.get(),"{}",nullptr,&request,&after,nullptr)==DAPPLE_OK&&after.rgba&&
      engine::gpuCounters().frames==frames+1,"recovered merged store feeds the existing GPU frame on the new generation");
    if(before.rgba&&after.rgba&&before.width==after.width&&before.height==after.height){
      const auto difference=gpu::compareRgba8(before.rgba,after.rgba,std::size_t(before.width)*before.height);
      std::printf("RECOVERY_RGBA mean=%.12g p99=%.12g max=%.12g\n",difference.mean,difference.p99,difference.max);
      check(difference.mean<=.5&&difference.p99<=2,"epoch recovery preserves the original editor RGBA parity gates");
    }else check(false,"recovered frame has the same output extent");
    dapple_free_image(&after);
    check(session->source.linear.empty()&&store->transfers()->hostMaterializations==0,
      "recovering frame does not silently materialize a full CPU source");
  }
  dapple_free_image(&before);
}
int32_t cancel(float fraction,const char*,void* user){return fraction>=static_cast<Cancel*>(user)->fraction?1:0;}
void cancellation(const fs::path& dir){
  auto files=fixtures(dir,129,97);std::string why;auto context=eg::sharedContext(&why);
  if(!context){check(false,"cancellation warmed context");return;}
  (void)eg::collectDeviceSources(context);const auto before=hal::g_liveMemBytes.load();
  for(float at:{.2f,.87f}){
    Cancel state{at};DappleSession* session=merged(files,cancel,&state);
    check(!session&&std::string(dapple_last_error())=="cancelled","production GPU focus preserves callback cancelled identity");
    if(session)dapple_session_close(session);
    // Deliberately do not render, allocate or submit after cancellation.
    const auto after=hal::g_liveMemBytes.load();std::size_t retired=0;
    {eg::DeviceTurn turn(context->gate(),eg::DeviceGate::Prio::Background,"cancel ownership inspection");retired=context->core().retiredCount();}
    std::printf("FOCUS_CANCEL at=%.3f before=%lld after=%lld retired=%zu\n",at,static_cast<long long>(before),static_cast<long long>(after),retired);
    check(retired==0&&after<=before+(1<<20),"cancelled private pyramids/targets are collected without a later frame or allocation");
  }
}
}
int main(int argc,char** argv){
  const fs::path root=argc>1?argv[1]:"focus-gpu-artifacts";
  const auto unique=std::to_string(std::chrono::steady_clock::now().time_since_epoch().count());const auto dir=root/("focus-gpu-"+unique);fs::create_directories(dir);
  check(dapple_gpu_set_enabled(1)==1,"public runtime flag without private backend initialization");
  try{
    if(argc>2&&std::string(argv[2])=="--profile"){
      environment("DAPPLE_PREFETCH_TIMING","1");
      quality(dir,513,511,3,256);quality(dir,513,511,3,256);
    }else if(argc>2&&std::string(argv[2])=="--raw")quality(dir,257,193,3,64,true);
    else if(argc>2&&std::string(argv[2])=="--signed")signedSources();
    else if(argc>2&&std::string(argv[2])=="--recovery")archiveRecovery(dir);
    else if(argc>2&&std::string(argv[2])=="--raw-diagnostic"){quality(dir,257,193,3,64,true);rawDiagnostics(dir);}
    else if(argc>2&&std::string(argv[2])=="--raw-stages")rawDiagnostics(dir);
    else if(argc>2&&std::string(argv[2])=="--raw-large")quality(dir,2049,1537,3,256,true);
    else if(argc>2&&std::string(argv[2])=="--aligned"){
      auto files=alignedFixtures(dir,1025,769);quality(dir,1025,769,3,256,false,&files,0,true);
    }
    else if(argc>2&&std::string(argv[2])=="--aligned-difficult")alignedDifficult(dir);
    else if(argc>4&&std::string(argv[2])=="--files"){
      std::vector<fs::path> files;for(int i=4;i<argc;++i)files.emplace_back(argv[i]);
      quality(dir,0,0,3,256,false,&files,std::atoi(argv[3]));
    }
    else{quality(dir,129,97,3);quality(dir,513,511,4);signedSources();cancellation(dir);archiveRecovery(dir);}
  }catch(const std::exception& error){std::fprintf(stderr,"ERROR %s\n",error.what());++failures;}
  // All sessions/results/local leases above are gone. Release optional backend
  // nodes while driver TLS is still alive, rather than from __cxa_finalize.
  const auto released=dapple_memory_trim(2);std::printf("FOCUS_SHUTDOWN trimBytes=%lld liveDeviceBytes=%lld\n",(long long)released,(long long)hal::g_liveMemBytes.load());
  std::printf("FOCUS_GPU %d checks, %d failures artifact=%s\n",checks,failures,dir.string().c_str());return failures?1:0;
}
