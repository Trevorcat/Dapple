// Reuse the previously passing portrait fixture math; do not load owner/sample RAWs.
#define main pano_cache_embedded_merge_main
#include "merge_tests.cpp"
#undef main
#undef CHECK
#include "src/merge/pano_cache_internal.h"
namespace pano_cache_test {
int checks=0,failures=0;
void check(bool value,const char* message){++checks;if(!value){++failures;std::printf("FAIL %s\n",message);}}
struct Env {
  std::map<std::string,std::string> old;std::set<std::string> missing;
  void set(const char* key,const char* value){if(!old.count(key)&&!missing.count(key)){if(const char* v=std::getenv(key))old[key]=v;else missing.insert(key);}
#ifdef _WIN32
    _putenv_s(key,value?value:"");
#else
    if(value)setenv(key,value,1);else unsetenv(key);
#endif
  }
  ~Env(){for(const auto& [key,value]:old)set(key.c_str(),value.c_str());for(const auto& key:missing){
#ifdef _WIN32
    _putenv_s(key.c_str(),"");
#else
    unsetenv(key.c_str());
#endif
  }}
};
using Bytes=std::vector<unsigned char>;
template<class T>void put(Bytes& b,const T& value){const auto* p=reinterpret_cast<const unsigned char*>(&value);b.insert(b.end(),p,p+sizeof(T));}
void text(Bytes& b,const std::string& value){put(b,std::uint64_t(value.size()));b.insert(b.end(),value.begin(),value.end());}
Bytes critical(const PanoResult& result){
  Bytes b;put(b,result.image.linear.width);put(b,result.image.linear.height);put(b,result.image.sceneReferred);
  const auto& m=result.image.meta;for(const auto* s:{&m.make,&m.model,&m.lens,&m.rawFormat,&m.dngCorrections,&m.exposureAnchorNote,&m.exposureAnchorSource,&m.illuminantSource,&m.inCameraLook})text(b,*s);
  put(b,m.iso);put(b,m.shutterSeconds);put(b,m.aperture);put(b,m.focalLengthMm);put(b,m.timestamp);put(b,m.sensorWidth);put(b,m.sensorHeight);put(b,m.cfa);put(b,m.bitsPerSample);put(b,m.monochrome);
  for(float v:m.asShotWb)put(b,v);for(float v:m.asShotIlluminantXy)put(b,v);put(b,m.asShotCct);
  put(b,m.exposureAnchorTier);put(b,m.exposureAnchorEv);put(b,m.exposureAnchorConfidence);put(b,m.exposureAnchorPreviewEv);put(b,m.exposureAnchorStatsEv);put(b,m.exposureAnchorDngEv);put(b,m.exposureAnchorHasDng);
  const auto& r=result.report;put(b,r.projection);put(b,r.framesUsed);put(b,r.canvasWidth);put(b,r.canvasHeight);put(b,r.cropX);put(b,r.cropY);put(b,r.validFraction);
  put(b,std::uint64_t(r.usedIndices.size()));for(int i:r.usedIndices)put(b,i);
  put(b,std::uint64_t(r.warnings.size()));for(const auto& s:r.warnings)text(b,s);
  put(b,std::uint64_t(r.frames.size()));for(const auto& f:r.frames){put(b,f.focalPx);put(b,f.yawDeg);put(b,f.pitchDeg);put(b,f.rollDeg);put(b,f.inliers);}
  // File paths are checked separately against usedIndices; memory inputs have no path.
  return b;
}
struct Snapshot{Bytes fields;std::vector<float> pixels;};
void write(const fs::path& path,const PanoResult& result){
  const auto fields=critical(result);const auto& pixels=result.image.linear.data;
  std::ofstream out(path,std::ios::binary|std::ios::trunc);const std::uint64_t magic=0x50414e4f43414331ull,n=fields.size(),p=pixels.size();
  out.write(reinterpret_cast<const char*>(&magic),8);out.write(reinterpret_cast<const char*>(&n),8);out.write(reinterpret_cast<const char*>(fields.data()),n);out.write(reinterpret_cast<const char*>(&p),8);out.write(reinterpret_cast<const char*>(pixels.data()),p*sizeof(float));check(bool(out),"full float reference written");
}
Snapshot read(const fs::path& path){
  Snapshot result;std::ifstream in(path,std::ios::binary);std::uint64_t magic=0,n=0,p=0;in.read(reinterpret_cast<char*>(&magic),8);in.read(reinterpret_cast<char*>(&n),8);
  check(bool(in)&&magic==0x50414e4f43414331ull&&n<1024*1024,"reference header valid");if(!in||magic!=0x50414e4f43414331ull||n>=1024*1024)return result;
  result.fields.resize(n);in.read(reinterpret_cast<char*>(result.fields.data()),n);in.read(reinterpret_cast<char*>(&p),8);check(bool(in)&&p<200000000,"reference pixel count valid");if(!in||p>=200000000)return result;
  result.pixels.resize(p);in.read(reinterpret_cast<char*>(result.pixels.data()),p*sizeof(float));check(bool(in)&&in.peek()==std::char_traits<char>::eof(),"reference read complete");return result;
}
void compare(const Snapshot& expected,const PanoResult& actual,const char* mode){
  check(expected.fields==critical(actual),"critical report and all base metadata exactly equal reference");
  check(expected.pixels.size()==actual.image.linear.data.size(),"reference RGB size equal");if(expected.pixels.size()!=actual.image.linear.data.size())return;
  std::size_t changed=0;double maxAbs=0,rms=0;bool finite=true;
  for(std::size_t i=0;i<expected.pixels.size();++i){const float a=expected.pixels[i],b=actual.image.linear.data[i];finite&=std::isfinite(a)&&std::isfinite(b);changed+=std::memcmp(&a,&b,sizeof(float))!=0;const double d=double(a)-b;maxAbs=std::max(maxAbs,std::abs(d));rms+=d*d;}
  std::printf("PANO_REFERENCE %s changed=%zu maxAbs=%.17g rms=%.17g pixels=%zu\n",mode,changed,maxAbs,std::sqrt(rms/expected.pixels.size()),expected.pixels.size());
  check(finite,"all reference and output floats finite");check(changed==0,"full float RGB reference bit identical");
}
std::vector<fs::path> paths(const fs::path& dir){std::vector<fs::path> result;for(int i=0;i<3;++i)result.push_back(dir/("portrait"+std::to_string(i)+".jpg"));return result;}
void fixtures(const fs::path& dir){
  fs::create_directories(dir);
  // Exact procedural world rotation and the three-camera case from testPanoPortrait.
  ImageF scene=proceduralScene(3900,5200),world(scene.height,scene.width);
  for(int y=0;y<scene.height;++y)for(int x=0;x<scene.width;++x)std::copy_n(scene.row(y)+3*x,3,world.row(scene.width-1-x)+3*y);
  scene=ImageF();const auto pc=makePanoCase(world,1000,1500,30,{{-4,.3,.3},{4,-.6,-.5},{12,.4,.6}},true);
  const auto files=paths(dir);for(int i=0;i<3;++i){saveGamma(pc.frames[i].linear,files[i],1.f,1500);check(fs::exists(files[i]),"known portrait fixture JPEG written");}
}
Result<PanoResult> stitch(const std::vector<fs::path>& files){PanoOptions options;options.crop=true;options.projection=PanoProjection::Cylindrical;cv::setRNGSeed(20261129);return stitchPanorama(files,options);}
void filePaths(const PanoResult& result,const std::vector<fs::path>& files){bool same=result.report.frames.size()==result.report.usedIndices.size();if(same)for(std::size_t j=0;j<result.report.frames.size();++j)same&=result.report.frames[j].path==pathToUtf8(files.at(std::size_t(result.report.usedIndices[j])));check(same,"file report paths follow actual used source indices");}
void run(const fs::path& dir,const char* mode,const fs::path& reference){
  Env env;env.set("DAPPLE_PANO_CACHE","off");env.set("DAPPLE_EXPORT_BUDGET_MB","2048");
  const auto files=paths(dir);
  if(!std::strcmp(mode,"write")){fixtures(dir);auto result=stitch(files);check(result.has_value(),"old-engine successful portrait fixture");if(result){filePaths(*result,files);write(reference,*result);}return;}
  const auto expected=read(reference);if(expected.pixels.empty())return;
  auto before=panoCacheStats();auto off=stitch(files);auto after=panoCacheStats();check(off.has_value(),"cache-off baseline succeeds");check(after.reloads==before.reloads&&after.evictions==before.evictions,"cache-off retains original inputs without reload");if(off){filePaths(*off,files);compare(expected,*off,"off");}
  env.set("DAPPLE_PANO_CACHE","auto");before=panoCacheStats();auto high=stitch(files);after=panoCacheStats();check(high.has_value(),"high budget auto succeeds");check(after.reloads==before.reloads&&after.evictions==before.evictions,"high budget avoids unnecessary eviction/reload");if(high){filePaths(*high,files);compare(expected,*high,"high-auto");}
  env.set("DAPPLE_EXPORT_BUDGET_MB","1");before=panoCacheStats();auto low=stitch(files);after=panoCacheStats();check(low.has_value(),"low budget auto still succeeds at original quality");check(after.evictions>before.evictions,"low budget actually evicts original RGB allocations");check(after.reloads>before.reloads,"low budget actually reloads evicted original inputs");
  check(after.featureProxyHits>before.featureProxyHits,"evicted originals provide exact registration proxies");
  check(after.seamProxyHits>before.seamProxyHits,"equal-size evicted originals provide exact seam proxies");
  check(after.reloads-before.reloads<=files.size(),"only compose reloads full originals at most once per input");if(low){filePaths(*low,files);compare(expected,*low,"low-auto");}
  const auto registry=DecoderRegistry::withBuiltins();std::vector<SourceImage> decoded;for(const auto& path:files){auto* decoder=registry.find(path);auto image=decoder->decode(path,DecodeOptions{DecodeQuality::Full});check(image.has_value(),"actual file input decoded for memory path");if(image)decoded.push_back(std::move(*image));}
  PanoOptions options;options.crop=true;options.projection=PanoProjection::Cylindrical;before=panoCacheStats();cv::setRNGSeed(20261129);auto memory=stitchPanoramaImages(std::move(decoded),options);after=panoCacheStats();check(memory.has_value(),"memory path succeeds under low cache budget");check(after.reloads==before.reloads&&after.evictions==before.evictions,"memory inputs are never evicted/reloaded");if(memory)compare(expected,*memory,"in-memory");
}
void edgeStats(const char* name,PanoCacheStats before,PanoCacheStats after){
  std::printf("PANO_EDGE %s evictions=%llu reloads=%llu featureHits=%llu seamHits=%llu\n",name,
    static_cast<unsigned long long>(after.evictions-before.evictions),static_cast<unsigned long long>(after.reloads-before.reloads),
    static_cast<unsigned long long>(after.featureProxyHits-before.featureProxyHits),static_cast<unsigned long long>(after.seamProxyHits-before.seamProxyHits));
}
Image8 resized(const Image8& source,int width,int height){
  cv::Mat input(source.height,source.width,CV_8UC3,const_cast<unsigned char*>(source.data.data())),output;
  cv::resize(input,output,cv::Size(width,height),0,0,cv::INTER_LINEAR_EXACT);
  Image8 result;result.width=width;result.height=height;result.data.resize(std::size_t(width)*height*3);
  for(int y=0;y<height;++y)std::copy_n(output.ptr<unsigned char>(y),width*3,result.data.data()+std::size_t(y)*width*3);
  return result;
}
std::vector<fs::path> mixedFixtures(const fs::path& dir,const std::vector<fs::path>& original){
  fs::create_directories(dir);std::vector<fs::path> files;const int widths[]={800,1000,1200},heights[]={1200,1500,1800};
  for(int i=0;i<3;++i){auto source=loadReferenceJpeg(original[i]);check(source.has_value(),"mixed-size source JPEG decodes");if(!source)continue;const auto path=dir/("mixed"+std::to_string(i)+".jpg");check(writeJpeg(resized(*source,widths[i],heights[i]),path).has_value(),"mixed-size equal-FOV JPEG written");files.push_back(path);}
  return files;
}
std::vector<fs::path> rotatedFixtures(const fs::path& dir,const std::vector<fs::path>& original){
  fs::create_directories(dir);std::vector<fs::path> files;
  for(int i=0;i<3;++i){
    auto source=loadReferenceJpeg(original[i]);check(source.has_value(),"EXIF source decodes");if(!source)continue;
    cv::Mat upright(source->height,source->width,CV_8UC3,source->data.data()),stored;cv::rotate(upright,stored,cv::ROTATE_90_COUNTERCLOCKWISE);
    Image8 pixels;pixels.width=stored.cols;pixels.height=stored.rows;pixels.data.resize(stored.total()*3);for(int y=0;y<stored.rows;++y)std::copy_n(stored.ptr<unsigned char>(y),stored.cols*3,pixels.data.data()+std::size_t(y)*stored.cols*3);
    const auto path=dir/("tag6_"+std::to_string(i)+".jpg");check(writeJpeg(pixels,path).has_value(),"rotated stored-pixel JPEG written");
    ExportMeta metadata;metadata.width=pixels.width;metadata.height=pixels.height;auto app1=buildExifSegment(metadata);
    // Patch the existing writer's known little-endian IFD0 SHORT Orientation 1 to 6.
    auto u16=[&](std::size_t p){return unsigned(app1.at(p))|(unsigned(app1.at(p+1))<<8);};
    auto u32=[&](std::size_t p){return std::uint32_t(u16(p))|(std::uint32_t(u16(p+2))<<16);};
    check(app1.size()>18&&app1[10]=='I'&&app1[11]=='I',"EXIF fixture writer is little endian");
    const std::size_t ifd=10+u32(14);bool tagged=false;
    for(unsigned n=0;n<u16(ifd);++n){const auto p=ifd+2+12*n;if(p+12>app1.size())break;if(u16(p)==0x112&&u16(p+2)==3&&u32(p+4)==1){app1[p+8]=6;app1[p+9]=0;tagged=true;break;}}
    check(tagged,"real EXIF Orientation=6 tag set");auto bytes=readFile(path);check(bytes.has_value(),"stored JPEG read for APP1");if(!bytes)continue;
    {std::ofstream out(path,std::ios::binary|std::ios::trunc);out.write(reinterpret_cast<const char*>(bytes->data()),2);out.write(reinterpret_cast<const char*>(app1.data()),app1.size());out.write(reinterpret_cast<const char*>(bytes->data()+2),bytes->size()-2);check(bool(out),"EXIF JPEG saved");}
    const auto registry=DecoderRegistry::withBuiltins();const auto* decoder=registry.find(path);auto decoded=decoder->decode(path,DecodeOptions{DecodeQuality::Full});check(decoded.has_value(),"tag6 native decode succeeds");if(decoded)check(pixels.width==1500&&pixels.height==1000&&decoded->linear.width==1000&&decoded->linear.height==1500,"landscape stored pixels decode as actual upright portrait");files.push_back(path);
  }
  return files;
}
void edgePair(const char* name,const std::vector<fs::path>& files,bool droppedFirst){
  Env env;env.set("DAPPLE_PANO_CACHE","off");env.set("DAPPLE_EXPORT_BUDGET_MB","2048");
  auto off=stitch(files);std::printf("PANO_EDGE_BASELINE %s result=%s\n",name,off?"ok":off.error().message.c_str());check(off.has_value(),"edge fixture old/off engine stitches successfully");if(!off)return;
  filePaths(*off,files);std::printf("PANO_EDGE_USED %s",name);for(int i:off->report.usedIndices)std::printf(" %d",i);std::printf("\n");
  if(droppedFirst){check(!off->report.usedIndices.empty()&&std::find(off->report.usedIndices.begin(),off->report.usedIndices.end(),0)==off->report.usedIndices.end(),"unmatched first input is really excluded");if(!off->report.usedIndices.empty()){const auto reg=DecoderRegistry::withBuiltins();const auto& first=files[std::size_t(off->report.usedIndices.front())];auto actual=reg.find(first)->decode(first,DecodeOptions{DecodeQuality::Full});check(actual&&actual->linear.width*actual->linear.height!=640*640,"first kept actual pixels differ from records[0] candidate seam scale");}}
  const Snapshot expected{critical(*off),off->image.linear.data};env.set("DAPPLE_PANO_CACHE","auto");env.set("DAPPLE_EXPORT_BUDGET_MB","1");const auto before=panoCacheStats();auto automatic=stitch(files);const auto after=panoCacheStats();edgeStats(name,before,after);
  check(automatic.has_value(),"edge low-auto stitches successfully");if(!automatic){std::printf("PANO_EDGE_ERROR %s\n",automatic.error().message.c_str());return;}filePaths(*automatic,files);compare(expected,*automatic,name);
  check(after.evictions>before.evictions&&after.reloads>before.reloads,"edge actually evicts and reloads full RGB");
  if(droppedFirst)check(after.seamProxyHits==before.seamProxyHits,"mismatched seam scale uses original float fallback, never cached proxy");
}
struct RestoreFixture{
  fs::path path;std::vector<unsigned char> bytes;fs::file_time_type time;bool restored=false;
  explicit RestoreFixture(const fs::path& p):path(p){auto value=readFile(path);if(value)bytes=std::move(*value);time=fs::last_write_time(path);}
  void restore() noexcept{if(restored)return;try{std::ofstream out(path,std::ios::binary|std::ios::trunc);out.write(reinterpret_cast<const char*>(bytes.data()),bytes.size());out.close();std::error_code ec;fs::last_write_time(path,time,ec);check(bool(out)&&!ec,"mutated fixture restored");restored=true;}catch(...){check(false,"fixture restore unexpectedly failed");}}
  ~RestoreFixture(){restore();}
};
void edgeControl(const std::vector<fs::path>& files){
  Env env;env.set("DAPPLE_PANO_CACHE","off");env.set("DAPPLE_EXPORT_BUDGET_MB","2048");auto baseline=stitch(files);check(baseline.has_value(),"control fixture off baseline succeeds");if(!baseline||baseline->report.usedIndices.empty())return;
  const auto target=files[std::size_t(baseline->report.usedIndices.front())];env.set("DAPPLE_PANO_CACHE","auto");env.set("DAPPLE_EXPORT_BUDGET_MB","1");
  for(const char* stage:{"features","blend"}){
    std::atomic<bool> cancelled{false};bool saw=false;std::uint64_t atCancel=0;MergeControl control;control.cancel=&cancelled;control.progress=[&](float,const char* current){if(!saw&&!std::strcmp(stage,current)){saw=true;atCancel=panoCacheStats().reloads;cancelled=true;}};
    PanoOptions options;options.crop=true;options.projection=PanoProjection::Cylindrical;const auto before=panoCacheStats();cv::setRNGSeed(20261129);auto result=stitchPanorama(files,options,control);const auto after=panoCacheStats();edgeStats(stage,before,after);check(saw,"requested cancellation stage callback occurred");check(!result&&result.error().message=="cancelled","stage cancellation returns precise cancelled");check(after.reloads==atCancel,"no new reload after cancellation callback");
  }
  for(bool replace:{false,true}){
    RestoreFixture restore(target);bool acted=false;MergeControl control;
    control.progress=[&](float,const char* stage){if(!acted&&!std::strcmp(stage,"features")){acted=true;if(replace){Image8 image;image.width=1000;image.height=1500;image.data.assign(1000*1500*3,180);check(writeJpeg(image,target).has_value(),"replacement JPEG written after all initial loads");}else{std::error_code ec;check(fs::remove(target,ec)&&!ec,"fixture deleted after all initial loads");}}};
    PanoOptions options;options.crop=true;options.projection=PanoProjection::Cylindrical;const auto before=panoCacheStats();cv::setRNGSeed(20261129);auto result=stitchPanorama(files,options,control);const auto after=panoCacheStats();edgeStats(replace?"replace":"delete",before,after);check(acted,"source mutation callback executed");std::printf("PANO_EDGE_MUTATION %s result=%s\n",replace?"replace":"delete",result?"unexpected success":result.error().message.c_str());check(!result&&result.error().message.find("Panorama source changed or is unavailable:")==0,"proxy cannot conceal changed/deleted original before compose output");restore.restore();auto bytes=readFile(target);check(bytes&&*bytes==restore.bytes,"restored fixture bytes are exact");
  }
}
void edge(const fs::path& dir){
  check(!fs::exists(dir),"edge mode requires a fresh isolated output directory");if(fs::exists(dir))return;fs::create_directories(dir);const auto sourceDir=dir/"source";fixtures(sourceDir);const auto original=paths(sourceDir);
  const auto mixed=mixedFixtures(dir/"mixed",original);check(mixed.size()==3,"mixed fixture has three prepared inputs");if(mixed.size()==3){edgePair("mixed",mixed,false);const auto junk=dir/"junk640.jpg";Image8 image;image.width=640;image.height=640;image.data.assign(640*640*3,115);check(writeJpeg(image,junk).has_value(),"unmatched square first JPEG written");auto dropped=mixed;dropped.insert(dropped.begin(),junk);edgePair("drop-first-mixed",dropped,true);}
  const auto rotated=rotatedFixtures(dir/"exif",original);check(rotated.size()==3,"EXIF fixture has three prepared inputs");if(rotated.size()==3)edgePair("exif-tag6",rotated,false);
  edgeControl(original);
}

void edgeSelf(const fs::path& artifactRoot){
  std::error_code error;fs::create_directories(artifactRoot,error);check(!error,"edge artifact root available");if(error)return;
  for(int attempt=0;attempt<100;++attempt){
    const auto stamp=std::chrono::steady_clock::now().time_since_epoch().count();
    const auto child=artifactRoot/("pano-edge-"+std::to_string(stamp)+"-"+std::to_string(attempt));
    error.clear();if(fs::create_directory(child,error)){
      std::printf("PANO_EDGE_ARTIFACT %s\n",pathToUtf8(child).c_str());edge(child/"case");return;
    }
    if(error&&error!=std::errc::file_exists){check(false,"unique edge artifact directory could not be created");return;}
  }
  check(false,"unique edge artifact directory attempts exhausted");
}
}
int main(int argc,char** argv){if(argc!=4){std::fprintf(stderr,"usage: pano-cache OUTDIR write|read|self|edge|edge-self REFERENCE_OR_DASH\n");return 2;}using namespace pano_cache_test;if(!std::strcmp(argv[2],"edge-self")){edgeSelf(argv[1]);}else if(!std::strcmp(argv[2],"edge")){edge(argv[1]);}else if(!std::strcmp(argv[2],"self")){run(argv[1],"write",argv[3]);run(argv[1],"read",argv[3]);}else if(!std::strcmp(argv[2],"write")||!std::strcmp(argv[2],"read"))run(argv[1],argv[2],argv[3]);else return 2;std::printf("LIMITATIONS optional proxy allocation-failure fallback is source-reviewed only; edge cases require edge mode; legacy pano synthetic thresholds unchanged.\n%d checks, %d failures\n",checks,failures);return failures?1:0;}



