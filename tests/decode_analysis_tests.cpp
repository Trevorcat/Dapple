// Reuse the established synthetic Bayer DNG writer, without copying its TIFF implementation.
#define main decode_analysis_embedded_dng_main
#include "dng_opcode_tests.cpp"
#undef main
#undef CHECK
#include "dapple/merge.h"
#include "dapple/mosaic.h"
#include "src/catalog/exposure_anchor.h"
#include <tuple>
namespace analysis_test {
int checks=0,failures=0;
void check(bool value,const char* message){++checks;if(!value){++failures;std::printf("FAIL %s\n",message);}}
bool equal(float a,float b){return a==b||(std::isnan(a)&&std::isnan(b));}
bool ordinary(const ShotMetadata& a,const ShotMetadata& b){
  bool same=std::tie(a.make,a.model,a.lens,a.timestamp,a.sensorWidth,a.sensorHeight,a.cfa,a.bitsPerSample,a.rawFormat,a.dngCorrections,a.monochrome,a.illuminantSource,a.inCameraLook)==std::tie(b.make,b.model,b.lens,b.timestamp,b.sensorWidth,b.sensorHeight,b.cfa,b.bitsPerSample,b.rawFormat,b.dngCorrections,b.monochrome,b.illuminantSource,b.inCameraLook);
  for(auto pair:{std::pair{a.iso,b.iso},{a.shutterSeconds,b.shutterSeconds},{a.aperture,b.aperture},{a.focalLengthMm,b.focalLengthMm},{a.asShotCct,b.asShotCct}})same&=equal(pair.first,pair.second);
  for(int i=0;i<3;++i)same&=equal(a.asShotWb[i],b.asShotWb[i]);
  for(int i=0;i<2;++i)same&=equal(a.asShotIlluminantXy[i],b.asShotIlluminantXy[i]);
  return same;
}
void unsetAnchor(const ShotMetadata& m){
  check(m.exposureAnchorTier==0,"disabled anchor remains unevaluated");
  check(m.exposureAnchorEv==0&&m.exposureAnchorConfidence==0,"disabled anchor has no result scalar");
  check(m.exposureAnchorNote.empty()&&m.exposureAnchorSource.empty(),"disabled anchor has no analysis result strings");
  check(m.exposureAnchorPreviewEv==0&&m.exposureAnchorStatsEv==0&&!m.exposureAnchorHasDng&&m.exposureAnchorDngEv==0,"disabled anchor has no cached diagnostics");
}
void exercise(const fs::path& path,const char* label){
  auto registry=DecoderRegistry::withBuiltins();const auto* decoder=registry.find(path);
  check(decoder!=nullptr,"fixture decoder available");if(!decoder)return;
  for(auto quality:{DecodeQuality::Full,DecodeQuality::Preview}){
    clearMosaicCache();
    DecodeOptions off;off.quality=quality;off.computeExposureAnchor=false;
    const auto start=embeddedAnchorPreviewCount();
    auto disabled=decoder->decode(path,off);
    const auto attempts=embeddedAnchorPreviewCount()-start;
    std::printf("CASE %s %s disabledAttempts=%llu result=%s\n",label,quality==DecodeQuality::Full?"full":"preview",attempts,disabled?"ok":disabled.error().message.c_str());
    check(disabled.has_value(),"disabled decode succeeds");check(attempts==0,"disabled performs no embedded anchor extraction");if(!disabled)continue;
    if(!std::strcmp(label,"Bayer mosaic"))check(disabled->meta.cfa==CfaKind::Bayer,"synthetic fixture really uses Bayer CFA");
    if(!std::strcmp(label,"non-CFA fallback"))check(disabled->meta.cfa==CfaKind::None,"synthetic fixture really has no CFA");
    unsetAnchor(disabled->meta);
    // Deliberately do not clear caches: disabled decode must not poison a later ordinary decode.
    DecodeOptions on;on.quality=quality;check(on.computeExposureAnchor,"default preserves analysis policy");
    auto enabled=decoder->decode(path,on);check(enabled.has_value(),"default decode after disabled succeeds");if(!enabled)continue;
    check(enabled->meta.exposureAnchorTier>0,"default after disabled computes real anchor");
    check(enabled->linear.width==disabled->linear.width&&enabled->linear.height==disabled->linear.height,"policy preserves geometry");
    check(enabled->linear.data.size()==disabled->linear.data.size()&&std::memcmp(enabled->linear.data.data(),disabled->linear.data.data(),enabled->linear.data.size()*sizeof(float))==0,"policy preserves all float pixels bitwise");
    check(enabled->sceneReferred==disabled->sceneReferred&&ordinary(enabled->meta,disabled->meta),"policy preserves ordinary metadata");
    const auto cachedStart=embeddedAnchorPreviewCount();auto disabledAgain=decoder->decode(path,off);
    check(disabledAgain.has_value(),"disabled decode after enabled succeeds");
    check(embeddedAnchorPreviewCount()==cachedStart,"disabled after enabled does not extract preview");
    if(disabledAgain)unsetAnchor(disabledAgain->meta);
  }
}
bool sameAnchor(const ShotMetadata& a,const ShotMetadata& b){
  return a.exposureAnchorTier==b.exposureAnchorTier&&a.exposureAnchorEv==b.exposureAnchorEv&&
    a.exposureAnchorConfidence==b.exposureAnchorConfidence&&a.exposureAnchorNote==b.exposureAnchorNote&&
    a.exposureAnchorSource==b.exposureAnchorSource&&a.exposureAnchorPreviewEv==b.exposureAnchorPreviewEv&&
    a.exposureAnchorStatsEv==b.exposureAnchorStatsEv&&a.exposureAnchorDngEv==b.exposureAnchorDngEv&&
    a.exposureAnchorHasDng==b.exposureAnchorHasDng;
}
void mergePolicy(const fs::path& path){
  const auto registry=DecoderRegistry::withBuiltins();const auto* decoder=registry.find(path);
  check(decoder!=nullptr,"merge policy fixture decoder available");if(!decoder)return;
  DecodeOptions ordinaryOptions;ordinaryOptions.quality=DecodeQuality::Full;
  clearMosaicCache();auto reference=decoder->decode(path,ordinaryOptions);
  check(reference.has_value(),"merge policy default base reference decodes");if(!reference)return;
  check(reference->meta.exposureAnchorTier>0,"merge policy reference anchor is evaluated");
  // Deliberate repeated path: this no-CFA branch has no cross-decode anchor cache.
  // It tests metadata policy, not throughput or multi-scene fusion quality.
  const std::vector<fs::path> files(3,path);
  for(const int base:{-1,0,2})for(const bool focus:{false,true}){
    clearMosaicCache();const auto start=embeddedAnchorPreviewCount();
    if(focus){
      FocusOptions options;options.align=false;options.baseIndex=base;
      auto result=mergeFocus(files,options);const auto attempts=embeddedAnchorPreviewCount()-start;
      std::printf("MERGE_POLICY focus base=%d attempts=%llu result=%s\n",base,attempts,result?"ok":result.error().message.c_str());
      check(result.has_value(),"focus metadata-policy merge succeeds");
      check(attempts==1,"focus computes anchor only for actual base");
      if(result){check(result->report.baseIndex==(base<0?1:base),"focus chooses actual requested/default base");check(result->image.meta.exposureAnchorTier>0&&sameAnchor(result->image.meta,reference->meta),"focus retains default-decoded base anchor");}
    }else{
      HdrOptions options;options.align=false;options.deghost=Deghost::Off;options.baseIndex=base;
      auto result=mergeHdr(files,options);const auto attempts=embeddedAnchorPreviewCount()-start;
      std::printf("MERGE_POLICY hdr base=%d attempts=%llu result=%s\n",base,attempts,result?"ok":result.error().message.c_str());
      check(result.has_value(),"HDR metadata-policy merge succeeds");
      check(attempts==1,"HDR computes anchor only for actual base");
      if(result){check(result->report.baseIndex==(base<0?1:base),"HDR chooses actual requested/default base");check(result->image.meta.exposureAnchorTier>0&&sameAnchor(result->image.meta,reference->meta),"HDR retains default-decoded base anchor");}
    }
  }
}
void regionPolicy(const fs::path& path){
  const auto registry=DecoderRegistry::withBuiltins();const auto* decoder=registry.find(path);
  check(decoder!=nullptr,"region fixture decoder available");if(!decoder)return;
  clearMosaicCache();DecodeOptions on;on.quality=DecodeQuality::Full;
  auto full=decoder->decode(path,on);check(full.has_value(),"region full default warmup succeeds");if(!full)return;
  auto expected=decodeRawRegion(path,32,24,128,96,on);check(expected.has_value(),"synthetic Bayer supports default region");if(!expected)return;
  DecodeOptions off=on;off.computeExposureAnchor=false;
  const auto before=embeddedAnchorPreviewCount();auto disabled=decodeRawRegion(path,32,24,128,96,off);
  check(disabled.has_value(),"disabled region succeeds after full anchor cached");check(embeddedAnchorPreviewCount()==before,"disabled cached region does not extract preview");
  if(disabled){unsetAnchor(disabled->meta);check(expected->linear.data==disabled->linear.data,"region policy preserves all RGB values");check(ordinary(expected->meta,disabled->meta),"region policy preserves ordinary metadata");}
  clearMosaicCache();const auto freshBefore=embeddedAnchorPreviewCount();auto fresh=decodeRawRegion(path,32,24,128,96,off);
  check(fresh.has_value(),"disabled uncached region succeeds");check(embeddedAnchorPreviewCount()==freshBefore,"disabled uncached region does not extract preview");if(fresh)unsetAnchor(fresh->meta);
  auto later=decodeRawRegion(path,32,24,128,96,on);check(later.has_value(),"default region after disabled succeeds");
  if(later)check(later->meta.exposureAnchorTier>0&&sameAnchor(later->meta,full->meta),"disabled region does not poison later default anchor");
}
void fixtures(const fs::path& dir){
  fs::create_directories(dir);constexpr int w=256,h=192;
  std::vector<std::uint16_t> pixels(w*h);
  for(int y=0;y<h;++y)for(int x=0;x<w;++x)pixels[y*w+x]=std::uint16_t(160+((x*19+y*13)%2500));
  const auto bayer=dir/"bayer.dng";g_color.baselineEv=.7;writeDng(bayer,w,h,1,false,{},{},pixels);g_color=DngColor{};
  SourceImage src;src.linear=ImageF(w,h);src.sceneReferred=true;src.meta.make="Synthetic";src.meta.model="Analysis";
  for(int y=0;y<h;++y)for(int x=0;x<w;++x)for(int c=0;c<3;++c)src.linear.row(y)[x*3+c]=.04f+.3f*((x*19+y*13+c*17)%251)/251.f;
  const auto linear=dir/"linear.dng";check(writeLinearDng(src,linear).has_value(),"linear fixture written");
  // Clear only the unique-camera merge marker, keeping the proven writer's tags/pixels.
  std::ifstream input(linear,std::ios::binary);std::vector<char> bytes((std::istreambuf_iterator<char>(input)),{});input.close();
  const std::string marker="Dapple Linear Merge";const auto pos=std::search(bytes.begin(),bytes.end(),marker.begin(),marker.end());
  check(pos!=bytes.end(),"linear fixture marker found");if(pos!=bytes.end()){std::fill(pos,pos+marker.size(),' ');std::memcpy(&*pos,"Analysis Fixture",16);}
  std::ofstream output(linear,std::ios::binary|std::ios::trunc);output.write(bytes.data(),bytes.size());output.close();
  Image8 preview;preview.width=w;preview.height=h;preview.data.resize(w*h*3);
  for(std::size_t i=0;i<preview.data.size();++i)preview.data[i]=static_cast<std::uint8_t>(40+(i*17)%170);
  const auto jpeg=dir/"anchor.jpg";check(writeJpeg(preview,jpeg).has_value(),"embedded JPEG fixture written");
  std::string error;check(embedDngThumbnailFile(bayer,jpeg,&error),"Bayer embedded preview attached");check(embedDngThumbnailFile(linear,jpeg,&error),"linear embedded preview attached");
  exercise(bayer,"Bayer mosaic");exercise(linear,"non-CFA fallback");
  mergePolicy(linear);
  regionPolicy(bayer);
}
}
int main(int argc,char** argv){
  using namespace analysis_test;
  if(argc<2){std::fprintf(stderr,"usage: decode-analysis OUTDIR [optional external Sony RAW]\n");return 2;}
#ifdef _WIN32
  _putenv_s("DAPPLE_ANCHOR","on");_putenv_s("DAPPLE_NO_ASYNC_PREVIEW","");
#else
  setenv("DAPPLE_ANCHOR","on",1);unsetenv("DAPPLE_NO_ASYNC_PREVIEW");unsetenv("DAPPLE_DEMOSAIC");
#endif
  fixtures(argv[1]);if(argc>2)exercise(fs::path(argv[2]),"external RAW");
  std::printf("LIMITATIONS JXL fixture coverage pending; Full/Preview Bayer/no-CFA and Bayer region covered.\n%d checks, %d failures\n",checks,failures);
  return failures?1:0;
}




