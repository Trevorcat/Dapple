#include "dapple/merge.h"
#include "dapple/encode.h"
#include "src/pipeline/frame_prefetch.h"
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <map>
#include <set>
#include <tuple>
using namespace dapple;
namespace fs=std::filesystem;
namespace {
int checks=0,failures=0;
void check(bool ok,const char* message){++checks;if(!ok){++failures;std::printf("FAIL %s\n",message);}}
struct Environment{
  std::map<std::string,std::string> old;std::set<std::string> missing;
  void set(const char* key,const char* value){if(!old.count(key)&&!missing.count(key)){if(const char* p=std::getenv(key))old[key]=p;else missing.insert(key);}
#ifdef _WIN32
    _putenv_s(key,value?value:"");
#else
    if(value)setenv(key,value,1);else unsetenv(key);
#endif
  }
  ~Environment(){for(const auto& [key,value]:old)set(key.c_str(),value.c_str());for(const auto& key:missing){
#ifdef _WIN32
    _putenv_s(key.c_str(),"");
#else
    unsetenv(key.c_str());
#endif
  }}
};
void equivalent(const FocusResult& a,const FocusResult& b,bool samePaths=true){
  check(a.image.linear.width==b.image.linear.width&&a.image.linear.height==b.image.linear.height,"off/auto shape identical");
  check(a.image.linear.data.size()==b.image.linear.data.size()&&std::memcmp(a.image.linear.data.data(),b.image.linear.data.data(),a.image.linear.data.size()*sizeof(float))==0,"off/auto full float pixels bit identical");
  const auto& x=a.report;const auto& y=b.report;
  check(std::tie(x.baseIndex,x.framesUsed,x.canvasWidth,x.canvasHeight,x.maxValue,x.warnings)==std::tie(y.baseIndex,y.framesUsed,y.canvasWidth,y.canvasHeight,y.maxValue,y.warnings),"off/auto critical report identical");
  bool frames=x.frames.size()==y.frames.size();if(frames)for(std::size_t i=0;i<x.frames.size();++i){const auto& p=x.frames[i];const auto& q=y.frames[i];frames&=(!samePaths||p.path==q.path)&&std::tie(p.aligned,p.alignScore,p.shiftPx,p.validFraction)==std::tie(q.aligned,q.alignScore,q.shiftPx,q.validFraction);}check(frames,"off/auto frame report order and alignment identical");
  const auto& p=a.image.meta;const auto& q=b.image.meta;
  check(a.image.sceneReferred==b.image.sceneReferred&&std::tie(p.make,p.model,p.lens,p.iso,p.aperture,p.shutterSeconds,p.timestamp,p.sensorWidth,p.sensorHeight,p.cfa,p.bitsPerSample,p.dngCorrections,p.exposureAnchorTier,p.exposureAnchorEv,p.exposureAnchorConfidence,p.exposureAnchorNote,p.exposureAnchorSource)==std::tie(q.make,q.model,q.lens,q.iso,q.aperture,q.shutterSeconds,q.timestamp,q.sensorWidth,q.sensorHeight,q.cfa,q.bitsPerSample,q.dngCorrections,q.exposureAnchorTier,q.exposureAnchorEv,q.exposureAnchorConfidence,q.exposureAnchorNote,q.exposureAnchorSource),"off/auto base metadata identical");
}
void run(const fs::path& dir){
  fs::create_directories(dir);std::vector<fs::path> files;
  for(int i=0;i<3;++i){Image8 image;image.width=192;image.height=128;image.data.resize(192*128*3);for(int y=0;y<128;++y)for(int x=0;x<192;++x)for(int c=0;c<3;++c)image.data[(y*192+x)*3+c]=static_cast<unsigned char>(30+(x*17+y*13+c*29+(x/64==i?i*11+9:0))%190);const auto path=dir/("frame"+std::to_string(i)+".jpg");check(writeJpeg(image,path).has_value(),"distinct JPEG fixture written");files.push_back(path);}
  Environment env;env.set("DAPPLE_EXPORT_BUDGET_MB","1024");env.set("DAPPLE_MERGE_PREFETCH","off");
  FocusOptions options;options.align=false;
  auto before=mergeutil::framePrefetchStarts();auto serial=mergeFocus(files,options);
  check(serial.has_value(),"serial file merge succeeds");check(mergeutil::framePrefetchStarts()==before,"off file merge starts no speculative decode");
  env.set("DAPPLE_MERGE_PREFETCH",nullptr);before=mergeutil::framePrefetchStarts();auto automatic=mergeFocus(files,options);const auto starts=mergeutil::framePrefetchStarts()-before;
  std::printf("FOCUS_FILE_PREFETCH_STARTS %llu\n",starts);check(automatic.has_value(),"auto file merge succeeds");check(starts>0,"auto production file path really starts prefetch");if(serial&&automatic)equivalent(*serial,*automatic);
  const auto registry=DecoderRegistry::withBuiltins();std::vector<SourceImage> decoded;
  for(const auto& path:files){auto* decoder=registry.find(path);DecodeOptions decode;decode.quality=DecodeQuality::Full;auto frame=decoder->decode(path,decode);check(frame.has_value(),"memory fixture decodes");if(frame)decoded.push_back(std::move(*frame));}
  before=mergeutil::framePrefetchStarts();auto memory=mergeFocusImages(std::move(decoded),options);check(memory.has_value(),"memory merge succeeds");check(mergeutil::framePrefetchStarts()==before,"in-memory merge remains serial");if(serial&&memory)equivalent(*serial,*memory,false);
  env.set("DAPPLE_EXPORT_BUDGET_MB","1");before=mergeutil::framePrefetchStarts();auto low=mergeFocus(files,options);check(low.has_value(),"low-budget file merge succeeds");check(mergeutil::framePrefetchStarts()==before,"low budget falls back without prefetch");if(serial&&low)equivalent(*serial,*low);
  env.set("DAPPLE_EXPORT_BUDGET_MB","1024");
  const auto missing=dir/"missing.jpg";auto bad=files;bad[0]=missing;
  std::string firstError;
  for(const char* mode:{"off","auto"}){env.set("DAPPLE_MERGE_PREFETCH",mode);auto failure=mergeFocus(bad,options);check(!failure,"bad first nonbase input fails");if(!failure){if(firstError.empty())firstError=failure.error().message;else check(failure.error().message==firstError,"prefetch preserves ordered file error");}}
  bad=files;bad[2]=missing;
  for(const char* mode:{"off","auto"}){env.set("DAPPLE_MERGE_PREFETCH",mode);std::atomic<bool> cancel{false};MergeControl ctl;ctl.cancel=&cancel;ctl.progress=[&](float,const char* stage){if(std::strcmp(stage,"align")==0)cancel=true;};auto failure=mergeFocus(bad,options,ctl);check(!failure&&failure.error().message=="cancelled","align-stage cancel wins over later bad input");}
}
}
int main(int argc,char** argv){if(argc!=2){std::fprintf(stderr,"usage: focus-prefetch OUTDIR\n");return 2;}run(argv[1]);std::printf("%d checks, %d failures\n",checks,failures);return failures?1:0;}

