#include "hdr_gpu.h"
#include "src/merge/hdr_source.h"
#include "registration_gpu.h"
#include "source_gpu.h"
#include "merge_plane.h"
#include <cstdio>
#include "engine/exec/gpu_executor.h"
#include "engine/exec/gpu_runtime.h"
#include "src/pipeline/export_stream.h"
#include "src/image/resize_rows.h"
#include <algorithm>
#include <cmath>
#include <stdexcept>

namespace dapple::engine::gpu::merge {
namespace {
using namespace mergeutil;
template <class T>
T must(Result<T> value) {
  if (!value)
    throw std::runtime_error(value.error().message);
  return std::move(*value);
}
void must(Result<void> value) {
  if (!value)
    throw std::runtime_error(value.error().message);
}
constexpr int edge = 256;
int divUp(int n, int d) { return (n + d - 1) / d; }
struct Spatial {
  int w, h;
  Window all() const { return {0, 0, w, h}; }
};
Window pad(Window r, int halo, Spatial size, int phase = 1) {
  const int x = std::max(0, r.x - halo) / phase * phase, y = std::max(0, r.y - halo) / phase * phase;
  return {x, y, std::min(size.w, divUp(r.x + r.width + halo, phase) * phase) - x,
          std::min(size.h, divUp(r.y + r.height + halo, phase) * phase) - y};
}
template <class F>
void each(Spatial size, int tile, F&& process) {
  for (int y = 0; y < size.h; y += tile)
    for (int x = 0; x < size.w; x += tile)
      process(Window{x, y, std::min(tile, size.w - x), std::min(tile, size.h - y)});
}
Window scaled(Window r, double sx, double sy, Spatial full, int halo = 0) {
  const int x = std::clamp(int(std::floor(r.x * sx)) - halo, 0, full.w - 1),
            y = std::clamp(int(std::floor(r.y * sy)) - halo, 0, full.h - 1);
  return {x, y, std::clamp(int(std::ceil((r.x + r.width) * sx)) + halo, x + 1, full.w) - x,
          std::clamp(int(std::ceil((r.y + r.height) * sy)) + halo, y + 1, full.h) - y};
}
Window mapped(Window r, const HdrHomography& h, Spatial full) {
  double lx = INFINITY, ly = INFINITY, hx = -INFINITY, hy = -INFINITY;
  for (int x : {r.x, r.x + r.width - 1})
    for (int y : {r.y, r.y + r.height - 1}) {
      const double z = h[6] * x + h[7] * y + h[8], u = (h[0] * x + h[1] * y + h[2]) / z, v = (h[3] * x + h[4] * y + h[5]) / z;
      if (!std::isfinite(u) || !std::isfinite(v))
        throw std::runtime_error("invalid HDR homography");
      lx = std::min(lx, u);
      ly = std::min(ly, v);
      hx = std::max(hx, u);
      hy = std::max(hy, v);
    }
  const int x = int(std::clamp(std::floor(lx) - 4., 0., double(full.w - 1))),
            y = int(std::clamp(std::floor(ly) - 4., 0., double(full.h - 1)));
  return {x, y, int(std::clamp(std::ceil(hx) + 5., double(x + 1), double(full.w))) - x,
          int(std::clamp(std::ceil(hy) + 5., double(y + 1), double(full.h))) - y};
}
View place(View v, Window win, Spatial full) {
  v.width = win.width;
  v.height = win.height;
  v.originX = win.x;
  v.originY = win.y;
  v.fullWidth = full.w;
  v.fullHeight = full.h;
  return v;
}
enum Op {
  Nearest,
  Validity,
  Registration,
  Median,
  Ratio,
  Cells,
  Ghost,
  DilateX,
  DilateY,
  BlurX,
  BlurY,
  LinearSum,
  LinearFinal,
  Gamma,
  MertensWeight,
  Band,
  Rebuild,
  DecodeGamma,
  AreaExpand,
  Coverage
};
struct U {
  int box[4]{}, a[4]{}, b[4]{}, full[4]{}, dst[4]{}, backing[4]{};
  float params[4]{}, extra[4]{}, matrix[3][4]{}, low[3][4]{};
};
View run(GpuRecorder& rec, Op mode, Window box, View a, View b, View c, View d, U u, hal::Format format = hal::Format::RGBA32F,
         H target = -1) {
  if (!a)
    throw std::runtime_error(rec.err.empty() ? "missing HDR pass input" : rec.err);
  if (!b)
    b = a;
  if (!c)
    c = a;
  if (!d)
    d = a;
  auto layout = [](int out[4], View v) {
    out[0] = v.originX;
    out[1] = v.originY;
    out[2] = v.width;
    out[3] = v.height;
  };
  layout(u.a, a);
  layout(u.b, b);
  u.box[0] = box.x;
  u.box[1] = box.y;
  u.box[2] = box.width;
  u.box[3] = box.height;
  const char* shader = format == hal::Format::R32F ? "hdr_scalar" : "hdr_merge";
  auto pipe = rec.pl(shader, {{0, int(mode)}});
  if (!pipe)
    throw std::runtime_error(rec.err);
  const H output = target < 0 ? rec.g.transient(format, box.width, box.height) : target;
  rec.g.dispatch(
      shader, pipe,
      {GpuGraph::R(a.handle), GpuGraph::R(b.handle), GpuGraph::R(c.handle), GpuGraph::R(d.handle), GpuGraph::W(output)},
      rec.gx(box.width), rec.gy(box.height), &u, sizeof u);
  return {output, box.width, box.height, format, box.x, box.y, u.full[0], u.full[1]};
}
View hdrWarp(GpuRecorder& rec, View f, Window request, Spatial size, const HdrHomography& matrix, U u) {
  for (int i = 0; i < 9; ++i) {
    const float high = float(matrix[i]);
    u.matrix[i / 3][i % 3] = high;
    u.low[i / 3][i % 3] = float(matrix[i] - double(high));
  }
#ifdef DAPPLE_HAVE_KLEIDICV_WARP
  u.extra[3]=size.w>=8?1.f:0.f;
#endif
  u.matrix[0][3] = float(std::min(1024 / std::min(16, size.h), size.w));
  auto mask = run(rec, Coverage, pad(request, 2, size), f, {}, {}, {}, u, hal::Format::R32F);
  f = recordWarp(rec, f, request, matrix, Interpolation::Lanczos4);
  return run(rec, Validity, request, f, mask, {}, {}, u);
}
struct Input {
  Image image;
  Window request, working, storage;
  Spatial raw;
  const HdrFrame* frame;
  bool resident = false;
};
// An accumulator uses the native image directly while resident. Only the
// oversized levels acquire bounded, four-channel tiles from the shared Plane.
struct Packed {
  Spatial size;
  Image image;
  std::shared_ptr<Plane> spill;
  Image readTarget, writeTarget;
};
struct ReadTile {
  Image image;
  Window location;
  Spatial size;
  View view(GpuRecorder& rec) const { return place(external(rec, image), location, size); }
};
struct Update {
  ReadTile before;
  Image output;
  Window core;
  bool temporary;
  void offsets(U& u) const {
    u.backing[0] = before.location.x;
    u.backing[1] = before.location.y;
    u.dst[0] = temporary ? 0 : core.x;
    u.dst[1] = temporary ? 0 : core.y;
  }
};
class HdrGpu final : public HdrPixels {
 public:
  HdrGpu(std::shared_ptr<Context> context, const MergeControl& control)
      : ctx_(std::move(context)), epoch_(ctx_->epoch()), control_(control) {}
  ~HdrGpu() override {
    base_.source.pixels.reset();
    currentTarget_.reset();
    baseTarget_.reset();
    sums_.clear();
    baseCells_ = {};
    ghost_ = {};
    try {
      (void)collectDeviceSources(ctx_);
    } catch (...) {
    }
  }
  std::uint64_t inputReserve(int width, int height, bool align) const override {
    if (!sums_.empty())
      return workingReserve_;
    // Before the first input is complete, its scene/display mode is unknown.
    // Reserve the full packed pyramid and its active coarse reconstruction.
    const std::uint64_t pixels = std::uint64_t(width) * height;
    const double scale = std::min(1., 3000. / std::max(width, height));
    const std::uint64_t reg = align ? std::uint64_t(std::ceil(width * scale) * std::ceil(height * scale)) * 120 : 0;
    return pixels * 22 + (32ull << 20) + std::max<std::uint64_t>(reg, pixels + 12ull * 1024 * 1024);
  }
  void begin(const HdrFrame& base, int factor, bool deghost, bool align, bool fusedGray) override {
    fusedGray_ = fusedGray;
    base_ = base;
    size_ = {base.width, base.height};
    factor_ = factor;
    transfers_ = base.source.pixels->transfers();
    if (!transfers_)
      transfers_ = std::make_shared<SourceTransfers>();
    cell_ = {divUp(size_.w, factor), divUp(size_.h, factor)};
    const int levels = base.source.sceneReferred ? 0 : int(std::log(float(std::min(size_.w, size_.h))) / std::log(2.f));
    sizes_.push_back(size_);
    for (int i = 0; i < levels; ++i) {
      const auto last = sizes_.back();
      sizes_.push_back({divUp(last.w, 2), divUp(last.h, 2)});
    }
    split_ = std::min(3, levels);
    const auto limit = ctx_->core().dev().caps().maxImage2D;
    const auto fitsExtent = [&](Spatial s) { return std::max(s.w, s.h) <= int(limit); };
    const auto bytes = [](Spatial s, int texel) { return std::uint64_t(s.w) * s.h * texel; };
    const auto available = xstream::gpuBudget().bytes;
    std::uint64_t all = 0;
    for (auto s : sizes_)
      all += bytes(s, 16);
    int spills = 0;
    // ECC keeps float gradients, warped images, coordinate grids and its eight-column Jacobian.
    const auto guidePixels = [&](int bound) {
      const double scale = std::min(1., double(bound) / std::max(size_.w, size_.h));
      return std::uint64_t(std::max(1., std::ceil(size_.w * scale))) * std::uint64_t(std::max(1., std::ceil(size_.h * scale)));
    };
    const std::uint64_t registration = align ? guidePixels(3000) * 100 + guidePixels(1600) * 20 : 0;
    const bool lowSpill =
        deghost && (!fitsExtent(cell_) || !xstream::fitsAdditional(available, bytes(cell_, 20), registration + (32ull << 20)));
    const auto low = deghost && !lowSpill ? bytes(cell_, 20) : 0;
    // Advance only the tiled/whole split; the mathematical pyramid keeps every level.
    auto scratch = [&] {
      const int phase = 1 << split_;
      const std::int64_t side = std::max(edge, phase) + std::int64_t(8) * phase + 2;
      const Spatial working{int(std::min<std::int64_t>(size_.w, side)), int(std::min<std::int64_t>(size_.h, side))};
      return (32ull << 20) + std::max(registration, bytes(working, 112) + (levels ? bytes(sizes_[split_], 48) : 0));
    };
    while (spills < int(sizes_.size()) &&
           (!fitsExtent(sizes_[spills]) || !xstream::fitsAdditional(available, all + low, scratch()))) {
      all -= bytes(sizes_[spills++], 16);
      if (levels && spills > split_ && split_ < levels)
        ++split_;
    }
    if (!xstream::fitsAdditional(available, all + low, scratch()) || (levels && spills > split_))
      throw std::runtime_error("HDR tile scratch exceeds shared memory budget");
    workingReserve_ = scratch();
    for (int i = 0; i < int(sizes_.size()); ++i)
      sums_.push_back(packed(sizes_[i], i < spills));
    if (deghost) {
      baseCells_ = packed(cell_, lowSpill);
      ghost_ = packed(cell_, lowSpill, hal::Format::R32F);
      each(cell_, std::max(1, edge / factor_), [&](Window r) {
        auto input = get(base, cellSource(r), currentTarget_);
        auto target = update(baseCells_, r, r, false);
        group(
            [&](Core&, hal::CommandList&, GpuRecorder& rec) { recordCells(rec, input, r, 1., target.output, target.temporary); });
        commit(baseCells_, target);
      });
    }
    if (spills || lowSpill)
      std::fprintf(stderr, "HDR packed spill: levels=%d analysis=%d budget=%llu maxImage2D=%u\n", spills, int(lowSpill),
                   (unsigned long long)available, limit);
  }
  HdrGuide registration(const HdrFrame& frame, int w, int h, double gain) override {
    Spatial small{w, h};
    double sx = double(size_.w) / w, sy = double(size_.h) / h;
    std::optional<AreaGrid> area;
    if (sx >= 1 && sy >= 1 && (size_.w != w || size_.h != h))
      area = must(areaGrid(size_.w, size_.h, w, h, sx, sy));
    auto guide = alloc(small, hal::Format::R32F);
    // Largest representable luma for which the original double gain predicate holds.
    float limit = float(.97 / gain);
    if (double(limit) * gain >= .97)
      limit = std::nextafter(limit, -INFINITY);
    // Transfer only gray and validity. Bound source footprints as well as output dimensions.
    each(small, std::max(1, std::min(256, int(512 / std::max({1., sx, sy})))), [&](Window r) {
      const auto win = scaled(r, sx, sy, size_, 1);
      auto input = get(frame, win, currentTarget_);
      group([&](Core& core, hal::CommandList& command, GpuRecorder& rec) {
        View image = read(rec, input, true);
        if (area) {
          if (!prepareArea(core, command, rec, *area))
            throw std::runtime_error(rec.err);
          image = recordArea(rec, image, r, *area);
        } else if (sx < 1 || sy < 1) {
          U u = uniform();
          u.params[0] = float(sx);
          u.params[1] = float(sy);
          u.dst[2] = size_.w;
          u.dst[3] = size_.h;
          image = run(rec, AreaExpand, r, image, {}, {}, {}, u);
        }
        U u = uniform();
        u.params[0] = limit;
        u.dst[0] = r.x;
        u.dst[1] = r.y;
        run(rec, Registration, r, image, {}, {}, {}, u, hal::Format::R32F, rec.g.external(guide->image));
      });
    });
    if (!completeDeviceImage(guide))
      throw std::runtime_error("HDR guide generation changed");
    HdrGuide out{w, h};
    out.gray = must(download(guide, false, Readback::Guide));
    out.valid.resize(out.gray.size());
    for (std::size_t i = 0; i < out.gray.size(); ++i) {
      const float sample = out.gray[i];
      out.valid[i] = std::signbit(sample) ? 0 : 255;
      out.gray[i] = std::pow(std::clamp(float(std::abs(sample) * gain), 0.f, 1.f), 1.f / 2.2f);
    }
    return out;
  }
  Result<double> ecc(int width,int height,std::span<const float> base,std::span<const float> frame,
                     std::span<const unsigned char> mask,std::array<float,9>& h,bool affine,
                     int iterations,double epsilon) override {
    auto guide=[&](std::span<const float> data)->Result<Image>{
      auto image=allocateDeviceImage(ctx_,width,height,hal::Format::R32F,false,transfers_);
      if(!image)return std::unexpected(image.error());
      auto uploaded=uploadDeviceFloats(*image,data,checkpoint());
      if(!uploaded)return std::unexpected(uploaded.error());
      return *image;
    };
    auto a=guide(base);if(!a)return std::unexpected(a.error());
    auto b=guide(frame);if(!b)return std::unexpected(b.error());
    std::vector<float> valid(mask.begin(),mask.end());
    auto m=guide(valid);if(!m)return std::unexpected(m.error());
    return transformECC(*a,*b,*m,h,affine?EccMotion::Affine:EccMotion::Homography,iterations,epsilon,checkpoint());
  }
  double median(const HdrFrame& frame) override {
    auto values = samples(frame, false);
    return values.empty() ? 0. : middle(values);
  }
  bool ratio(const HdrFrame& frame, double& value, std::size_t& count) override {
    auto values = samples(frame, true);
    count = values.size();
    if (count < 1500)
      return false;
    value = middle(values);
    return value > 0;
  }
  double deghost(const HdrFrame& frame, double k, float iso, HdrGhostParams gp) override {
    double total = 0.;
    each(cell_, std::max(1, edge / factor_), [&](Window r) {
      const auto expanded = pad(r, gp.dilate + 1, cell_), baseWin = pad(expanded, 1, cell_);
      auto input = get(frame, cellSource(expanded), currentTarget_);
      auto base = tile(baseCells_, baseWin);
      auto target = update(ghost_, r, r, false);
      group([&](Core&, hal::CommandList&, GpuRecorder& rec) {
        U u = uniform(cell_);
        u.full[2] = factor_;
        u.full[3] = gp.dilate;
        u.params[0] = float(k);
        u.params[1] = iso;
        u.params[2] = gp.nsig;
        u.params[3] = gp.tolRel;
        u.extra[0] = gp.tolGrad;
        auto current = recordCells(rec, input, expanded, k);
        auto f = run(rec, Ghost, expanded, base.view(rec), current, {}, {}, u, hal::Format::R32F);
        for (auto op : {DilateX, DilateY, BlurX})
          f = run(rec, op, expanded, f, {}, {}, {}, u, hal::Format::R32F);
        target.offsets(u);
        run(rec, BlurY, r, f, {}, {}, {}, u, target.output->image.fmt, rec.g.external(target.output->image));
      });
      commit(ghost_, target);
      if (ghost_.spill)
        total += must(statistics(target.output, checkpoint(), 0)).sum;
    });
    if (!ghost_.spill)
      total = must(statistics(ghost_.image, checkpoint(), 0)).sum;
    return total / (double(cell_.w) * cell_.h);
  }
  void accumulate(const HdrFrame& frame, double k, bool base, bool useGhost) override {
    each(size_, edge, [&](Window win) {
      auto input = get(frame, win, currentTarget_);
      auto target = update(sums_[0], win, win);
      ReadTile ghost;
      if (useGhost) {
        Window r = scaled(win, 1. / factor_, 1. / factor_, cell_, 2);
        ghost = tile(ghost_, r);
      }
      group([&](Core&, hal::CommandList&, GpuRecorder& rec) {
        auto f = read(rec, input), sum = target.before.view(rec);
        U u = uniform();
        target.offsets(u);
        u.dst[2] = cell_.w;
        u.dst[3] = cell_.h;
        if (useGhost) {
          u.backing[2] = ghost.location.x;
          u.backing[3] = ghost.location.y;
        }
        u.full[2] = factor_;
        u.full[3] = (frame.warp ? 1 : 0) | (useGhost ? 2 : 0) | (base ? 4 : 0);
        u.params[0] = float(k);
        run(rec, LinearSum, win, f, {}, useGhost ? ghost.view(rec) : View{}, sum, u, sum.format,
            rec.g.external(target.output->image));
      });
      commit(sums_[0], target);
    });
    releaseWindows(frame);
  }
  void mertens(const HdrFrame& frame, bool weightsOnly) override;
  Source finish(double& maximum) override;

