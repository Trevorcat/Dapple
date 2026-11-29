#include "pano_gpu.h"
#include "src/merge/pano_source.h"
#include "merge_plane.h"
#include "source_gpu.h"
#include "engine/exec/gpu_executor.h"
#include "engine/exec/gpu_runtime.h"
#include "src/pipeline/export_stream.h"
#include <algorithm>
#include <cmath>
#include <stdexcept>

namespace dapple::engine::gpu::merge {
namespace {
using namespace mergeutil;
using Surface = std::shared_ptr<Plane>;
template <class T>
T take(Result<T> v) {
  if (!v)
    throw std::runtime_error(v.error().message);
  return std::move(*v);
}
void take(Result<void> v) {
  if (!v)
    throw std::runtime_error(v.error().message);
}
struct Size {
  int w, h;
  Window all() const { return {0, 0, w, h}; }
};
Size size(const Surface& s) { return {s->width(), s->height()}; }
int roundUp(int v, int d) { return ((v + d - 1) / d) * d; }
Window region(int x, int y, int endX, int endY, Size s) {
  int x0 = std::clamp(x, 0, s.w - 1), y0 = std::clamp(y, 0, s.h - 1);
  return {x0, y0, std::clamp(endX, x0 + 1, s.w) - x0, std::clamp(endY, y0 + 1, s.h) - y0};
}
Window scaled(Window r, double sx, double sy, Size s, int halo = 0) {
  return region(int(std::floor(r.x * sx)) - halo, int(std::floor(r.y * sy)) - halo, int(std::ceil((r.x + r.width) * sx)) + halo,
                int(std::ceil((r.y + r.height) * sy)) + halo, s);
}
template <class F>
void tiles(Size s, F&& f, int edge = 512) {
  for (int y = 0; y < s.h; y += edge)
    for (int x = 0; x < s.w; x += edge)
      f(Window{x, y, std::min(edge, s.w - x), std::min(edge, s.h - y)});
}
View located(View v, Window r, Size s) {
  v.originX = r.x;
  v.originY = r.y;
  v.width = r.width;
  v.height = r.height;
  v.fullWidth = s.w;
  v.fullHeight = s.h;
  return v;
}
struct Params {
  int box[4]{}, a[4]{}, b[4]{}, c[4]{}, warp[4]{}, feed[4]{}, sizes[4]{}, offset[4]{};
  float params[4]{}, matrix[3][4]{};
};
enum class Op { Map, Bounds, Project, Short, Feed, Normalize, Restore, Mask, Decode, Guide, AreaExpand, Byte };
View record(GpuRecorder& rec, Op op, Window r, Params u, View a = {}, View b = {}, View c = {}, H dest = -1,
            hal::Format fmt = hal::Format::RGBA32F) {
  if (!a)
    a = recordConstant(rec, 1, 1, false, 0);
  if (!b)
    b = a;
  if (!c)
    c = a;
  auto set = [](int* dst, View v) {
    dst[0] = v.originX;
    dst[1] = v.originY;
    dst[2] = v.width;
    dst[3] = v.height;
  };
  set(u.a, a);
  set(u.b, b);
  set(u.c, c);
  u.box[0] = r.x;
  u.box[1] = r.y;
  u.box[2] = r.width;
  u.box[3] = r.height;
  const char* name = fmt == hal::Format::R32F ? "pano_scalar" : "pano_merge";
  auto pipe = rec.pl(name, {{0, int(op)}});
  if (!pipe)
    throw std::runtime_error(rec.err);
  H out = dest < 0 ? rec.g.transient(fmt, r.width, r.height) : dest;
  rec.g.dispatch(name, pipe, {GpuGraph::R(a.handle), GpuGraph::R(b.handle), GpuGraph::R(c.handle), GpuGraph::W(out)},
                 rec.gx(r.width), rec.gy(r.height), &u, sizeof(u));
  return {out, r.width, r.height, fmt, r.x, r.y};
}
// A graph may bind an unpublished lease only as the destination of this submission.
View destination(GpuRecorder& rec, const Image& image) {
  return {rec.g.external(image->image), image->width, image->height, image->image.fmt};
}
struct Tile {
  Surface plane;
  Image image;
  Window r;
  Size full;
  bool residentSource = false;
  View view(GpuRecorder& rec) const {
    if (!plane && !residentSource)
      return located(external(rec, image), r, full);
    auto resident = plane ? plane->recordView(rec) : external(rec, image);
    if (r.x == 0 && r.y == 0 && r.width == full.w && r.height == full.h)
      return resident;
    View local{rec.g.transient(resident.format, r.width, r.height), r.width, r.height, resident.format};
    if (!recordCopyWindow(rec, resident, local, r, 0, 0))
      throw std::runtime_error(rec.err);
    return located(local, r, full);
  }
};
class PanoGpu final : public PanoPixels {
 public:
  PanoGpu(std::shared_ptr<Context> ctx, const MergeControl& ctl) : ctx_(std::move(ctx)), epoch_(ctx_->epoch()), ctl_(ctl) {}
  PanoBytes guide(const Source&, int, int) override;
  void begin(PanoRect, int, const Source&) override;
  void feed(const Source&, const PanoProjectionFrame&, const PanoBytes&) override;
  void blend() override;
  PanoBytes blendedGuide(PanoRect, int, int, bool) override;
  double coverage(PanoRect) override;
  Source crop(PanoRect, const ShotMetadata&, const PanoBytes*, double*) override;

