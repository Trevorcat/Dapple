#include "merge_source.h"
#include <atomic>
namespace dapple::mergeutil {
namespace { std::atomic<SourceLoaderFactory> factory{nullptr};std::atomic<RegistrationFn> registration{nullptr}; }
void installSourceLoaderFactory(SourceLoaderFactory value) { factory.store(value,std::memory_order_release); }
std::unique_ptr<SourceLoader> makeSourceLoader() {
  const auto make=factory.load(std::memory_order_acquire);
  return make?make():nullptr;
}
void installRegistration(RegistrationFn fn){registration.store(fn,std::memory_order_release);}
bool deviceRegistrationAvailable(){return registration.load(std::memory_order_acquire)!=nullptr;}
Result<double> registerAffine(const std::shared_ptr<const engine::DeviceImageLease>& base,
    const std::shared_ptr<const engine::DeviceImageLease>& frame,std::array<float,6>& affine,const MergeControl& control){
  const auto fn=registration.load(std::memory_order_acquire);
  return fn?fn(base,frame,affine,control):Result<double>(fail("device registration is unavailable"));
}

}
