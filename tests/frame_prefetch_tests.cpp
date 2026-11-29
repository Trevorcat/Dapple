// Deterministic synthetic handoff tests: CV timeouts prevent hangs, not performance gates.
#include "src/pipeline/frame_prefetch.h"
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <limits>
#include <memory>
#include <mutex>
#include <thread>
#include <vector>
using namespace dapple;
using namespace dapple::mergeutil;
namespace {
int checks=0,failures=0;
void check(bool ok,const char* message){++checks;if(!ok){++failures;std::printf("FAIL %s\n",message);}}
struct Token{int identity;};
SourceImage image(int id){SourceImage result;result.linear=ImageF(2,2);result.linear.data[0]=float(id);return result;}
int identity(const Result<SourceImage>& result){return result?int(result->linear.data[0]):-1;}
constexpr std::uint64_t MiB=1024*1024;
PrefetchResources rich(){return {1024*MiB,0,false,true};}
struct Gate{
  std::mutex mutex;std::condition_variable cv;bool started=false,released=false,done=false;std::vector<int> ids;
  void begin(int id){std::unique_lock lock(mutex);ids.push_back(id);started=true;cv.notify_all();cv.wait(lock,[&]{return released;});done=true;cv.notify_all();}
  bool awaitStart(){std::unique_lock lock(mutex);return cv.wait_for(lock,std::chrono::seconds(2),[&]{return started;});}
  void release(){std::lock_guard lock(mutex);released=true;cv.notify_all();}
  bool completed(){std::lock_guard lock(mutex);return done;}
  ~Gate(){release();}
};
void policy(){
  const auto limit=std::numeric_limits<std::uint64_t>::max();
  check(canPrefetch({128*MiB+150,10,true,true},100,50),"existing unified images are not a second new allocation");
  check(!canPrefetch({128*MiB+149,10,true,true},100,50),"future work still requires exact additional headroom");
  check(canPrefetch({128*MiB+150,1000,true,false},100,50),"known discrete ownership is not additional CPU allocation");
  check(canPrefetch({128*MiB+150,1,false,false},100,50),"unknown GPU ownership is reconciled in process room, not needed bytes");
  check(!canPrefetch({0,0,false,true},100,50),"unknown budget rejects");
  check(!canPrefetch(rich(),0,50),"unknown decode estimate rejects");
  check(!canPrefetch({limit,0,false,true},limit,1),"decode plus reserve overflow rejects");
  check(canPrefetch({limit,limit,false,true},1,1),"existing ownership cannot overflow a future-only allocation sum");
  check(!canPrefetch({128*MiB,0,false,true},1,0),"safety margin cannot be borrowed");
}
void handoff(){
  Gate gate;FramePrefetch frames([&](int i)->Result<SourceImage>{gate.begin(i);return image(i);},{},rich);
  check(frames.queue(2,100,50),"eligible queue starts a job");
  const bool began=gate.awaitStart();check(began,"worker starts before get");
  check(frames.pending(),"unconsumed job is pending");
  check(!frames.queue(3,100,50),"second pending job is forbidden");
  gate.release();auto result=frames.get(2);
  check(identity(result)==2,"get delivers matching source identity");check(!frames.pending(),"consumed job slot is empty");
  check(frames.stats().prefetched==1&&frames.stats().synchronous==0,"work delivery counts once");
  check(frames.stats().loaderWorkSeconds>=0&&frames.stats().getBlockingSeconds>=0,"separate timing counters are valid");
}
void completedPendingAndWrongIndex(){
  Gate gate;FramePrefetch frames([&](int i)->Result<SourceImage>{gate.begin(i);return image(i);},{},rich);
  check(frames.queue(2,100,50),"wrong-index fixture queues");check(gate.awaitStart(),"wrong-index worker begins");gate.release();
  // Waiting for completion is a synchronization boundary, not consuming the result.
  {std::unique_lock lock(gate.mutex);if(!gate.ids.empty())check(gate.cv.wait_for(lock,std::chrono::seconds(2),[&]{return gate.done;}),"worker completion signalled");}
  check(frames.pending(),"finished but unconsumed image still occupies the one slot");
  check(!frames.queue(3,100,50),"finished pending image forbids second queue");
  auto other=frames.get(4);check(identity(other)==4,"wrong-index get never publishes pending photograph");
  check(gate.ids==std::vector<int>({2,4}),"wrong-index joins/discards then reads requested index synchronously");
}
void delivery(bool throwing){
  Gate gate;FramePrefetch frames([&](int i)->Result<SourceImage>{gate.begin(i);if(throwing)throw Token{73};return fail("ordered decode error");},{},rich);
  bool earlyThrow=false,queued=false;try{queued=frames.queue(5,100,50);}catch(...){earlyThrow=true;}
  check(!earlyThrow&&queued,"queue does not deliver future error/exception");check(gate.awaitStart(),"error worker begins before get");gate.release();
  if(throwing){bool exact=false;try{(void)frames.get(5);}catch(const Token& token){exact=token.identity==73;}catch(...){}check(exact,"non-std typed exception reaches matching get unchanged");}
  else{auto result=frames.get(5);check(!result&&result.error().message=="ordered decode error","returned Error reaches matching get unchanged");}
}
void cancelAndDestruction(){
  Gate gate;std::atomic<bool> cancelled{false};
  FramePrefetch frames([&](int i)->Result<SourceImage>{gate.begin(i);(void)cancelled.load();return image(i);},[&]{return cancelled.load();},rich);
  check(frames.queue(1,100,50),"cancel fixture queues");check(gate.awaitStart(),"cancel worker has started");cancelled=true;gate.release();
  auto result=frames.get(1);check(!result&&result.error().message=="cancelled","cancelled get does not publish image");check(gate.completed(),"cancelled get joins worker before caller cancellation storage can die");
  Gate unconsumed;
  auto pending=std::make_unique<FramePrefetch>([&](int i)->Result<SourceImage>{unconsumed.begin(i);throw Token{99};},FramePrefetch::Cancelled{},rich);
  check(pending->queue(7,100,50),"destructor fixture queues");check(unconsumed.awaitStart(),"destructor worker starts");
  std::thread release([&]{unconsumed.release();});pending.reset();release.join();
  check(unconsumed.completed(),"destructor waits for unconsumed job and discards its exception");
}
void processWidePermit(){
  Gate a,b;std::atomic<int> bCalls{0};
  FramePrefetch first([&](int i)->Result<SourceImage>{a.begin(i);return image(i);},{},rich);
  FramePrefetch second([&](int i)->Result<SourceImage>{++bCalls;b.begin(i);return image(i);},{},rich);
  check(first.queue(11,100,50),"first helper acquires process speculative permit");
  const bool started=a.awaitStart();check(started,"permit owner worker begins");
  check(!second.queue(12,100,50)&&bCalls==0,"other helper cannot decode while first owns permit");
  a.release();
  if(started){std::unique_lock lock(a.mutex);check(a.cv.wait_for(lock,std::chrono::seconds(2),[&]{return a.done;}),"permit owner worker completion observed");}
  check(!second.queue(12,100,50)&&bCalls==0,"completed unconsumed owner retains process permit");
  check(identity(first.get(11))==11,"permit owner consumes matching frame");
  check(second.queue(12,100,50),"consumption releases process permit to other helper");
  check(b.awaitStart(),"next helper starts its permitted worker");b.release();
  check(identity(second.get(12))==12&&bCalls==1,"next helper consumes exactly one matching frame");
}
void serialFallback(){
  int calls=0;FramePrefetch low([&](int i)->Result<SourceImage>{++calls;return image(i);},{},[]{return PrefetchResources{128*MiB,0,false,true};});
  check(!low.queue(1,100,50)&&!low.pending()&&calls==0,"low budget performs no speculative work");
  check(identity(low.get(1))==1&&calls==1,"budget rejection falls back to ordered sync get");
  check(low.stats().budgetRejected==1&&low.stats().synchronous==1,"budget and sync accounting");
  std::atomic<bool> cancelled{true};FramePrefetch stop([&](int)->Result<SourceImage>{++calls;return image(3);},[&]{return cancelled.load();},rich);
  check(!stop.queue(3,100,50),"already cancelled queue refuses work");check(!stop.get(3)&&calls==1,"already cancelled sync read does not call loader");
  const char* old=std::getenv("DAPPLE_MERGE_PREFETCH");const bool had=old!=nullptr;const std::string saved=old?old:"";
#ifdef _WIN32
  _putenv_s("DAPPLE_MERGE_PREFETCH","off");
#else
  setenv("DAPPLE_MERGE_PREFETCH","off",1);
#endif
  FramePrefetch off([&](int i)->Result<SourceImage>{++calls;return image(i);},{},rich);
  check(!off.queue(8,100,50)&&!off.pending()&&calls==1,"off strictly preserves serial loader start");check(identity(off.get(8))==8&&calls==2,"off sync identity and order preserved");
#ifdef _WIN32
  _putenv_s("DAPPLE_MERGE_PREFETCH",had?saved.c_str():"");
#else
  if(had)setenv("DAPPLE_MERGE_PREFETCH",saved.c_str(),1);else unsetenv("DAPPLE_MERGE_PREFETCH");
#endif
  FramePrefetch syncException([](int)->Result<SourceImage>{throw Token{41};},{},rich,false);
  bool exact=false;try{(void)syncException.get(0);}catch(const Token& token){exact=token.identity==41;}catch(...){}check(exact,"sync fallback preserves non-std exception type");
}
void typedPayloadPermit(){
  Gate gate;FramePrefetch host([&](int i)->Result<SourceImage>{gate.begin(i);return image(i);},{},rich);
  int calls=0;BasicFramePrefetch<int> typed([&](int i)->Result<int>{++calls;return i;},{},rich);
  check(host.queue(17,100,50)&&gate.awaitStart(),"host payload holds the shared process permit");
  check(!typed.queue(18,100,50)&&calls==0,"different payload cannot create a second speculative frame");
  gate.release();check(identity(host.get(17))==17,"typed permit fixture releases original payload");
  check(typed.queue(18,100,50),"same process permit becomes available to the typed source payload");
  auto result=typed.get(18);check(result&&*result==18&&calls==1,"typed ordered handoff preserves payload identity");
  BasicFramePrefetch<int> exception([](int)->Result<int>{throw Token{91};},{},rich);
  check(exception.queue(19,100,50),"typed exception fixture queues");
  bool exact=false;try{(void)exception.get(19);}catch(const Token& value){exact=value.identity==91;}catch(...){}
  check(exact,"typed source future preserves private non-std cancellation/failure types");
}
}
int main(){policy();handoff();completedPendingAndWrongIndex();delivery(false);delivery(true);cancelAndDestruction();processWidePermit();serialFallback();typedPayloadPermit();std::printf("%d checks, %d failures\n",checks,failures);return failures?1:0;}

