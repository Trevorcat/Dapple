#include "session.h"
#include "../image/resize_rows.h"
#ifdef DAPPLE_HAVE_GPU
#include "engine/exec/device_source.h"
#endif

using namespace dapple;
using namespace capi;
namespace fs = std::filesystem;

namespace capi {

std::shared_ptr<dapple::engine::SourceStore> sourceStoreShared(DappleSession* s) {
  std::lock_guard<std::recursive_mutex> sourceLock(s->lazyMtx);
  std::lock_guard<std::mutex> lock(s->storeMtx);
#ifdef DAPPLE_HAVE_GPU
  if (!s->store && s->lazy) {
    auto windows=engine::gpu::canonicalWindowSource(*s->lazy,s->sourceTransfers);
    if(windows)s->store=std::move(*windows);
  }
#else
  if(!s->store&&s->lazy){
    if(!s->bands)s->bands=std::make_shared<xstream::BandSource>(s->lazy->mosaic);
    s->store=std::make_shared<xstream::BandSourceStore>(*s->bands);
  }
#endif
  if (!s->store) {
    const auto& image=s->source.linear;
    if(image.width<=0||image.height<=0||image.data.size()!=std::size_t(image.width)*image.height*3)return {};
    s->store=std::make_shared<dapple::engine::MemorySourceStore>(s->sourceOwned);
  }
  return s->store;
}

#ifdef DAPPLE_HAVE_GPU
GpuWhole gpuWholeCheck(int W, int H, bool film) {
  GpuWhole g;
  if (!dapple::engine::gpu::runtimeEnabled()) return g;
  dapple::engine::GpuProvider* p = dapple::engine::gpuProvider();
  dapple::engine::GpuProvider::MemoryInfo mi;
  if (!p || !p->enabled() || !p->memoryInfo(&mi)) return g;
  g.active = true;
  g.unified = mi.unified;
  g.need = std::size_t(double(W) * double(H) * (film ? 32.0 : 8.0)) + std::min<std::size_t>(mi.poolBudget, std::size_t(320) << 20);
  if (mi.unified) g.extra = xstream::predictGpuExtra(W, H, film, mi.poolBudget);
  if (mi.budget > 0) {
    g.free = mi.budget > mi.usage ? std::size_t(mi.budget - mi.usage) : 0;
    g.fits = g.need <= g.free;
  }
  return g;
}
#endif

}  // namespace capi

namespace capi {

Result<std::shared_ptr<SourceImage>> sourceGuide(DappleSession* session,int edge) {
  if (!session||edge<=0) return fail("invalid source guide request");
  std::lock_guard<std::recursive_mutex> sourceLock(session->lazyMtx);
  auto store=sourceStoreShared(session);
  if(!store)return fail("source has not been prepared as a canonical store");
  if(store->hasGuide()&&edge<=2048)return store->guide(edge);
  auto guide=std::make_shared<SourceImage>();guide->meta=session->source.meta;
  guide->sceneReferred=store?store->sceneReferred():session->source.sceneReferred;
  const auto geometry=resize::geom(store->width(),store->height(),edge);
  guide->linear=ImageF(geometry.dw,geometry.dh);
  ImageF band;int bandFirst=0,bandLast=0;
  for(int y=0;y<geometry.dh;++y) {
    int first,last;resize::rowSpan(geometry,y,first,last);
    if(first<bandFirst||last>bandLast){
      bandFirst=first;bandLast=std::min(store->height(),std::max(last,first+64));
      auto rows=store->readRows(bandFirst,bandLast-bandFirst);if(!rows)return std::unexpected(rows.error());
      band=std::move(*rows);
    }
    if(geometry.copy)std::copy_n(band.row(y-bandFirst),std::size_t(geometry.dw)*3,guide->linear.row(y));
    else resize::row(geometry,y,[&](int row){return band.row(row-bandFirst);},guide->linear.row(y));
  }
  return guide;
}

}  // namespace capi
