// Archival writers for merged results: 16-bit linear TIFF and linear DNG.
//
// Both are classic little-endian TIFF containers with one uncompressed
// interleaved RGB strip. Values are stored as v / headroom * 65535 where the
// headroom is a power of two >= the largest value, so scene values above the
// clipping point (HDR) survive. The DNG declares ProPhoto D50 as its
// "camera" colour space (ColorMatrix1 = XYZ D50 -> ProPhoto, AsShotNeutral =
// 1,1,1) and carries BaselineExposure = log2(headroom).

#include <algorithm>
#include <cmath>
#include <cstring>
#include <fstream>

#include "src/color/color.h"
#include "dapple/merge.h"
#include "src/support/file_util.h"
#include "src/support/parallel.h"
#include "engine/exec/source_store.h"

namespace dapple {

namespace {

struct Entry {
  std::uint16_t tag, type;
  std::uint32_t count;
  std::vector<std::uint8_t> data;  // already little-endian
};

void put16(std::vector<std::uint8_t>& v, std::uint16_t x) {
  v.push_back(std::uint8_t(x));
  v.push_back(std::uint8_t(x >> 8));
}
void put32(std::vector<std::uint8_t>& v, std::uint32_t x) {
  for (int i = 0; i < 4; ++i) v.push_back(std::uint8_t(x >> (8 * i)));
}

Entry shorts(std::uint16_t tag, std::vector<std::uint16_t> vals) {
  Entry e{tag, 3, std::uint32_t(vals.size()), {}};
  for (auto v : vals) put16(e.data, v);
  return e;
}
Entry longs(std::uint16_t tag, std::vector<std::uint32_t> vals) {
  Entry e{tag, 4, std::uint32_t(vals.size()), {}};
  for (auto v : vals) put32(e.data, v);
  return e;
}
Entry bytes(std::uint16_t tag, std::vector<std::uint8_t> vals) {
  return Entry{tag, 1, std::uint32_t(vals.size()), std::move(vals)};
}
Entry ascii(std::uint16_t tag, const std::string& s) {
  Entry e{tag, 2, std::uint32_t(s.size() + 1), {}};
  e.data.assign(s.begin(), s.end());
  e.data.push_back(0);
  return e;
}
Entry srationals(std::uint16_t tag, const std::vector<double>& vals, std::int32_t den = 10000) {
  Entry e{tag, 10, std::uint32_t(vals.size()), {}};
  for (double v : vals) {
    put32(e.data, std::uint32_t(std::int32_t(std::lround(v * den))));
    put32(e.data, std::uint32_t(den));
  }
  return e;
}
Entry rationals(std::uint16_t tag, const std::vector<double>& vals, std::uint32_t den = 10000) {
  Entry e{tag, 5, std::uint32_t(vals.size()), {}};
  for (double v : vals) {
    put32(e.data, std::uint32_t(std::lround(v * den)));
    put32(e.data, den);
  }
  return e;
}

using RowReader=std::function<Result<ImageF>(int,int)>;
Result<void> writeTiffLike(int width,int height,const RowReader& read,const std::filesystem::path& path,
                           float headroom,bool dng,const std::string& make,const std::string& model,std::optional<engine::SourceRange> known={},
                           const std::function<Result<void>(int,const ImageF&)>& retainRows={}) {
  if (width<=0 || height<=0) return fail("Empty image");
  const bool certified=known&&known->finiteValues==std::uint64_t(width)*height*3&&
                       std::isfinite(known->minimum)&&std::isfinite(known->maximum);
  float maximum=certified?known->maximum:0;
  for (int y=0;!certified&&y<height;y+=64) {
    auto band=read(y,std::min(64,height-y));
    if (!band) return std::unexpected(band.error());
    if (band->width!=width || band->height!=std::min(64,height-y) || band->data.size()!=std::size_t(band->width)*band->height*3)
      return fail("invalid archive row band");
    for (float value:band->data) {
      if (!std::isfinite(value)) return fail("Image has non-finite pixels; refusing to write");
      maximum=std::max(maximum,value);
    }
  }
  if (maximum<=0) return fail("Image is entirely black; refusing to write");
  if (headroom<=0) { headroom=1;while(headroom<maximum&&headroom<1024)headroom*=2; }
  const std::uint64_t pixelBytes=std::uint64_t(width)*height*6;
  if (pixelBytes>0xF0000000ull) return fail("Image too large for a classic TIFF/DNG (4 GB limit)");

  std::vector<Entry> es;
  es.push_back(longs(254, {0}));
  es.push_back(longs(256, {std::uint32_t(width)}));
  es.push_back(longs(257, {std::uint32_t(height)}));
  es.push_back(shorts(258, {16, 16, 16}));
  es.push_back(shorts(259, {1}));
  es.push_back(shorts(262, {std::uint16_t(dng ? 34892 : 2)}));
  char desc[96];
  std::snprintf(desc, sizeof desc, "Dapple linear ProPhoto RGB, stored = value / %g * 65535", double(headroom));
  es.push_back(ascii(270, desc));
  es.push_back(longs(273, {0}));  // patched below
  es.push_back(shorts(277, {3}));
  es.push_back(longs(278, {std::uint32_t(height)}));
  es.push_back(longs(279, {std::uint32_t(pixelBytes)}));
  es.push_back(shorts(284, {1}));
  es.push_back(ascii(305, "Dapple"));
  if (dng) {
    es.push_back(bytes(50706, {1, 4, 0, 0}));
    es.push_back(bytes(50707, {1, 1, 0, 0}));
    es.push_back(ascii(271, make.empty() ? "Dapple" : make));
    es.push_back(ascii(272, model.empty() ? "Linear Merge" : model));
    es.push_back(ascii(50708, "Dapple Linear Merge"));  // marker the decoder looks for
    const auto& m = color::kXyzD50ToProPhoto.m;
    es.push_back(srationals(50721, {m[0][0], m[0][1], m[0][2], m[1][0], m[1][1], m[1][2], m[2][0], m[2][1], m[2][2]}, 1000000));
    es.push_back(longs(50717, {65535}));
    es.push_back(shorts(50778, {23}));  // CalibrationIlluminant1 = D50
    es.push_back(rationals(50728, {1.0, 1.0, 1.0}));
    es.push_back(srationals(50730, {std::log2(double(headroom))}, 10000));
  }
  std::sort(es.begin(), es.end(), [](const Entry& a, const Entry& b) { return a.tag < b.tag; });

  // layout
  const std::uint32_t ifdOffset = 8;
  std::uint32_t extra = ifdOffset + 2 + 12 * std::uint32_t(es.size()) + 4;
  std::vector<std::uint32_t> dataOffset(es.size(), 0);
  for (std::size_t i = 0; i < es.size(); ++i)
    if (es[i].data.size() > 4) {
      if (extra & 1) ++extra;
      dataOffset[i] = extra;
      extra += std::uint32_t(es[i].data.size());
    }
  if (extra & 1) ++extra;
  const std::uint32_t pixelOffset = extra;
  for (auto& e : es)
    if (e.tag == 273) {
      e.data.clear();
      put32(e.data, pixelOffset);
    }

  struct PartialOutput {
    const std::filesystem::path& path;bool started=false,complete=false;
    ~PartialOutput(){if(started&&!complete){std::error_code error;std::filesystem::remove(path,error);}}
  } partial{path};
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  if (!out) return fail("Cannot write " + pathToUtf8(path));
  partial.started=true;
  std::vector<std::uint8_t> head;
  head.push_back('I');
  head.push_back('I');
  put16(head, 42);
  put32(head, ifdOffset);
  put16(head, std::uint16_t(es.size()));
  for (std::size_t i = 0; i < es.size(); ++i) {
    put16(head, es[i].tag);
    put16(head, es[i].type);
    put32(head, es[i].count);
    if (es[i].data.size() <= 4) {
      std::vector<std::uint8_t> d = es[i].data;
      d.resize(4, 0);
      head.insert(head.end(), d.begin(), d.end());
    } else {
      put32(head, dataOffset[i]);
    }
  }
  put32(head, 0);  // no next IFD
  for (std::size_t i = 0; i < es.size(); ++i)
    if (es[i].data.size() > 4) {
      head.resize(dataOffset[i], 0);
      head.insert(head.end(), es[i].data.begin(), es[i].data.end());
    }
  head.resize(pixelOffset, 0);
  out.write(reinterpret_cast<const char*>(head.data()), std::streamsize(head.size()));

  const float scale = 65535.f / headroom;
  // chunked conversion to keep memory flat
  const int chunkRows = 64;
  std::vector<std::uint16_t> chunk(std::size_t(chunkRows) * width * 3);
  for (int y0 = 0; y0 < height; y0 += chunkRows) {
    const int rows = std::min(chunkRows, height - y0);
    auto band=read(y0,rows);
    if (!band) return std::unexpected(band.error());
    if(retainRows){auto retained=retainRows(y0,*band);if(!retained)return retained;}
    parallelRows(rows, [&](int r) {
      const float* s = band->row(r);
      std::uint16_t* d = chunk.data() + std::size_t(r) * width * 3;
      for (int i = 0; i < width * 3; ++i) d[i] = std::uint16_t(std::clamp(s[i] * scale + 0.5f, 0.f, 65535.f));
    });
    out.write(reinterpret_cast<const char*>(chunk.data()), std::streamsize(std::size_t(rows) * width * 6));
  }
  out.flush();
  if (!out) return fail("Write failed: " + pathToUtf8(path));
  partial.complete=true;
  return {};
}

}  // namespace

Result<void> writeLinearTiff16(const ImageF& image, const std::filesystem::path& path, float headroom) {
  try {
    if(image.width<=0||image.height<=0||std::uint64_t(image.width)*image.height>SIZE_MAX/3||
       image.data.size()!=std::size_t(image.width)*image.height*3)return fail("Empty or incompatible image");
    return writeTiffLike(image.width,image.height,[&](int y,int n)->Result<ImageF>{
      ImageF band(image.width,n);std::copy_n(image.row(y),band.data.size(),band.data.data());return band;
    },path,headroom,false,"","");
  } catch (const std::exception& e) {
    return fail(std::string("TIFF write failed: ") + e.what());
  }
}

Result<void> writeLinearDng(const SourceImage& image, const std::filesystem::path& path, float headroom) {
  try {
    if(image.linear.width<=0||image.linear.height<=0||std::uint64_t(image.linear.width)*image.linear.height>SIZE_MAX/3||
       image.linear.data.size()!=std::size_t(image.linear.width)*image.linear.height*3)return fail("Empty or incompatible image");
    engine::MemorySourceStore store(image);
    return writeTiffLike(store.width(),store.height(),[&](int y,int n){return store.readRows(y,n);},path,headroom,true,image.meta.make,image.meta.model);
  } catch (const std::exception& e) {
    return fail(std::string("DNG write failed: ") + e.what());
  }
}

Result<void> writeLinearSource(engine::SourceStore& source,const ShotMetadata& metadata,
    const std::filesystem::path& path,bool dng,float headroom,const MergeControl& control,
    const std::function<Result<void>(int,const ImageF&)>& retainRows) {
  try {
    std::uint64_t consumed=0;
    const auto known=source.knownRange();
    const bool certified=known&&known->finiteValues==std::uint64_t(source.width())*source.height()*3&&
                         std::isfinite(known->minimum)&&std::isfinite(known->maximum);
    const auto total=std::uint64_t(source.height())*(certified?1:2);
    return writeTiffLike(source.width(),source.height(),[&](int y,int n)->Result<ImageF>{
      if (control.cancelled()) return fail("cancelled");
      auto band=source.readRows(y,n);
      if (band) {consumed+=n;control.report(float(double(consumed)/double(total)),"export");}
      if (control.cancelled()) return fail("cancelled");
      return band;
    },path,headroom,dng,metadata.make,metadata.model,source.knownRange(),retainRows);
  } catch (const std::exception& error) { return fail(std::string("Archive write failed: ")+error.what()); }
}

}  // namespace dapple