 private:
  Checkpoint check() {
    return [this] {
      if (ctl_.cancelled())
        throw std::runtime_error("cancelled");
    };
  }
  template <class F>
  void group(F&& f, const std::vector<Image>& published = {}) {
    take(execute(
        ctx_, epoch_,
        [&](Core& core, hal::CommandList& cmd, GpuRecorder& rec) -> Result<void> {
          f(core, cmd, rec);
          if (!rec.err.empty())
            return fail(rec.err);
          return {};
        },
        published, check()));
  }
  Image image(Size s, hal::Format fmt = hal::Format::RGBA32F) {
    return take(allocateDeviceImage(ctx_, s.w, s.h, fmt, scene_, transfers_));
  }
  Surface plane(Size s, std::uint64_t reserve = 0) {
    bool spill = std::max(s.w, s.h) > int(ctx_->core().dev().caps().maxImage2D) ||
                 !xstream::fitsAdditional(xstream::gpuBudget().bytes, std::uint64_t(s.w) * s.h * 16, reserve + workingBytes);
    return take(Plane::create(ctx_, s.w, s.h, scene_, transfers_, spill));
  }
  Tile read(const Surface& plane, Window r, bool bounded = false) {
    if (!plane->temporary())
      return {plane, {}, bounded ? r : size(plane).all(), size(plane)};
    Image target;
    auto img = take(plane->load(r, target, check()));
    return {{}, img, r, size(plane)};
  }
  template <class F>
  void write(const Surface& target, Window r, F&& f) {
    Image temp;
    if (target->temporary())
      temp = image({r.width, r.height});
    group(
        [&](Core&, hal::CommandList&, GpuRecorder& rec) {
          auto dst = temp ? destination(rec, temp) : target->recordView(rec);
          f(rec, dst.handle, temp ? 0 : r.x, temp ? 0 : r.y);
        },
        temp ? std::vector<Image>{temp} : std::vector<Image>{});
    if (temp)
      take(target->store(r, temp, check()));
  }
  Image bytesImage(const PanoBytes& bytes) {
    ImageF data(bytes.width, bytes.height);
    for (std::size_t i = 0; i < std::size_t(bytes.width) * bytes.height; ++i)
      for (int c = 0; c < 3; ++c)
        data.data[3 * i + c] = float(bytes.pixels[i * bytes.channels + std::min(c, bytes.channels - 1)]);
    return take(upload(ctx_, data, scene_, transfers_, check()));
  }
  Tile source(const Source& src, Window r) {
    Size full{src.pixels->width(), src.pixels->height()};
    auto resident = src.pixels->deviceImage();
    if (resident)
      return {{}, resident, r, full, true};
    auto result = take(sourceWindow(src, r, sourceTarget_, check()));
    return {{}, result, r, full};
  }
  void project(const Surface&, const Source&, const PanoProjectionFrame&, PanoRect, const Image&, Size, Window);
  int levelEdge(Size full, std::uint64_t bytesPerPixel, bool resident) const {
    if (resident && std::uint64_t(full.w) * full.h * bytesPerPixel <= workingBytes)
      return std::max(full.w, full.h);
    return 512;
  }
  void down(const Surface&, const Surface&);
  void band(const Surface&, const Surface&, const Surface&, int, int, bool);
  static constexpr std::uint64_t workingBytes = 48ull << 20;
  Image sourceTarget_;
  std::shared_ptr<Context> ctx_;
  std::uint64_t epoch_;
  const MergeControl& ctl_;
  bool scene_ = true;
  std::shared_ptr<SourceTransfers> transfers_;
  PanoRect canvas_{};
  int bands_ = 0;
  std::vector<Surface> sums_;
};
PanoBytes PanoGpu::guide(const Source& src, int w, int h) {
  transfers_ = src.pixels->transfers();
  scene_ = src.sceneReferred;
  Size raw{src.pixels->width(), src.pixels->height()}, small{w, h};
  double sx = double(raw.w) / w, sy = double(raw.h) / h;
  std::optional<AreaGrid> area;
  if (sx >= 1 && sy >= 1 && (sx != 1 || sy != 1))
    area = take(areaGrid(raw.w, raw.h, w, h, sx, sy));
  PanoBytes bytes{w, h, 3, std::vector<unsigned char>(std::size_t(w) * h * 3)};
  tiles(
      small,
      [&](Window r) {
        Tile input = source(src, scaled(r, sx, sy, raw, 1));
        auto dst = image({r.width, r.height});
        group(
            [&](Core& core, hal::CommandList& cmd, GpuRecorder& rec) {
              auto v = input.view(rec);
              if (area) {
                if (!prepareArea(core, cmd, rec, *area))
                  throw std::runtime_error(rec.err);
                v = recordArea(rec, v, r, *area);
              } else if (sx < 1 || sy < 1) {
                Params u;
                u.sizes[0] = raw.w;
                u.sizes[1] = raw.h;
                u.params[0] = float(sx);
                u.params[1] = float(sy);
                v = record(rec, Op::AreaExpand, r, u, v);
              }
              record(rec, Op::Guide, r, {}, v, {}, {}, rec.g.external(dst->image));
            },
            {dst});
        auto values = take(download(dst, false, Readback::Guide));
        for (int y = 0; y < r.height; ++y)
          for (int x = 0; x < r.width * 3; ++x)
            bytes.pixels[(std::size_t(r.y + y) * w + r.x) * 3 + x] =
                static_cast<unsigned char>(values[std::size_t(y) * r.width * 3 + x]);
      },
      std::max(1, int(768 / std::max({1., sx, sy}))));
  src.pixels->releaseDeviceWindows();
  return bytes;
}
void PanoGpu::begin(PanoRect canvas, int bands, const Source& first) {
  canvas_ = canvas;
  scene_ = first.sceneReferred;
  transfers_ = first.pixels->transfers();
  if (!transfers_)
    transfers_ = std::make_shared<SourceTransfers>();
  bands_ = std::min(bands, int(std::ceil(std::log2(std::max(canvas.width, canvas.height)))));
  int phase = 1 << bands_;
  Size base{roundUp(canvas.width, phase), roundUp(canvas.height, phase)};
  sums_.resize(bands_ + 1);
  // The coarser bands are affordable on more devices. Reserve them first.
  for (int l = bands_; l >= 0; --l)
    sums_[l] = plane({base.w >> l, base.h >> l});
}
void PanoGpu::project(const Surface& output, const Source& src, const PanoProjectionFrame& f, PanoRect feed, const Image& seam,
                      Size seamSize, Window r) {
  Size native{src.pixels->width(), src.pixels->height()}, fitted{f.width, f.height};
  Params u;
  u.warp[0] = f.warped.x;
  u.warp[1] = f.warped.y;
  u.warp[2] = f.warped.width;
  u.warp[3] = f.warped.height;
  u.feed[0] = feed.x;
  u.feed[1] = feed.y;
  u.sizes[0] = f.width;
  u.sizes[1] = f.height;
  u.sizes[2] = seamSize.w;
  u.sizes[3] = seamSize.h;
  u.offset[2] = int(f.projection);
  u.params[0] = f.scale;
  u.params[1] = f.gain;
  for (int i = 0; i < 9; ++i)
    u.matrix[i / 3][i % 3] = f.inverseCamera[i];
  auto resident = src.pixels->deviceImage();
  if (resident && native.w == fitted.w && native.h == fitted.h) {
    write(output, r, [&](GpuRecorder& rec, H dst, int x, int y) {
      auto map = record(rec, Op::Map, r, u);
      u.feed[2] = x;
      u.feed[3] = y;
      record(rec, Op::Project, r, u, map, external(rec, resident), external(rec, seam), dst);
    });
    return;
  }
  auto map = image({r.width, r.height});
  Size chunks{(r.width + 15) / 16, (r.height + 15) / 16};
  auto bounds = image({chunks.w, chunks.h * 4});
  group(
      [&](Core&, hal::CommandList&, GpuRecorder& rec) {
        auto v = record(rec, Op::Map, r, u, {}, {}, {}, rec.g.external(map->image));
        auto endpoints = record(rec, Op::Bounds, r, u, v);
        auto dest = destination(rec, bounds);
        for (int c = 0; c < 4; ++c) {
          auto partial = recordStatistics(rec, endpoints, c);
          if (!recordCopyWindow(rec, partial, dest, {0, 0, chunks.w, chunks.h}, 0, c * chunks.h))
            throw std::runtime_error(rec.err);
        }
      },
      {map, bounds});
  auto reduced = take(download(bounds, true, Readback::Scalars));
  int bound[4] = {fitted.w - 1, fitted.h - 1, 0, 0};
  std::size_t stride = std::size_t(chunks.w) * chunks.h * 4;
  for (int c = 0; c < 4; ++c)
    for (std::size_t i = 0; i < stride; i += 4) {
      int value = int(reduced[c * stride + i + (c >= 2)]);
      bound[c] = c < 2 ? std::min(bound[c], value) : std::max(bound[c], value);
    }
  Window needed = region(bound[0], bound[1], bound[2] + 1, bound[3] + 1, fitted);
  Window raw = scaled(needed, double(native.w) / f.width, double(native.h) / f.height, native);
  auto limit = int(ctx_->core().dev().caps().maxImage2D);
  if ((std::max(raw.width, raw.height) > limit || std::uint64_t(raw.width) * raw.height > 1024 * 1024) &&
      (r.width > 1 || r.height > 1)) {
    Window a = r, b = r;
    if (r.width >= r.height) {
      a.width /= 2;
      b.x += a.width;
      b.width -= a.width;
    } else {
      a.height /= 2;
      b.y += a.height;
      b.height -= a.height;
    }
    map.reset();
    bounds.reset();
    project(output, src, f, feed, seam, seamSize, a);
    project(output, src, f, feed, seam, seamSize, b);
    return;
  }
  auto input = source(src, raw);
  write(output, r, [&](GpuRecorder& rec, H dst, int x, int y) {
    auto fittedInput = input.view(rec);
    if (native.w != f.width || native.h != f.height)
      fittedInput = recordBox(rec, fittedInput, needed, f.width, f.height);
    auto coords = located(external(rec, map), r, size(output));
    u.feed[2] = x;
    u.feed[3] = y;
    record(rec, Op::Project, r, u, coords, fittedInput, external(rec, seam), dst);
  });
}

void PanoGpu::down(const Surface& fine, const Surface& coarse) {
  tiles(
      size(coarse),
      [&](Window r) {
        auto tile = read(fine, scaled(r, 2., 2., size(fine), 2), true);
        write(coarse, r, [&](GpuRecorder& rec, H dst, int x, int y) {
          auto v = recordPyrDown(rec, tile.view(rec));
          Params u;
          u.feed[2] = x;
          u.feed[3] = y;
          record(rec, Op::Short, r, u, v, {}, {}, dst);
        });
      },
      levelEdge(size(fine), 32, !fine->temporary() && !coarse->temporary()));
}
void PanoGpu::band(const Surface& current, const Surface& coarse, const Surface& dest, int ox, int oy, bool restore) {
  tiles(
      size(current),
      [&](Window r) {
        Window global{r.x + ox, r.y + oy, r.width, r.height};
        auto fine = read(current, r);
        auto previous = restore ? Tile{} : read(dest, global);
        Tile small;
        if (coarse)
          small = read(coarse, scaled(r, .5, .5, size(coarse), 2), true);
        write(dest, global, [&](GpuRecorder& rec, H output, int x, int y) {
          View expanded;
          if (coarse) {
            auto v = small.view(rec);
            expanded = recordPyrUp(rec, v, v.width * 2, v.height * 2);
          }
          Params u;
          u.offset[0] = ox;
          u.offset[1] = oy;
          u.offset[2] = bool(coarse);
          u.feed[2] = x;
          u.feed[3] = y;
          record(rec, restore ? Op::Restore : Op::Feed, r, u, fine.view(rec), expanded, restore ? View{} : previous.view(rec),
                 output);
        });
      },
      levelEdge(size(current), 48, !current->temporary() && !dest->temporary() && (!coarse || !coarse->temporary())));
}
void PanoGpu::feed(const Source& src, const PanoProjectionFrame& f, const PanoBytes& seam) {
  const auto extent = size(sums_.front());
  int phase = 1 << bands_, gap = 3 * phase;
  auto align = [&](int tl, int width, int start, int end) {
    int left = std::max(0, tl - start - gap) / phase * phase;
    int right = std::min(end, tl - start + width + gap);
    int span = roundUp(right - left, phase);
    left -= std::max(0, left + span - end);
    return std::pair{left, span};
  };
  auto [ox, w] = align(f.warped.x, f.warped.width, canvas_.x, extent.w);
  auto [oy, h] = align(f.warped.y, f.warped.height, canvas_.y, extent.h);
  if (w <= 0 || h <= 0)
    throw std::runtime_error("invalid bounded panorama feed extent");
  PanoRect feed{canvas_.x + ox, canvas_.y + oy, w, h};
  auto current = plane({w, h}, std::uint64_t(w / 2) * (h / 2) * 16);
  auto mask = bytesImage(seam);
  tiles({w, h}, [&](Window r) { project(current, src, f, feed, mask, {seam.width, seam.height}, r); });
  mask.reset();
  src.pixels->releaseDeviceWindows();
  for (int l = 0; l <= bands_; ++l) {
    Surface next;
    if (l < bands_) {
      next = plane({current->width() / 2, current->height() / 2});
      down(current, next);
    }
    band(current, next, sums_[l], ox >> l, oy >> l, false);
    current = std::move(next);
  }
}
void PanoGpu::blend() {
  for (auto& layer : sums_) {
    tiles(size(layer), [&](Window r) {
      auto input = read(layer, r);
      write(layer, r, [&](GpuRecorder& rec, H dst, int x, int y) {
        Params u;
        u.feed[2] = x;
        u.feed[3] = y;
        record(rec, Op::Normalize, r, u, input.view(rec), {}, {}, dst);
      });
    });
  }
  for (int l = bands_; l > 0; --l) {
    band(sums_[l - 1], sums_[l], sums_[l - 1], 0, 0, true);
    sums_[l].reset();
  }
}
// The original CPU largest-rectangle and Telea decisions consume reduced 8-bit
// masks. Transfer exactly their requested extent; keep the fine mask in alpha.
PanoBytes PanoGpu::blendedGuide(PanoRect crop, int w, int h, bool isMask) {
  Size full{crop.width, crop.height};
  double sx = double(full.w) / w, sy = double(full.h) / h;
  std::optional<AreaGrid> area;
  if (sx >= 1 && sy >= 1 && (sx != 1 || sy != 1))
    area = take(areaGrid(full.w, full.h, w, h, sx, sy));
  const auto fmt = isMask ? hal::Format::R32F : hal::Format::RGBA32F;
  int channels = isMask ? 1 : 3;
  PanoBytes mask{w, h, channels, std::vector<unsigned char>(std::size_t(w) * h * channels)};
  tiles(
      {w, h},
      [&](Window r) {
        Window raw = scaled(r, sx, sy, full, 1);
        auto src = read(sums_[0], {raw.x + crop.x, raw.y + crop.y, raw.width, raw.height});
        auto out = image({r.width, r.height}, fmt);
        group(
            [&](Core& core, hal::CommandList& cmd, GpuRecorder& rec) {
              Params u;
              u.offset[0] = crop.x;
              u.offset[1] = crop.y;
              u.params[0] = 255;
              auto input =
                  located(record(rec, isMask ? Op::Mask : Op::Decode, raw, u, src.view(rec), {}, {}, -1, fmt), raw, full);
              View reduced = input;
              if (area) {
                if (!prepareArea(core, cmd, rec, *area))
                  throw std::runtime_error(rec.err);
                reduced = recordArea(rec, input, r, *area);
              } else if (sx < 1 || sy < 1) {
                Params z;
                z.sizes[0] = full.w;
                z.sizes[1] = full.h;
                z.params[0] = float(sx);
                z.params[1] = float(sy);
                reduced = record(rec, Op::AreaExpand, r, z, input, {}, {}, -1, fmt);
              }
              Params z;
              z.offset[2] = sx == 2 && sy == 2;
              record(rec, isMask ? Op::Byte : Op::Guide, r, z, reduced, {}, {}, rec.g.external(out->image), fmt);
            },
            {out});
        auto values = take(download(out, false, Readback::Guide));
        for (int y = 0; y < r.height; ++y)
          for (int x = 0; x < r.width * channels; ++x)
            mask.pixels[(std::size_t(r.y + y) * w + r.x) * channels + x] =
                static_cast<unsigned char>(values[std::size_t(y) * r.width * channels + x]);
      },
      std::max(1, int(768 / std::max({1., sx, sy}))));
  return mask;
}
double PanoGpu::coverage(PanoRect crop) {
  double count = 0;
  tiles({crop.width, crop.height}, [&](Window r) {
    auto input = read(sums_[0], {crop.x + r.x, crop.y + r.y, r.width, r.height});
    auto partials = image({(r.width + 15) / 16, (r.height + 15) / 16});
    group(
        [&](Core&, hal::CommandList&, GpuRecorder& rec) {
          Params u;
          u.offset[0] = crop.x;
          u.offset[1] = crop.y;
          u.params[0] = 1;
          auto mask = record(rec, Op::Mask, r, u, input.view(rec), {}, {}, -1, hal::Format::R32F);
          auto reduced = recordStatistics(rec, mask, 0);
          if (!recordCopyWindow(rec, reduced, destination(rec, partials), {0, 0, reduced.width, reduced.height}, 0, 0))
            throw std::runtime_error(rec.err);
        },
        {partials});
    auto values = take(download(partials, true, Readback::Scalars));
    for (std::size_t i = 2; i < values.size(); i += 4)
      count += values[i];
  });
  return count / (double(crop.width) * crop.height);
}
Source PanoGpu::crop(PanoRect crop, const ShotMetadata& meta, const PanoBytes* fill, double* validFraction) {
  double count = 0;
  auto out = plane({crop.width, crop.height});
  Image painted;
  if (fill)
    painted = bytesImage(*fill);
  tiles(size(out), [&](Window r) {
    auto input = read(sums_[0], {r.x + crop.x, r.y + crop.y, r.width, r.height});
    Image partials;
    if (validFraction)
      partials = image({(r.width + 15) / 16, (r.height + 15) / 16});
    write(out, r, [&](GpuRecorder& rec, H target, int x, int y) {
      Params u;
      u.offset[0] = crop.x;
      u.offset[1] = crop.y;
      u.offset[2] = bool(painted);
      u.feed[2] = x;
      u.feed[3] = y;
      u.sizes[0] = crop.width;
      u.sizes[1] = crop.height;
      if (fill) {
        u.sizes[2] = fill->width;
        u.sizes[3] = fill->height;
      }
      if (partials) {
        Params mask;
        mask.offset[0] = crop.x;
        mask.offset[1] = crop.y;
        mask.params[0] = 1;
        auto valid = record(rec, Op::Mask, r, mask, input.view(rec), {}, {}, -1, hal::Format::R32F);
        auto reduced = recordStatistics(rec, valid, 0);
        auto dst = destination(rec, partials);
        if (!recordCopyWindow(rec, reduced, dst, {0, 0, reduced.width, reduced.height}, 0, 0))
          throw std::runtime_error(rec.err);
      }
      record(rec, Op::Decode, r, u, input.view(rec), painted ? external(rec, painted) : View{}, {}, target);
    });
    if (partials) {
      if (!completeDeviceImage(partials))
        throw std::runtime_error("Panorama mask generation changed");
      auto values = take(download(partials, true, Readback::Scalars));
      for (std::size_t i = 2; i < values.size(); i += 4)
        count += values[i];
    }
  });
  if (validFraction)
    *validFraction = count / (double(crop.width) * crop.height);
  auto stats = take(out->range(check()));
  Source result;
  result.sceneReferred = scene_;
  result.metadata = meta;
  result.metadata.sensorWidth = crop.width;
  result.metadata.sensorHeight = crop.height;
  result.pixels = take(out->publish(result.metadata, SourceRange{stats.minimum, stats.maximum, stats.finite}));
  return result;
}
std::unique_ptr<PanoPixels> makePano(const MergeControl& ctl) {
  if (!runtimeEnabled())
    return {};
  std::string error;
  auto ctx = sharedContext(&error);
  if (!ctx)
    return {};
  return std::make_unique<PanoGpu>(std::move(ctx), ctl);
}
}  // namespace
void installPanoBackend() { mergeutil::installPanoFactory(&makePano); }
}  // namespace dapple::engine::gpu::merge
