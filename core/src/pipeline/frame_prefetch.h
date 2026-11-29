#pragma once
// Shared, bounded one-frame handoff for ordered file decoders. No UI policy.
#include "dapple/decoder.h"
#include <cstdint>
#include <functional>
#include <future>
#include <exception>
#include <chrono>
#include <utility>
namespace dapple::mergeutil {
struct PrefetchResources {
  std::uint64_t budgetBytes=0, gpuOwnedBytes=0;
  bool gpuMemoryInfoKnown=false, gpuUnified=true;
};
struct PrefetchStats {
  double loaderWorkSeconds=0, getBlockingSeconds=0;
  std::uint64_t prefetched=0, synchronous=0, budgetRejected=0;
  std::uint64_t slotBusy=0, launchRejected=0, resourceRejected=0, disabled=0, cancelled=0;
};
// Internal monotonic diagnostic: successful async starts, never reset.
unsigned long long framePrefetchStarts();
// Unknown estimates/budget and overflow reject admission. GPU unknown is conservative.
bool canPrefetch(const PrefetchResources&,std::uint64_t decodePeakBytes,std::uint64_t foregroundReserveBytes);
namespace detail {
bool prefetchEnabled(bool);
PrefetchResources prefetchResources();
bool acquireFramePermit();
void releaseFramePermit() noexcept;
void frameStarted();
}
// Payload-typed handoff, sharing exactly the same process permit and memory
// policy as the complete-host decoder. A worker never publishes GPU pixels.
template<class T> class BasicFramePrefetch {
 public:
  using Loader=std::function<Result<T>(int)>;
  using Cancelled=std::function<bool()>;
  using Resources=std::function<PrefetchResources()>;
  explicit BasicFramePrefetch(Loader,Cancelled={},Resources={},bool enabled=true);
  ~BasicFramePrefetch() noexcept;
  BasicFramePrefetch(const BasicFramePrefetch&)=delete;
  BasicFramePrefetch& operator=(const BasicFramePrefetch&)=delete;
  bool queue(int index,std::uint64_t decodePeakBytes,std::uint64_t foregroundReserveBytes);
  Result<T> get(int index);
  bool pending() const;
  bool enabled() const noexcept {return enabled_;}
  const PrefetchStats& stats() const {return stats_;}
 private:
  struct Work {
    Result<T> result;
    std::exception_ptr exception;
    double seconds=0;
  };
  static Work load(const Loader&,int);
  Work take();
  void discard() noexcept;
  void releasePermit() noexcept;
  std::future<Work> future_;
  int pendingIndex_=-1;
  bool ownsPermit_=false;
  Loader loader_;
  Cancelled cancelled_;
  Resources resources_;
  bool enabled_;
  PrefetchStats stats_;
};
template<class T>
BasicFramePrefetch<T>::BasicFramePrefetch(Loader loader,Cancelled cancelled,Resources resources,bool enabled)
 :loader_(std::move(loader)),cancelled_(std::move(cancelled)),resources_(std::move(resources)),enabled_(detail::prefetchEnabled(enabled)){
}
template<class T>
BasicFramePrefetch<T>::~BasicFramePrefetch() noexcept{discard();}
template<class T>
typename BasicFramePrefetch<T>::Work BasicFramePrefetch<T>::load(const Loader& loader,int index){
  Work work;const auto began=std::chrono::steady_clock::now();
  try{work.result=loader(index);}catch(...){work.exception=std::current_exception();}
  work.seconds=std::chrono::duration<double>(std::chrono::steady_clock::now()-began).count();
  return work;
}
template<class T>
void BasicFramePrefetch<T>::releasePermit() noexcept{
  if(ownsPermit_){ownsPermit_=false;detail::releaseFramePermit();}
}
template<class T>
bool BasicFramePrefetch<T>::queue(int index,std::uint64_t peak,std::uint64_t reserve){
  if(!enabled_){++stats_.disabled;return false;}
  if(cancelled_&&cancelled_()){++stats_.cancelled;return false;}
  if(pending()){++stats_.slotBusy;return false;}
  if(!detail::acquireFramePermit()){++stats_.slotBusy;return false;}
  ownsPermit_=true;
  // Sample the existing public memory policy only after obtaining the process permit.
  PrefetchResources resources;
  try{resources=resources_?resources_():detail::prefetchResources();}catch(...){++stats_.resourceRejected;releasePermit();return false;}
  if(!canPrefetch(resources,peak,reserve)){++stats_.budgetRejected;releasePermit();return false;}
  try{
    if(cancelled_&&cancelled_()){++stats_.cancelled;releasePermit();return false;}
    future_=std::async(std::launch::async,[loader=loader_,index]{return load(loader,index);});
    pendingIndex_=index;++stats_.prefetched;detail::frameStarted();return true;
  }catch(...){++stats_.launchRejected;releasePermit();return false;}
}
template<class T>
bool BasicFramePrefetch<T>::pending() const{return future_.valid();}
template<class T>
typename BasicFramePrefetch<T>::Work BasicFramePrefetch<T>::take(){
  try{
    Work work=future_.get();pendingIndex_=-1;releasePermit();
    stats_.loaderWorkSeconds+=work.seconds;return work;
  }catch(...){pendingIndex_=-1;releasePermit();throw;}
}
template<class T>
void BasicFramePrefetch<T>::discard() noexcept{
  try{if(pending())(void)take();}catch(...){/* An abandoned job cannot replace the caller's current failure. */}
  pendingIndex_=-1;releasePermit();
}
template<class T>
Result<T> BasicFramePrefetch<T>::get(int index){
  struct BlockingTime { double& seconds;std::chrono::steady_clock::time_point began=std::chrono::steady_clock::now();
    ~BlockingTime(){seconds+=std::chrono::duration<double>(std::chrono::steady_clock::now()-began).count();}
  } waiting{stats_.getBlockingSeconds};
  if(cancelled_&&cancelled_()){discard();return fail("cancelled");}
  if(pending()&&pendingIndex_!=index)discard();
  if(cancelled_&&cancelled_())return fail("cancelled");
  Work work;
  if(pending())work=take();
  else{++stats_.synchronous;work=load(loader_,index);stats_.loaderWorkSeconds+=work.seconds;}
  if(work.exception)std::rethrow_exception(work.exception);
  if(cancelled_&&cancelled_())return fail("cancelled");
  return std::move(work.result);
}
using FramePrefetch=BasicFramePrefetch<SourceImage>;
}
