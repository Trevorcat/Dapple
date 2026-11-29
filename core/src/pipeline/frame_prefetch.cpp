#include "frame_prefetch.h"
#include "export_stream.h"
#include "engine/exec/gpu_iface.h"
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <utility>
namespace dapple::mergeutil {
namespace {
// One speculative frame in the entire process, including finished unconsumed results.
std::atomic<bool> speculativeSlot{false};
std::atomic<unsigned long long> starts{0};

PrefetchResources currentResources(){
  PrefetchResources out;out.budgetBytes=xstream::gpuBudget().bytes;
  if(auto* provider=engine::gpuProvider()){
    out.gpuOwnedBytes=provider->ownedBytes();
    engine::GpuProvider::MemoryInfo info;
    out.gpuMemoryInfoKnown=provider->memoryInfo(&info);
    if(out.gpuMemoryInfoKnown)out.gpuUnified=info.unified;
  }
  return out;
}

}
unsigned long long framePrefetchStarts(){return starts.load(std::memory_order_relaxed);}
bool canPrefetch(const PrefetchResources& resources,std::uint64_t peak,std::uint64_t reserve){
  return xstream::fitsAdditional(resources.budgetBytes,peak,reserve);
}
namespace detail {
bool prefetchEnabled(bool enabled){
  const char* value=std::getenv("DAPPLE_MERGE_PREFETCH");return enabled&&(!value||std::strcmp(value,"off")!=0);
}
PrefetchResources prefetchResources(){return currentResources();}
bool acquireFramePermit(){bool free=false;return speculativeSlot.compare_exchange_strong(free,true,std::memory_order_acquire);}
void releaseFramePermit() noexcept{speculativeSlot.store(false,std::memory_order_release);}
void frameStarted(){starts.fetch_add(1,std::memory_order_relaxed);}
}
}