 private:
  void check() const {
    if (control_.cancelled())
      throw std::runtime_error("cancelled");
  }
  Checkpoint checkpoint() const {
    return [this] { check(); };
  }
  Image alloc(Spatial s, hal::Format format = hal::Format::RGBA32F) {
    return must(allocateDeviceImage(ctx_, s.w, s.h, format, base_.source.sceneReferred, transfers_));
  }
  template <class F>
  void group(F&& f, const std::vector<Image>& published = {}) {
    check();
    must(execute(
        ctx_, epoch_,
        [&](Core& core, hal::CommandList& command, GpuRecorder& rec) -> Result<void> {
          f(core, command, rec);
          if (!rec.err.empty())
            return fail(rec.err);
          return {};
        },
        published, checkpoint()));
  }
  Packed packed(Spatial sz, bool spill, hal::Format fmt = hal::Format::RGBA32F) {
    Packed p{sz};
    if (spill)
      p.spill = must(Plane::create(ctx_, sz.w, sz.h, base_.source.sceneReferred, transfers_, true));
    else
      p.image = must(constant(ctx_, sz.w, sz.h, fmt == hal::Format::R32F, 0, transfers_, base_.source.sceneReferred));
    return p;
  }
  ReadTile tile(Packed& p, Window r) {
    if (!p.spill)
      return {p.image, p.size.all(), p.size};
    return {must(p.spill->load(r, p.readTarget, checkpoint())), r, p.size};
  }
  Update update(Packed& p, Window input, Window core, bool readExisting = true) {
    ReadTile before;
    if (readExisting)
      before = tile(p, input);
    if (!p.spill)
      return {std::move(before), p.image, core, false};
    must(reuseTarget(p.writeTarget, ctx_, core.width, core.height, hal::Format::RGBA32F, base_.source.sceneReferred, transfers_));
    auto window = std::make_shared<DeviceImageLease>(*p.writeTarget);
    window->width = core.width;
    window->height = core.height;
    window->completed = std::make_shared<std::atomic<bool>>(false);
    return {std::move(before), std::move(window), core, true};
  }
  void commit(Packed& p, const Update& target) {
    if (!p.spill)
      return;
    if (!completeDeviceImage(target.output))
      throw std::runtime_error("HDR tile generation changed");
    must(p.spill->store(target.core, target.output, checkpoint()));
  }
  U uniform() const { return uniform(size_); }
  U uniform(Spatial s) const {
    U u;
#if defined(__ANDROID__) && defined(__aarch64__)
    u.extra[2]=1.f;
#endif
    u.full[0] = s.w;
    u.full[1] = s.h;
#if defined(__aarch64__) || defined(_M_ARM64)
    // The native makeReg/estimateRatio scalar expression contracts R into G,
    // then B into that intermediate. Keep the registration guide identical.
    u.extra[1]=1.f;
#endif
    return u;
  }
  Input get(const HdrFrame& frame, Window win, Image& target) {
    check();
    const Spatial raw{frame.source.pixels->width(), frame.source.pixels->height()};
    Window working = frame.warp ? mapped(win, *frame.warp, size_) : win;
    Window storage = scaled(working, double(raw.w) / size_.w, double(raw.h) / size_.h, raw);
    if (auto resident = frame.source.pixels->deviceImage())
      return {std::move(resident), win, working, storage, raw, &frame, true};
    return {must(sourceWindow(frame.source, storage, target, checkpoint())), win, working, storage, raw, &frame};
  }
  View read(GpuRecorder& rec, const Input& in, bool bounded = false) {
    auto f = external(rec, in.image);
    const bool needSection = bounded || in.raw.w != size_.w || in.raw.h != size_.h;
    if (in.resident && !needSection)
      f = place(f, in.raw.all(), in.raw);
    if (in.resident && needSection && (in.storage.width != in.raw.w || in.storage.height != in.raw.h)) {
      View local{rec.g.transient(f.format, in.storage.width, in.storage.height), in.storage.width, in.storage.height, f.format};
      if (!recordCopyWindow(rec, f, local, in.storage, 0, 0))
        throw std::runtime_error(rec.err);
      f = local;
    }
    if (!in.resident || needSection)
      f = place(f, in.storage, in.raw);
    if (in.raw.w != size_.w || in.raw.h != size_.h) {
      auto geo = ::dapple::resize::geom(in.raw.w, in.raw.h, std::max(size_.w, size_.h));
      if (in.raw.w > size_.w && geo.dw == size_.w && geo.dh == size_.h)
        f = recordBox(rec, f, in.working, size_.w, size_.h);
      else {
        U u = uniform();
        u.params[0] = float(double(in.raw.w) / size_.w);
        u.params[1] = float(double(in.raw.h) / size_.h);
        u.dst[2] = in.raw.w;
        u.dst[3] = in.raw.h;
        f = run(rec, Nearest, in.working, f, {}, {}, {}, u);
      }
    }
    if (in.frame->warp) {
      const auto& matrix = *in.frame->warp;
      U u = uniform();
      f = hdrWarp(rec, f, in.request, size_, matrix, u);
    }
    return f;
  }
  static float middle(std::vector<float>& samples) {
    auto mid = samples.begin() + samples.size() / 2;
    std::nth_element(samples.begin(), mid, samples.end());
    return *mid;
  }
  std::vector<float> samples(const HdrFrame& frame, bool needRatio) {
    const int step = std::max(1, int(std::sqrt(double(size_.w) * size_.h / (needRatio ? 400000. : 100000.))));
    Spatial grid{divUp(size_.w - step / 2, step), divUp(size_.h - step / 2, step)};
    if (grid.w <= 0 || grid.h <= 0)
      return {};
    std::vector<float> values;
    const int limit = int(ctx_->core().dev().caps().maxImage2D);
    each(grid, limit, [&](Window chunk) {
      Spatial extent{chunk.width, chunk.height};
      auto result = alloc(extent, hal::Format::R32F);
      each(extent, std::max(1, edge / step), [&](Window local) {
        Window r{local.x + chunk.x, local.y + chunk.y, local.width, local.height};
        Window win{r.x * step + step / 2, r.y * step + step / 2, (r.width - 1) * step + 1, (r.height - 1) * step + 1};
        auto input = get(frame, win, currentTarget_);
        std::optional<Input> base;
        if (needRatio)
          base = get(base_, win, baseTarget_);
        group([&](Core&, hal::CommandList&, GpuRecorder& rec) {
          U u = uniform();
          u.full[2] = step;
          u.full[3] = bool(frame.warp);
          u.dst[0] = local.x;
          u.dst[1] = local.y;
          run(rec, needRatio ? Ratio : Median, r, read(rec, input), base ? read(rec, *base) : View{}, {}, {}, u,
              hal::Format::R32F, rec.g.external(result->image));
        });
      });
      if (!completeDeviceImage(result))
        throw std::runtime_error("HDR sample generation changed");
      auto collected = must(download(result, false, Readback::Scalars));
      values.insert(values.end(), collected.begin(), collected.end());
    });
    values.erase(std::remove_if(values.begin(), values.end(), [](float v) { return !std::isfinite(v); }), values.end());
    return values;
  }
  Window cellSource(Window r) const {
    return {r.x * factor_, r.y * factor_, std::min(size_.w - r.x * factor_, r.width * factor_),
            std::min(size_.h - r.y * factor_, r.height * factor_)};
  }
  View recordCells(GpuRecorder& rec, const Input& input, Window r, double k, Image output = {}, bool local = true) {
    U u = uniform();
    u.full[2] = factor_;
    u.full[3] = bool(input.frame->warp);
    u.params[0] = float(k);
    if (!local) {
      u.dst[0] = r.x;
      u.dst[1] = r.y;
    }
    auto cells =
        run(rec, Cells, r, read(rec, input), {}, {}, {}, u, hal::Format::RGBA32F, output ? rec.g.external(output->image) : -1);
    return place(cells, r, cell_);
  }
  void releaseWindows(const HdrFrame& frame) {
    frame.source.pixels->releaseDeviceWindows();
    base_.source.pixels->releaseDeviceWindows();
    currentTarget_.reset();
    baseTarget_.reset();
  }
  std::shared_ptr<Context> ctx_;
  std::uint64_t epoch_;
  const MergeControl& control_;
  std::uint64_t workingReserve_ = 0;
  std::shared_ptr<SourceTransfers> transfers_;
  HdrFrame base_;
  Spatial size_{}, cell_{};
  int factor_ = 1, split_ = 0;
  bool fusedGray_ = false;
  std::vector<Spatial> sizes_;
  std::vector<Packed> sums_;
  Image currentTarget_, baseTarget_;
  Packed baseCells_{}, ghost_{};
};

void HdrGpu::mertens(const HdrFrame& frame, bool weightsOnly) {
  const int phase = 1 << split_;
  Image coarse;
  const bool single = sizes_.size() == 1;
  if (!weightsOnly && !single)
    coarse = alloc(sizes_[split_]);
  auto band = [&](GpuRecorder& rec, View current, View up, int level, const Update& target) {
    U u = uniform(sizes_[level]);
    u.full[3] = bool(up);
    target.offsets(u);
    auto sum = target.before.view(rec);
    run(rec, Band, target.core, current, up, {}, sum, u, hal::Format::RGBA32F, rec.g.external(target.output->image));
  };
  each(size_, std::max(edge, phase), [&](Window core) {
    // Align all fine cores to the phase of the coarsest tiled level.
    const Window fine = weightsOnly || single ? core : pad(core, 4 * phase, size_, phase);
    const Window outer = pad(fine, 1, size_);
    auto input = get(frame, outer, currentTarget_);
    std::optional<Input> base;
    if (frame.warp)
      base = get(base_, outer, baseTarget_);
    std::vector<Update> targets;
    const int bands = weightsOnly || single ? 1 : split_;
    for (int level = 0; level < bands; ++level) {
      int f = 1 << level;
      Window dest{core.x / f, core.y / f, divUp(core.width, f), divUp(core.height, f)};
      targets.push_back(update(sums_[level], level == 0 ? fine : dest, dest));
    }
    group([&](Core&, hal::CommandList&, GpuRecorder& rec) {
      auto image = read(rec, input);
      U u = uniform();
      u.full[3] = bool(frame.warp);
      auto gamma = run(rec, Gamma, outer, image, base ? read(rec, *base) : View{}, {}, {}, u);
      auto denominators = targets[0].before.view(rec);
      u.backing[0] = denominators.originX;
      u.backing[1] = denominators.originY;
      u.full[3] = !weightsOnly;
      u.extra[0] = fusedGray_ ? 1.f : 0.f;
      if (weightsOnly) {
        targets[0].offsets(u);
        run(rec, MertensWeight, core, gamma, {}, {}, denominators, u, denominators.format,
            rec.g.external(targets[0].output->image));
        return;
      }
      auto current = run(rec, MertensWeight, fine, gamma, {}, {}, denominators, u);
      if (single) {
        band(rec, current, {}, 0, targets[0]);
        return;
      }
      for (int level = 0; level < split_; ++level) {
        auto next = recordPyrDown(rec, current);
        auto up = recordPyrUp(rec, next, current.width, current.height);
        band(rec, current, up, level, targets[level]);
        current = next;
      }
      View target{rec.g.external(coarse->image), coarse->width, coarse->height, hal::Format::RGBA32F};
      Window local{(core.x - fine.x) / phase, (core.y - fine.y) / phase, divUp(core.width, phase), divUp(core.height, phase)};
      if (!recordCopyWindow(rec, current, target, local, core.x / phase, core.y / phase))
        throw std::runtime_error(rec.err);
    });
    for (int i = 0; i < bands; ++i)
      commit(sums_[i], targets[i]);
  });
  if (!weightsOnly && !single) {
    if (!completeDeviceImage(coarse))
      throw std::runtime_error("Mertens coarse image generation changed");
    group([&](Core&, hal::CommandList&, GpuRecorder& rec) {
      auto current = external(rec, coarse);
      for (std::size_t level = split_; level < sizes_.size(); ++level) {
        View next, up;
        if (level + 1 < sizes_.size()) {
          next = recordPyrDown(rec, current);
          up = recordPyrUp(rec, next, current.width, current.height);
        }
        const auto& p = sums_[level];
        Update target{{p.image, p.size.all(), p.size}, p.image, p.size.all(), false};
        band(rec, current, up, int(level), target);
        current = next;
      }
    });
  }
  releaseWindows(frame);
}
Source HdrGpu::finish(double& maximum) {
  baseCells_ = {};
  ghost_ = {};
  releaseWindows(base_);
  for (int level = int(sums_.size()) - 2; level >= 0; --level) {
    auto& fine = sums_[level];
    auto& coarse = sums_[level + 1];
    each(fine.size, fine.spill || coarse.spill ? edge : 1024, [&](Window win) {
      auto target = update(fine, win, win);
      auto readCoarse = tile(coarse, scaled(win, .5, .5, coarse.size, 2));
      group([&](Core&, hal::CommandList&, GpuRecorder& rec) {
        U u = uniform(fine.size);
        target.offsets(u);
        u.dst[2] = coarse.size.w;
        u.dst[3] = coarse.size.h;
        run(rec, Rebuild, win, target.before.view(rec), readCoarse.view(rec), {}, {}, u, hal::Format::RGBA32F,
            rec.g.external(target.output->image));
      });
      commit(fine, target);
    });
    coarse = {};
  }
  auto& result = sums_.front();
  SourceRange range{INFINITY, -INFINITY, 0};
  auto collect = [&](const Image& image) {
    const auto stats = must(statistics(image, checkpoint()));
    range.minimum = std::min(range.minimum, stats.minimum);
    range.maximum = std::max(range.maximum, stats.maximum);
    range.finiteValues += stats.finite;
  };
  each(size_, result.spill ? edge : 1024, [&](Window win) {
    auto target = update(result, win, win);
    group([&](Core&, hal::CommandList&, GpuRecorder& rec) {
      U u = uniform();
      target.offsets(u);
      run(rec, base_.source.sceneReferred ? LinearFinal : DecodeGamma, win, target.before.view(rec), {}, {}, {}, u,
          hal::Format::RGBA32F, rec.g.external(target.output->image));
    });
    commit(result, target);
    if (result.spill)
      collect(target.output);
  });
  if (!result.spill)
    collect(result.image);
  maximum = std::max(0., double(range.maximum));
  if (maximum <= 1e-6)
    throw std::runtime_error("Merge produced an empty (black) image");
  Source out;
  out.metadata = base_.source.metadata;
  out.sceneReferred = base_.source.sceneReferred;
  if (result.spill)
    out.pixels = must(result.spill->publish(out.metadata, range));
  else
    out.pixels = std::make_shared<DeviceSourceStore>(result.image, out.metadata, DeviceSourceStore::Materialize{}, range);
  return out;
}
}  // namespace
std::unique_ptr<mergeutil::HdrPixels> makeHdrPixels(const MergeControl& control) {
  if (!runtimeEnabled())
    return {};
  std::string error;
  auto context = sharedContext(&error);
  if (!context)
    return {};
  return std::make_unique<HdrGpu>(std::move(context), control);
}
void installHdrBackend() { mergeutil::installHdrFactory(&makeHdrPixels); }
}  // namespace dapple::engine::gpu::merge
