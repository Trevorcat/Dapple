// Static-core regression. No CAPI/shared-library singleton mixing or real photos.
#include "dapple/merge.h"
#include <opencv2/imgproc.hpp>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <filesystem>
#include <chrono>
#include <new>
#include <random>
#include <vector>
namespace allocation {
std::atomic<bool> active{false};
std::atomic<std::size_t> size{0}, count{0};
void* get(std::size_t n) {
  if (active.load(std::memory_order_relaxed) && n == size.load(std::memory_order_relaxed)) ++count;
  if (void* p = std::malloc(n ? n : 1)) return p;
  throw std::bad_alloc();
}
}
void* operator new(std::size_t n) { return allocation::get(n); }
void* operator new[](std::size_t n) { return allocation::get(n); }
void operator delete(void* p) noexcept { std::free(p); }
void operator delete[](void* p) noexcept { std::free(p); }
void operator delete(void* p, std::size_t) noexcept { std::free(p); }
void operator delete[](void* p, std::size_t) noexcept { std::free(p); }
namespace {
using namespace dapple;
int checks=0, failures=0;
void check(bool ok, const char* what) { ++checks; if (!ok) { ++failures; std::printf("FAIL %s\n",what); } }
std::vector<SourceImage> fixture(int w,int h,bool uniform=false) {
  ImageF sharp(w,h);
  std::mt19937 random(20261129);
  for(int y=0;y<h;++y) for(int x=0;x<w;++x) {
    const float texture = float(random()%1000)/1000.f;
    for(int c=0;c<3;++c) sharp.row(y)[x*3+c] = uniform ? .4f : -.2f+c*.8f+texture*.25f+((x/3+y/3)%2)*.3f;
  }
  cv::Mat pixels(h,w,CV_32FC3,sharp.data.data()), blur;
  cv::GaussianBlur(pixels,blur,cv::Size(0,0),2);
  std::vector<SourceImage> frames(3);
  for(int i=0;i<3;++i) {
    frames[i].linear=sharp; frames[i].sceneReferred=true;
    frames[i].meta.make="Synthetic"; frames[i].meta.model="Pyramid reference";
    for(int y=0;y<h;++y) for(int x=0;x<w;++x) if(x*3/w!=i)
      std::memcpy(frames[i].linear.row(y)+x*3,blur.ptr<float>(y)+x*3,3*sizeof(float));
  }
  return frames;
}
void allocations() {
  const int w=401,h=307;
  auto frames=fixture(w,h);
  allocation::size=std::size_t(w)*h*3*sizeof(float); allocation::count=0;
  bool began=false,ended=false;
  MergeControl ctl;
  ctl.progress=[&](float fraction,const char* stage) {
    if(!began && !std::strcmp(stage,"merge") && fraction==.08f) {began=true;allocation::active=true;}
    else if(began && !ended && !std::strcmp(stage,"load")) {allocation::active=false;ended=true;}
  };
  FocusOptions options; options.align=false;
  auto result=mergeFocusImages(std::move(frames),options,ctl);
  allocation::active=false;
  std::printf("BASE_RGB_VECTOR_ALLOCATIONS %zu bytes=%zu\n",allocation::count.load(),allocation::size.load());
  check(result.has_value(),"allocation fixture merges");
  check(began&&ended,"observed exact base-accumulation stage interval");
  check(allocation::count==0,"base accumulation allocates no full RGB std::vector copy");
}
// Explicit field serialization excludes padding and nondeterministic durations.
using Bytes=std::vector<unsigned char>;
template<class T> void put(Bytes& b,const T& value) { const auto* p=reinterpret_cast<const unsigned char*>(&value);b.insert(b.end(),p,p+sizeof(T)); }
void text(Bytes& b,const std::string& s) { put(b,std::uint64_t(s.size()));b.insert(b.end(),s.begin(),s.end()); }
Bytes metadata(const FocusResult& r) {
  Bytes b; put(b,r.image.linear.width);put(b,r.image.linear.height);put(b,r.image.sceneReferred);
  text(b,r.image.meta.make);text(b,r.image.meta.model);
  const auto& p=r.report;put(b,p.baseIndex);put(b,p.framesUsed);put(b,p.canvasWidth);put(b,p.canvasHeight);put(b,p.maxValue);
  put(b,std::uint64_t(p.frames.size()));
  for(const auto& f:p.frames) {text(b,f.path);put(b,f.aligned);put(b,f.alignScore);put(b,f.shiftPx);put(b,f.validFraction);}
  put(b,std::uint64_t(p.warnings.size()));for(const auto& s:p.warnings)text(b,s);
  return b;
}
void reference(const char* path,bool write) {
  std::fstream file(path, std::ios::binary | (write ? std::ios::out|std::ios::trunc : std::ios::in));
  check(bool(file),"reference file opened");if(!file)return;
  const int sizes[][2]={{129,97},{64,33},{7,5},{257,193},{65,49}};
  for(int i=0;i<5;++i) {
    FocusOptions options;options.align=false;
    auto result=mergeFocusImages(fixture(sizes[i][0],sizes[i][1],i==4),options);
    check(result.has_value(),"reference fixture merges");if(!result)return;
    const auto header=metadata(*result); const auto& rgb=result->image.linear.data;
    check(result->image.linear.width==sizes[i][0]&&result->image.linear.height==sizes[i][1],"canvas unchanged");
    bool signedRgb=false,headroom=false; for(float v:rgb){signedRgb|=v<0;headroom|=v>1;}
    if(i!=4){check(signedRgb,"negative wide-gamut RGB retained");check(headroom,"linear headroom retained");}
    if(write) {
      const std::uint64_t n=header.size(),p=rgb.size();file.write(reinterpret_cast<const char*>(&n),sizeof(n));file.write(reinterpret_cast<const char*>(header.data()),n);
      file.write(reinterpret_cast<const char*>(&p),sizeof(p));file.write(reinterpret_cast<const char*>(rgb.data()),p*sizeof(float));
    } else {
      std::uint64_t n=0,p=0;file.read(reinterpret_cast<char*>(&n),sizeof(n));
      check(n==header.size(),"reference metadata size identical");if(n!=header.size())return;
      Bytes old(n);file.read(reinterpret_cast<char*>(old.data()),n);check(old==header,"critical reports and source metadata identical");
      file.read(reinterpret_cast<char*>(&p),sizeof(p));check(p==rgb.size(),"reference RGB size identical");if(p!=rgb.size())return;
      std::vector<float> before(p);file.read(reinterpret_cast<char*>(before.data()),p*sizeof(float));
      double maxAbs=0,rms=0;std::size_t changed=0;bool finite=true;
      for(std::size_t j=0;j<p;++j){finite &= std::isfinite(before[j])&&std::isfinite(rgb[j]);const double d=double(before[j])-rgb[j];maxAbs=std::max(maxAbs,std::fabs(d));rms+=d*d;changed+=std::memcmp(&before[j],&rgb[j],sizeof(float))!=0;}
      std::printf("REFERENCE %dx%d changed=%zu maxAbs=%.17g rms=%.17g\n",sizes[i][0],sizes[i][1],changed,maxAbs,std::sqrt(rms/p));
      check(finite,"all reference/output floats finite");check(changed==0,"full-float reference is bit identical");
    }
    check(bool(file),"reference complete IO");
  }
  if(!write)check(file.peek()==std::char_traits<char>::eof(),"no trailing reference data");
}
}
int main(int argc,char** argv) {
  if(argc<2){std::fprintf(stderr,"usage: focus-pyramid allocation | reference write|read FILE | self\n");return 2;}
  if(!std::strcmp(argv[1],"allocation")) allocations();
  else if(!std::strcmp(argv[1],"reference")&&argc==4&&(!std::strcmp(argv[2],"write")||!std::strcmp(argv[2],"read"))) reference(argv[3],!std::strcmp(argv[2],"write"));
  else if(!std::strcmp(argv[1],"self")) {
    const auto path=std::filesystem::temp_directory_path() / ("dapple-focus-pyramid-"+std::to_string(std::chrono::steady_clock::now().time_since_epoch().count())+".bin");
    reference(path.string().c_str(),true);
    reference(path.string().c_str(),false);
    std::error_code error;std::filesystem::remove(path,error);check(!error,"self reference cleaned up");
  }
  else return 2;
  std::printf("%d checks, %d failures\n",checks,failures);return failures?1:0;
}

