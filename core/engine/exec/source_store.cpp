#include "engine/exec/source_store.h"
#include "src/image/resize_rows.h"
#include <map>
#include <string>

namespace dapple::engine {

// Canonical -> working -> guide with bounded row storage. This is the original HDR proxy
// algorithm moved behind SourceStore so the engine no longer needs a capability/effect if/else.
// The GPU store overrides it to keep both area passes on the device.
Result<std::shared_ptr<SourceImage>> SourceStore::guideFromWorking(int workingEdge, int guideEdge) {
  if (workingEdge <= 0 || guideEdge <= 0) return fail("invalid two-level guide extent");
  if (width() <= 0 || height() <= 0) return fail("source has no pixels");
  const auto g1 = ::dapple::resize::geom(width(), height(), workingEdge);
  const auto g2 = ::dapple::resize::geom(g1.dw, g1.dh, guideEdge);
  if (g1.dw != width() || g1.dh != height()) {
    // A same-size guide can borrow the existing bounded producer instead of reading the
    // canonical store band by band.
    if (guideEdge == workingEdge && hasGuide()) return guide(guideEdge);
  }
  auto image = std::make_shared<SourceImage>();
  image->sceneReferred = sceneReferred();
  image->linear = ImageF(g2.dw, g2.dh);
  std::map<int, ImageF> workingRows;
  ImageF band;
  int bandFirst = 0, bandLast = 0;
  std::string failure;
  auto ensureRow = [&](int workingRow) -> const float* {
    if (auto found = workingRows.find(workingRow); found != workingRows.end()) return found->second.row(0);
    int first = 0, last = 0;
    ::dapple::resize::rowSpan(g1, workingRow, first, last);
    if (first < bandFirst || last > bandLast) {
      bandFirst = first;
      bandLast = std::min(height(), std::max(last, first + 64));
      auto rows = readRows(bandFirst, bandLast - bandFirst);
      if (!rows) { failure = rows.error().message; return nullptr; }
      band = std::move(*rows);
    }
    ImageF row(g1.dw, 1);
    if (g1.copy) {
      std::copy_n(band.row(workingRow - bandFirst), std::size_t(g1.dw) * 3, row.row(0));
    } else {
      ::dapple::resize::row(g1, workingRow, [&](int sourceRow) { return band.row(sourceRow - bandFirst); }, row.row(0));
    }
    auto [it, inserted] = workingRows.emplace(workingRow, std::move(row));
    return it->second.row(0);
  };
  std::size_t maxSpan = 0;
  for (int y = 0; y < g2.dh; ++y) {
    int first = 0, last = 0;
    ::dapple::resize::rowSpan(g2, y, first, last);
    maxSpan = std::max(maxSpan, std::size_t(std::max(0, last - first)));
  }
  maxSpan = std::max<std::size_t>(1, maxSpan);
  std::size_t peakCachedRows = 0;
  for (int y = 0; y < g2.dh; ++y) {
    int first = 0, last = 0;
    ::dapple::resize::rowSpan(g2, y, first, last);
    for (int r = first; r < last; ++r)
      if (!ensureRow(r)) return fail(failure.empty() ? "two-level guide working row unavailable" : failure);
    if (g2.copy) {
      std::copy_n(ensureRow(y), std::size_t(g2.dw) * 3, image->linear.row(y));
    } else {
      ::dapple::resize::row(g2, y, [&](int r) { return ensureRow(r); }, image->linear.row(y));
    }
    int nextFirst = first;
    if (y + 1 < g2.dh) {
      int nextLast = last;
      ::dapple::resize::rowSpan(g2, y + 1, nextFirst, nextLast);
    } else {
      nextFirst = last;
    }
    // Measure the live footprint before evicting rows outside the next guide footprint.
    peakCachedRows = std::max(peakCachedRows, workingRows.size());
    for (auto it = workingRows.begin(); it != workingRows.end() && it->first < nextFirst;)
      it = workingRows.erase(it);
  }
  // The cache holds the current guide row's source span plus the carry rows that overlap the
  // next footprint, so its legal bound is two source spans. This is a derived invariant, not an
  // arbitrary image-size cap.
  if (peakCachedRows > 2 * maxSpan) return fail("two-level guide working row cache exceeded its source span");
  return image;
}

}  // namespace dapple::engine
