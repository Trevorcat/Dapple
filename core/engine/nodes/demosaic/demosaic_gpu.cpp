#include "engine/nodes/demosaic/demosaic_gpu.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>

#include <memory>
#include <mutex>

#include "engine/exec/gpu_runtime.h"
#include "engine/exec/gpu_executor.h"
#include "engine/exec/device_source.h"
#include "engine/exec/sched_diag.h"
#include <cstdio>
#include <filesystem>
#include <map>
#if defined(__ANDROID__)
#include <android/log.h>
#elif defined(__APPLE__)
#include <os/log.h>
#endif
#include "engine/hal/select.h"
#include "engine/nodes/demosaic/demosaic_backend.h"
#include "engine/nodes/gpu_common.h"

namespace dapple::demosaic {

namespace {
using Clock = std::chrono::steady_clock;
double msSince(Clock::time_point t) { return std::chrono::duration<double, std::milli>(Clock::now() - t).count(); }
constexpr std::uint64_t kWaitNs = 30ull * 1000 * 1000 * 1000;
std::atomic<void (*)()>& tileBoundaryHook() {
  static std::atomic<void (*)()> hook{nullptr};
  return hook;
}

struct U {
  std::int32_t dims[4], org[4], io[4];
  std::uint32_t cfa[4];
  float wb[4], sc[4], m0[4], m1[4], m2[4];
};
static_assert(sizeof(U) == 144, "std140 layout of the demosaic uniform block");

inline int pmod(int a, int n) { return ((a % n) + n) % n; }
constexpr int kHalfTab = 40 + 4096 + 576 + 144;     // first float of the half-resolution tables in the table buffer (demosaic_half.comp: HT)
constexpr int kTapMask = 40 + 4096;                  // X-Trans colour-difference tap masks: 576 (demosaic_xtrans.comp MODE 1)
constexpr int kTapW = kHalfTab + 1728 * 2 + 576;     // their base weights per (direction, mask bit): 196
constexpr int kTapOff = kTapW + 196;                 // the patch offset of each mask bit: 49
constexpr int kTabFloats = kTapOff + 49;

[[maybe_unused]] float halfToFloat(std::uint16_t h) {  // not used where __fp16 converts in hardware (aarch64)
  const std::uint32_t s = (h >> 15) & 1u, e = (h >> 10) & 0x1Fu, m = h & 0x3FFu;
  std::uint32_t f;
  if (e == 0) {
    if (m == 0) f = s << 31;
    else {
      int ee = -1;
      std::uint32_t mm = m;
      do { ++ee; mm <<= 1; } while (!(mm & 0x400u));
      f = (s << 31) | (std::uint32_t(127 - 15 - ee) << 23) | ((mm & 0x3FFu) << 13);
    }
  } else if (e == 31) {
    f = (s << 31) | 0x7F800000u | (m << 13);
  } else {
    f = (s << 31) | ((e + 127 - 15) << 23) | (m << 13);
  }
  float r;
  std::memcpy(&r, &f, 4);
  return r;
}
}  // namespace

struct GpuDemosaic::Impl {
  hal::Device* dev = nullptr;
  std::shared_ptr<Access> access;
  struct Scope {
    std::unique_ptr<Access::Turn> turn;
    bool ok;
    Scope(Impl& owner, bool cleanup, std::string& error)
        : turn(owner.access ? owner.access->acquire(cleanup, error) : nullptr), ok(!owner.access || bool(turn)) {}
    explicit operator bool() const { return ok; }
  };
  bool half = false;
  int lx = 16, ly = 16, rwg = 256;
  int tile = 0, period = 0;
  hal::BufferH staging, mosaic, tab, tabDev, S, G, D, Hh, readback, readback2;  // two read-back buffers: the host converts tile n while the device renders tile n + 1
  hal::ImageH out;
  hal::PipelineH pScale, pG, pC, pH, pO;
  Cfa cfa = Cfa::Bayer;
  int xt = 1, extra = 0;
  bool hf = false;  // half-resolution path (Desc::half): window = 2 x tile + 6, two passes (scale, reconstruction)
  bool deviceOutput = false;
  void release() {
    for (hal::BufferH* b : {&staging, &mosaic, &tab, &tabDev, &S, &G, &D, &Hh, &readback, &readback2})
      if (*b) dev->destroy(*b);
    if (out) dev->destroy(out);
    tile = 0;
  }
};

std::unique_ptr<GpuDemosaic> GpuDemosaic::create(hal::Device& dev, bool half, std::string& err,
                                             std::shared_ptr<Access> access) {
  std::unique_ptr<GpuDemosaic> g(new GpuDemosaic);
  g->p_ = std::make_unique<Impl>();
  g->p_->dev = &dev;
  g->p_->access = std::move(access);
  g->p_->half = half;
  Impl::Scope scope(*g->p_, false, err);
  if (!scope) return nullptr;
  engine::gpu::workgroupShape(dev.caps(), g->p_->lx, g->p_->ly, g->p_->rwg);
  (void)err;
  return g;
}

GpuDemosaic::~GpuDemosaic() {
  if (p_) {
    Impl::Scope scope(*p_, true, err_);
    if (!scope) return;
    p_->dev->waitIdle();
    p_->release();
  }
}

hal::Status GpuDemosaic::run(const Desc& d, Rect roi, float* out, std::size_t strideFloats, int tile, GpuStats* st,
                            const DeviceOutput* deviceOutput) {
  using hal::Status;
  Impl& P = *p_;
  hal::Device& dev = *P.dev;
  const auto tAll = Clock::now();
  GpuStats local;
  GpuStats& S_ = st ? *st : local;
  S_ = GpuStats{};
  struct WaitTimer {
    Impl& owner; GpuStats& stats; double before;
    ~WaitTimer() { if (owner.access) stats.turnWaitMs = owner.access->waitedMs() - before; }
  } waitTimer{P, S_, P.access ? P.access->waitedMs() : 0};
  if (roi.empty()) return Status::Ok;
  if (deviceOutput && (out || !deviceOutput->image || deviceOutput->owner != &dev ||
      deviceOutput->image.fmt != (P.half ? hal::Format::RGBA16F : hal::Format::RGBA32F) ||
      deviceOutput->image.d != 1 || deviceOutput->x < 0 || deviceOutput->y < 0 ||
      std::int64_t(deviceOutput->x) + roi.w() > deviceOutput->image.w ||
      std::int64_t(deviceOutput->y) + roi.h() > deviceOutput->image.h)) {
    err_ = "invalid demosaic device target owner, extent, offset or format";
    return Status::InvalidArgument;
  }
  const bool hf = d.half && d.cfa == Cfa::XTrans;  // half-resolution: roi and output in half-resolution pixels, window of 2 x tile + 6 samples
  const int H = hf ? 3 : haloOf(d), per = d.period;
  tile = std::max(16, tile);
  const int E = hf ? 0 : hotExtra(d);  // extra samples of the staged window for the hot-sample filter
  const int ww = hf ? 2 * tile + 6 : tile + 2 * H, wh = ww, wwE = ww + 2 * E, whE = wh + 2 * E;
  // (re)allocate for this tile size / CFA
  const bool cand = d.cfa == Cfa::XTrans && d.xtMode >= 1 && !hf;
  const auto tSetup = Clock::now();
  struct SetupTimer {
    GpuStats& s;
    Clock::time_point t;
    ~SetupTimer() { s.setupMs = std::chrono::duration<double, std::milli>(Clock::now() - t).count(); }
  };
  if (P.tile != tile || P.cfa != d.cfa || P.period != per || P.xt != (cand ? 1 : 0) || P.extra != E || P.hf != hf || P.deviceOutput != bool(deviceOutput)) {
    Impl::Scope scope(P, false, err_);
    if (!scope) return Status::DeviceLost;
    SetupTimer setupTimer{S_, tSetup};
    dev.waitIdle();
    P.release();
    const std::uint64_t planeBytes = std::uint64_t(ww) * wh * 4;
    const std::uint64_t winBytes = (std::uint64_t(wwE) * whE + 1) / 2 * 4;
    auto mk = [&](std::uint64_t bytes, hal::MemKind k, bool storage, hal::BufferH* b) { return dev.createBuffer({bytes, k, storage}, b); };
    Status s = mk(winBytes, hal::MemKind::Upload, true, &P.staging);
    if (s == Status::Ok) s = mk(winBytes, hal::MemKind::DeviceLocal, true, &P.mosaic);
    if (s == Status::Ok) s = mk(std::uint64_t(kTabFloats) * 4, hal::MemKind::Upload, true, &P.tab);
    // the kernels read the table from device memory: the X-Trans tap lists are read per tap, and host-visible memory made that pass 30 x slower on an
    // Adreno 710 (copied once per run, below)
    if (s == Status::Ok) s = mk(std::uint64_t(kTabFloats) * 4, hal::MemKind::DeviceLocal, true, &P.tabDev);
    if (s == Status::Ok) s = mk(planeBytes, hal::MemKind::DeviceLocal, true, &P.S);
    if (s == Status::Ok) s = mk(hf ? 256 : (cand ? planeBytes * 4 : planeBytes), hal::MemKind::DeviceLocal, true, &P.G);  // candidates: 4 greens per pixel (the half path has none)
    const std::uint64_t dBytes = cand ? planeBytes * 8 : std::uint64_t(tile + 2) * (tile + 2) * 8;
    if (s == Status::Ok && d.cfa == Cfa::XTrans && !hf) s = mk(dBytes, hal::MemKind::DeviceLocal, true, &P.D);  // candidates: red / blue differences x 4 directions
    if (s == Status::Ok && cand) s = mk(planeBytes * 4, hal::MemKind::DeviceLocal, true, &P.Hh);       // candidates: 4 derivatives
    const hal::Format of = P.half ? hal::Format::RGBA16F : hal::Format::RGBA32F;
    if (!deviceOutput) {
      if (s == Status::Ok) s = dev.createImage({of, std::uint32_t(tile), std::uint32_t(tile), 1}, &P.out);
      if (s == Status::Ok) s = mk(std::uint64_t(tile) * tile * hal::bytesPerTexel(of), hal::MemKind::Readback, false, &P.readback);
      if (s == Status::Ok) s = mk(std::uint64_t(tile) * tile * hal::bytesPerTexel(of), hal::MemKind::Readback, false, &P.readback2);
    }
    if (s != Status::Ok) {
      err_ = dev.lastError();
      P.release();
      return s;
    }
    S_.deviceBytes = std::uint64_t(kTabFloats) * 4 + planeBytes + (hf ? 256 : (cand ? planeBytes * 4 : planeBytes)) + winBytes + std::uint64_t(tile) * tile * hal::bytesPerTexel(of) + (d.cfa == Cfa::XTrans && !hf ? dBytes : 0) + (cand ? planeBytes * 4 : 0);
    auto pipe = [&](const char* name, hal::PipelineH* ph, bool wantPeriod) {
      hal::PipelineDesc pd;
      pd.shader = name;
      if (wantPeriod) pd.spec.push_back({0, per});
      pd.spec.push_back({16, P.lx});
      pd.spec.push_back({17, P.ly});
      pd.spec.push_back({19, P.lx * P.ly});
      return dev.createPipeline(pd, ph);
    };
    const bool bay = d.cfa == Cfa::Bayer;
    s = pipe("dm_scale", &P.pScale, true);
    if (hf) {
      if (s == Status::Ok) s = pipe(P.half ? "dm_h16" : "dm_h32", &P.pO, false);
      if (s != Status::Ok) {
        err_ = dev.lastError();
        return s;
      }
      P.tile = tile, P.cfa = d.cfa, P.period = per, P.xt = 0, P.extra = E, P.hf = true;
    } else {
    if (s == Status::Ok) s = pipe(bay ? "dm_bg" : (cand ? "dm_x0" : "dm_fg"), &P.pG, false);
    if (s == Status::Ok && !bay) s = pipe(cand ? "dm_x1" : "dm_fc", &P.pC, false);
    if (s == Status::Ok && cand) s = pipe("dm_x2", &P.pH, false);
    if (s == Status::Ok) s = pipe(bay ? (P.half ? "dm_bo16" : "dm_bo32") : cand ? (P.half ? "dm_x5_16" : "dm_x5_32") : (P.half ? "dm_fo16" : "dm_fo32"), &P.pO, false);
    if (s != Status::Ok) {
      err_ = dev.lastError();
      return s;
    }
    P.tile = tile, P.cfa = d.cfa, P.period = per, P.xt = cand ? 1 : 0, P.extra = E, P.hf = false;
    }
    P.deviceOutput = bool(deviceOutput);
  } else {
    S_.deviceBytes = 0;
  }
  // tables: colour index per cell, period, black table
  std::vector<float> hostTable(kTabFloats);
  {
    float* t = hostTable.data();
    std::memset(t, 0, 40 * 4);
    for (int i = 0; i < per * per; ++i) t[i] = float(d.cfa4[i]);
    t[36] = float(per), t[37] = float(d.blackRows), t[38] = float(d.blackCols);
    const int nb = d.blackRows * d.blackCols;
    if (nb > 4096) {
      err_ = "black table too large";
      return Status::InvalidArgument;
    }
    std::memcpy(t + 40, d.black, std::size_t(nb) * 4);
    if (cand) {  // green neighbour entries per (phase, direction), see demosaic_xtrans.comp MODE 0
      std::uint32_t* ge = reinterpret_cast<std::uint32_t*>(t) + 40 + 4096 + 576;
      for (int ph = 0; ph < 36; ++ph)
        for (int dir = 0; dir < 4; ++dir) {
          const int ex = dir == 0 ? 1 : (dir == 1 ? 0 : 1), ey = dir == 0 ? 0 : (dir == 1 ? 1 : (dir == 2 ? 1 : -1));
          auto colorAt = [&](int du, int dv) { return int(d.cfa3[pmod(ph / 6 + dv, 6) * 6 + pmod(ph % 6 + du, 6)]); };
          const int c = colorAt(0, 0);
          std::uint32_t e = 0;
          if (c == 1) e = 1u << 10;
          else {
            for (int sg = -1; sg <= 1; sg += 2) {
              int q = 1;
              for (; q <= 3; ++q)
                if (colorAt(sg * q * ex, sg * q * ey) == 1) break;
              if (q > 3) q = 0;
              e |= std::uint32_t(q) << (sg < 0 ? 0 : 2);
            }
            for (int qi = 0; qi < 6; ++qi) {
              const int q = qi < 3 ? qi - 3 : qi - 2;
              if (colorAt(q * ex, q * ey) == c) e |= 1u << (4 + qi);
            }
          }
          ge[ph * 4 + dir] = e;
        }
    }
    if (cand) {  // the colour-difference taps (demosaic_xtrans.comp MODE 1), from the CPU node's lists (XtTaps): per (phase, direction, colour) a mask of the
                 // 7 x 7 neighbourhood, bit (v + 3) * 7 + (u + 3) (ascending bits = the lists' row-major order); per (direction, bit) the base weight; per bit
                 // the patch offset (patch row of 22)
      const XtTaps tp(d);
      std::uint32_t* mk4 = reinterpret_cast<std::uint32_t*>(t) + kTapMask;
      float* gw = t + kTapW;
      std::int32_t* off = reinterpret_cast<std::int32_t*>(t) + kTapOff;
      std::memset(mk4, 0, 576 * 4);
      std::memset(gw, 0, 196 * 4);
      for (int b = 0; b < 49; ++b) off[b] = (b / 7 - 3) * 22 + (b % 7 - 3);
      for (int ph = 0; ph < 36; ++ph)
        for (int dir = 0; dir < 4; ++dir)
          for (int tt = 0; tt < 2; ++tt)
            for (int a = 0; a < tp.n[ph][dir][tt]; ++a) {
              const XtTaps::Tap& e = tp.t[ph][dir][tt][a];
              const int b = (e.v + 3) * 7 + (e.u + 3);
              mk4[((ph * 4 + dir) * 2 + tt) * 2 + (b >> 5)] |= 1u << (b & 31);
              gw[dir * 49 + b] = e.gw;  // a function of (u, v, direction) only
            }
    }
    if (hf) {  // the half-resolution tables (demosaic_half.comp): weights, fallback, support
      const HalfTables& T = halfTables(d);
      float* h = t + kHalfTab;
      std::memcpy(h, T.w, sizeof T.w);
      std::memcpy(h + 1728, T.g, sizeof T.g);
      std::memcpy(h + 3456, T.sup, sizeof T.sup);
    }
  }
  {
    Impl::Scope scope(P, false, err_);
    if (!scope) return Status::DeviceLost;
    std::memcpy(P.tab.mapped, hostTable.data(), std::uint64_t(kTabFloats) * 4);
    dev.flush(P.tab, 0, std::uint64_t(kTabFloats) * 4);
  }
  std::uint32_t cfaBits[4] = {0, 0, 0, 0};
  for (int i = 0; i < per * per; ++i) cfaBits[i >> 4] |= std::uint32_t(d.cfa3[i] & 3) << ((i & 15) * 2);
  std::vector<int> xs(std::size_t(tile) + 2 * H);
  std::vector<std::uint16_t> hostWindow((std::uint64_t(wwE) * whE + 1) / 2 * 2);
  struct Joiner {
    std::thread* t;
    ~Joiner() {
      for (int k = 0; k < 2; ++k)
        if (t[k].joinable()) t[k].join();
    }
  };
  std::thread pend[2];
  Joiner joiner{pend};
  const bool bay = d.cfa == Cfa::Bayer;
  for (int ty = roi.y0; ty < roi.y1; ty += tile)
    for (int tx = roi.x0; tx < roi.x1; tx += tile) {
      yieldWhileInteracting(d.cancelCur, d.cancelMine);
      if (d.cancelCur && d.cancelCur->load(std::memory_order_relaxed) != d.cancelMine) return Status::Timeout;  // cancelled
      const Rect t{tx, ty, std::min(tx + tile, roi.x1), std::min(ty + tile, roi.y1)};
      const int rw = t.w(), rh = t.h(), cw = hf ? 2 * rw + 6 : rw + 2 * H, ch = hf ? 2 * rh + 6 : rh + 2 * H;
      auto t0 = Clock::now();
      // window of the mosaic, coordinate mapped
      std::uint16_t* win = hostWindow.data();
      const int wx0 = hf ? 2 * t.x0 - 3 : t.x0 - H, wy0 = hf ? 2 * t.y0 - 3 : t.y0 - H, cwE = cw + 2 * E, chE = ch + 2 * E;
      const bool xin = wx0 - E >= 0 && wx0 - E + cwE <= d.width;
      xs.resize(std::size_t(cwE));
      for (int i = 0; i < cwE; ++i) xs[std::size_t(i)] = mapCoord(wx0 - E + i, d.width, d.cfa);
      for (int j = 0; j < chE; ++j) {
        const std::uint16_t* srow = d.data + std::size_t(mapCoord(wy0 - E + j, d.height, d.cfa)) * d.width;
        std::uint16_t* drow = win + std::size_t(j) * cwE;
        if (xin) std::memcpy(drow, srow + wx0 - E, std::size_t(cwE) * 2);
        else
          for (int i = 0; i < cwE; ++i) drow[i] = srow[xs[std::size_t(i)]];
      }
      const std::uint64_t winBytes = (std::uint64_t(cwE) * chE + 1) / 2 * 4;
      U u{};
      u.dims[0] = cw, u.dims[1] = ch, u.dims[2] = rw, u.dims[3] = rh;
      u.org[0] = pmod(wx0, per), u.org[1] = pmod(wy0, per), u.org[2] = pmod(wx0, d.blackCols), u.org[3] = pmod(wy0, d.blackRows);
      u.io[0] = cwE, u.io[1] = 0, u.io[2] = 0, u.io[3] = E;
      if (deviceOutput) {
        u.io[1] = deviceOutput->x + tx - roi.x0;
        u.io[2] = deviceOutput->y + ty - roi.y0;
      }
      std::memcpy(u.cfa, cfaBits, 16);
      for (int c = 0; c < 4; ++c) u.wb[c] = d.wb[c];
      u.sc[0] = d.invSpan, u.sc[1] = d.clampOut ? 1.f : 0.f, u.sc[2] = d.hot && !hf ? 1.f : 0.f;
      for (int c = 0; c < 3; ++c) u.m0[c] = d.m[c], u.m1[c] = d.m[3 + c], u.m2[c] = d.m[6 + c];
      S_.prepMs += msSince(t0);
      const int rbi = int(S_.tiles & 1);
      hal::BufferH& rbuf = rbi ? P.readback2 : P.readback;
      // A host reader must finish before this buffer is written again; never join while holding the device turn.
      if (out && pend[rbi].joinable()) pend[rbi].join();
      t0 = Clock::now();
      {
      Impl::Scope scope(P, false, err_);
      if (!scope) return Status::DeviceLost;
      std::memcpy(P.staging.mapped, hostWindow.data(), winBytes);
      dev.flush(P.staging, 0, winBytes);
      auto cl = dev.begin();
      if (!cl) {
        err_ = dev.lastError();
        return Status::DeviceLost;
      }
      hal::ImageH tileOutput = deviceOutput ? deviceOutput->image : P.out;
      static const int skipMask = std::getenv("DEMO_SKIP") ? std::atoi(std::getenv("DEMO_SKIP")) : 0;  // diagnostics: skip dispatch n
      int passNo = 0;
      auto disp = [&](const char* nm, hal::PipelineH ph, std::initializer_list<hal::BufferH> bufs, hal::ImageH* img, int gw, int gh, bool lds = false) {
        if ((skipMask >> passNo++) & 1) return;
        cl->bindPipeline(ph);
        std::uint32_t slot = 0;
        for (const hal::BufferH& b : bufs) cl->bind(slot++, b);
        if (img) cl->bind(slot++, *img);
        cl->setParams(&u, sizeof u);
        if (lds) cl->dispatch(std::uint32_t((gw + 15) / 16), std::uint32_t((gh + 15) / 16), 1);
        else cl->dispatch(std::uint32_t((gw + P.lx - 1) / P.lx), std::uint32_t((gh + P.ly - 1) / P.ly), 1);
        cl->barrier(hal::kAll);
        cl->timestamp(nm);
      };
      cl->timestamp("start");
      if (S_.tiles == 0) cl->copyBufferToBuffer(P.tab, P.tabDev, std::uint64_t(kTabFloats) * 4, 0);  // this run's table (written above), once
      cl->copyBufferToBuffer(P.staging, P.mosaic, winBytes, 0);
      cl->barrier(hal::kAll);
      disp("scale", P.pScale, {P.mosaic, P.tabDev, P.S}, nullptr, cw, ch);
      if (hf) {
        disp("half", P.pO, {P.S, P.tabDev}, &tileOutput, rw, rh);
      } else if (cand) disp("green", P.pG, {P.S, P.G, P.tabDev}, nullptr, cw, ch, true);
      else disp("green", P.pG, {P.S, P.G}, nullptr, cw, ch);
      if (hf) {
      } else if (bay) {
        disp("out", P.pO, {P.S, P.G}, &tileOutput, rw, rh);
      } else if (cand) {
        disp("chroma", P.pC, {P.S, P.G, P.D, P.tabDev}, nullptr, cw, ch, true);
        disp("deriv", P.pH, {P.S, P.G, P.D, P.Hh, P.tabDev}, nullptr, cw, ch, true);
        disp("select+out", P.pO, {P.S, P.G, P.D, P.Hh}, &tileOutput, rw, rh, true);
      } else {
        disp("chroma", P.pC, {P.S, P.G, P.D}, nullptr, rw + 2, rh + 2);
        disp("out", P.pO, {P.G, P.D}, &tileOutput, rw, rh);
      }
      if (out) {
        cl->copyImageToBuffer(P.out, rbuf, hal::Rect2{0, 0, std::uint32_t(rw), std::uint32_t(rh)}, 0);
      }
      hal::FenceH f;
      const auto queueStart=Clock::now();
      Status s = dev.submit(*cl, &f);S_.queueMs+=msSince(queueStart);
      if (s == Status::Ok) {const auto waitStart=Clock::now();s = dev.wait(f, kWaitNs);S_.waitMs+=msSince(waitStart);}
      if (s != Status::Ok) {
        err_ = dev.lastError();
        return s;
      }
      ++S_.uploadCalls; S_.uploadBytes += winBytes;
      if (out) { ++S_.readbackCalls; S_.readbackBytes += std::uint64_t(rw) * rh * hal::bytesPerTexel(P.half ? hal::Format::RGBA16F : hal::Format::RGBA32F); }
      S_.submit = dev.stats(f);
      for (const hal::PassTime& pt : dev.passTimes(f)) {
        auto it = std::find_if(S_.passTimes.begin(), S_.passTimes.end(), [&](const hal::PassTime& q) { return q.name == pt.name; });
        if (it == S_.passTimes.end()) S_.passTimes.push_back(pt);
        else it->ms += pt.ms;
      }
      S_.gpuMs += msSince(t0);
      if (out) dev.invalidate(rbuf, 0, std::uint64_t(rw) * rh * hal::bytesPerTexel(P.half ? hal::Format::RGBA16F : hal::Format::RGBA32F));
      }
      if (out) {
        t0 = Clock::now();
        const unsigned char* src = static_cast<const unsigned char*>(rbuf.mapped);
        // the read-back memory is slow to read from one core (a phone measured 0.5 - 7 s for 40 MP on one thread): rows are split over a few threads
        const bool halfOut = P.half;
        const int ty0 = t.y0 - roi.y0, tx0 = t.x0 - roi.x0;
        auto convert = [src, out, strideFloats, rw, rh, halfOut, ty0, tx0]() {
        auto rows = [&](int ya, int yb) {
          for (int y = ya; y < yb; ++y) {
            float* o = out + std::size_t(ty0 + y) * strideFloats + std::size_t(tx0) * 3;
            if (halfOut) {
              const std::uint16_t* r = reinterpret_cast<const std::uint16_t*>(src) + std::size_t(y) * rw * 4;
#if defined(__aarch64__)
              const __fp16* h = reinterpret_cast<const __fp16*>(r);  // the hardware conversion
              for (int x = 0; x < rw; ++x) o[3 * x] = float(h[4 * x]), o[3 * x + 1] = float(h[4 * x + 1]), o[3 * x + 2] = float(h[4 * x + 2]);
#else
              for (int x = 0; x < rw; ++x) o[3 * x] = halfToFloat(r[4 * x]), o[3 * x + 1] = halfToFloat(r[4 * x + 1]), o[3 * x + 2] = halfToFloat(r[4 * x + 2]);
#endif
            } else {
              const float* r = reinterpret_cast<const float*>(src) + std::size_t(y) * rw * 4;
              for (int x = 0; x < rw; ++x) o[3 * x] = r[4 * x], o[3 * x + 1] = r[4 * x + 1], o[3 * x + 2] = r[4 * x + 2];
            }
          }
        };
        const int nth = rh >= 128 ? int(std::min(4u, std::max(1u, std::thread::hardware_concurrency()))) : 1;
        if (nth <= 1) rows(0, rh);
        else {
          std::vector<std::thread> th;
          for (int k = 1; k < nth; ++k) th.emplace_back(rows, rh * k / nth, rh * (k + 1) / nth);
          rows(0, rh / nth);
          for (std::thread& x : th) x.join();
        }
        };
        pend[rbi] = std::thread(convert);  // overlaps the next tile
        S_.readbackMs += msSince(t0);
      }
      ++S_.tiles;
      if (auto hook = tileBoundaryHook().load(std::memory_order_acquire)) hook();
    }
  for (std::thread& th : pend)
    if (th.joinable()) th.join();
  S_.totalMs = msSince(tAll);
  return Status::Ok;
}

// ---- the backend the decoder uses (demosaic_backend.h) -----------------------------------------------------------------------------------------
// Runtime reconstruction shares the renderer's Context, generation and device gate.
// Explicit low-level HAL tests remain independent of the runtime provider.
namespace {
std::atomic<void (*)()>& probeStartHook() {
  static std::atomic<void (*)()> h{nullptr};
  return h;
}
class SharedAccess final : public GpuDemosaic::Access {
 public:
  explicit SharedAccess(std::shared_ptr<engine::gpu::Context> owner) : owner_(std::move(owner)) {
    engine::gpu::DeviceTurn turn(owner_->gate(), engine::gpu::DeviceGate::Prio::Background, "demosaic owner");
    epoch_ = owner_->epoch();
    device_ = &owner_->core().dev();
    api_ = hal::apiName(device_->caps().api);
    key_ = device_->caps().key();
  }
  struct Held final : Turn {
    engine::gpu::DeviceTurn turn;
    explicit Held(engine::gpu::Context& owner)
        : turn(owner.gate(), engine::gpu::DeviceGate::Prio::Background, "demosaic") {}
  };
  std::unique_ptr<Turn> acquire(bool cleanup, std::string& error) override {
    auto held = std::make_unique<Held>(*owner_);
    waited_ += held->turn.waitedMs();
    if (!cleanup) {
      if (!engine::gpu::runtimeEnabled()) return error = "GPU runtime switch off", nullptr;
      if (!current()) return error = "demosaic device generation changed", nullptr;
      if (device_->state() == hal::DeviceState::Lost) {
        lost_ = true;
        return error = "demosaic device lost", nullptr;
      }
    }
    return held;
  }
  double waitedMs() const override { return waited_; }
  bool current() const { return owner_->epoch() == epoch_; }
  bool matches(const std::shared_ptr<engine::gpu::Context>& owner) const { return owner.get() == owner_.get() && current(); }
  bool lost() const { return lost_; }
  hal::Device& device() const { return *device_; }
  const std::string& api() const { return api_; }
  const std::string& key() const { return key_; }
  const std::shared_ptr<engine::gpu::Context>& context() const { return owner_; }

 private:
  // Context retains lost Core generations; the node always destroys handles on
  // this original device, never on whichever Core happens to be current later.
  std::shared_ptr<engine::gpu::Context> owner_;
  hal::Device* device_ = nullptr;
  std::uint64_t epoch_ = 0;
  std::string api_, key_;
  double waited_ = 0;
  bool lost_ = false;
};
class DeviceBackend final : public GpuBackend {
 public:
  ~DeviceBackend() override { trim(); }
  const void* deviceIdentityForTest() override {
    std::lock_guard<std::mutex> lk(mu_);
    return gpu_ && access_ ? &access_->device() : nullptr;
  }
  bool available(std::string& why) override {
    if (!engine::gpu::runtimeEnabled()) return why = "GPU runtime switch off", false;
    std::unique_lock<std::mutex> lk(mu_);
    const bool ready = ensure(why);
    const bool recover = !ready && access_ && access_->lost() && access_->current();
    lk.unlock();
    if (recover) if (auto* provider = engine::gpuProvider()) provider->recover(why);
    return ready;
  }
  // The verdict (docs/engine/pipeline-architecture.md 32.11): GPU node or CPU node, for a whole frame and for a region, by measurement on this device. Probes of
  // 2048 x 1536 (frame) and 1024 x 576 (region) synthetic samples with the file's pattern / matrices, GPU with the read-back the decoder does, CPU on every
  // core; the faster one wins, a tie goes to the CPU (no device work, no read-back). Measured on the first use in the process, cached on disk next to the
  // other verdicts (build fingerprint + app version + API + device key + pattern); DAPPLE_DEMOSAIC_NODE=gpu|cpu forces one. A rectangle runs on ONE node
  // (no CPU / GPU row split): with the cached verdict a file exports the same pixels every time on a device.
  bool prefer(const Desc& d, Rect roi, std::string& why) override {
    static const int forced = [] {
      const char* e = std::getenv("DAPPLE_DEMOSAIC_NODE");
      return e && std::strcmp(e, "gpu") == 0 ? 1 : (e && std::strcmp(e, "cpu") == 0 ? 0 : -1);
    }();
    if (forced >= 0) return forced == 1 ? true : (why = "DAPPLE_DEMOSAIC_NODE=cpu", false);
    const bool hf = d.half && d.cfa == Cfa::XTrans;  // half-resolution path: its own verdict kind (docs 32.12), the roi is in half-resolution pixels
    const bool region = std::int64_t(roi.w()) * roi.h() * 2 < std::int64_t(d.width) * d.height / (hf ? 4 : 1);
    if (engine::sched::diagSched() && !region) logLine("prefer() caller " + engine::sched::describe(engine::sched::placementOf()));
    std::lock_guard<std::mutex> lk(mu_);
    std::string w2;
    if (!ensure(w2)) return true;  // run() reports the failure
    const int key = int(d.cfa) * 8 + (d.xtMode >= 1 ? 4 : 0) + (d.hot ? 2 : 0) + (hf ? 64 : 0);
    auto it = verdicts_.find(key);
    if (it == verdicts_.end()) it = verdicts_.emplace(key, measure(d)).first;
    else if (it->second.provisional && it->second.attempts < kMaxAttempts) {  // taken under load (not cached): measured again on a later use
      const int n = it->second.attempts;
      it->second = measure(d);
      it->second.attempts = n + 1;
    }
    const bool gpu = region ? it->second.region : it->second.full;
    if (!gpu) why = std::string("slower than the CPU node here (") + it->second.note + ")";
    return gpu;
  }
  bool trim() override {
    std::lock_guard<std::mutex> lk(mu_);
    if (!gpu_ && !deviceGpu_ && !access_) return false;
    gpu_.reset();  // destructor acquires the original owner's gate, even after an epoch change
    deviceGpu_.reset();
    access_.reset();  // release only our owner reference, never the shared render device
    return true;
  }
  bool run(const Desc& d, Rect roi, float* out, std::size_t stride, std::string& why) override {
    std::unique_lock<std::mutex> lk(mu_);
    if (!ensure(why)) return false;
    GpuStats st;
    const hal::Status s = gpu_->run(d, roi, out, stride, tile_, &st);
    if (s == hal::Status::Ok && std::int64_t(roi.w()) * roi.h() >= (std::int64_t(1) << 22)) {  // a whole frame or a large band: one stage line (field diagnostics)
      char ln[220];
      std::snprintf(ln, sizeof ln, "gpu node %dx%d: %d tiles of %d, wall %.0f ms = setup %.0f + window build %.0f + submit/wait %.0f + read-back hand-off %.0f (conversion overlapped)", roi.w(), roi.h(),
                    st.tiles, tile_, st.totalMs, st.setupMs, st.prepMs, st.gpuMs, st.readbackMs);
      logLine(ln);
    }
    if (s != hal::Status::Ok) {
      why = gpu_->error();
      const bool recover = s == hal::Status::DeviceLost && access_->current() && engine::gpu::runtimeEnabled();
      gpu_.reset();
      deviceGpu_.reset();
      access_.reset();
      verdicts_.clear();
      lk.unlock();
      // Recovery/self-tests take their own turns. Never call them under this
      // backend mutex or a device turn; the current caller falls back to CPU.
      if (recover) if (auto* provider = engine::gpuProvider()) provider->recover(why);
      return false;
    }
    return true;
  }
  std::unique_ptr<engine::SourceStore> deviceSource(const Desc& d, Rect roi, const ShotMetadata& metadata,
                                                   bool halfStorage, std::string& why) override {
    if (const char* forced = std::getenv("DAPPLE_DEMOSAIC_NODE"); forced && std::strcmp(forced, "cpu") == 0) {
      why = "DAPPLE_DEMOSAIC_NODE=cpu"; return {};
    }
    std::unique_lock<std::mutex> lock(mu_);
    if (!ensure(why)) return {};
    // Shared device output is eligible independently of the legacy readback verdict.
    // Allocation checks actual format/extent support. No speed claim is implied.
    auto lease = engine::gpu::allocateDeviceImage(access_->context(), roi.w(), roi.h(),
        halfStorage ? hal::Format::RGBA16F : hal::Format::RGBA32F, true);
    if (!lease) { why = lease.error().message; return {}; }
    if (!deviceIntoLocked(d, roi, **lease, why)) return {};
    return std::make_unique<engine::gpu::DeviceSourceStore>(*lease, metadata);
  }
  bool deviceInto(const Desc& d, Rect roi, const engine::DeviceImageLease& lease, std::string& why) override {
    if (const char* forced = std::getenv("DAPPLE_DEMOSAIC_NODE"); forced && std::strcmp(forced, "cpu") == 0) {
      why = "DAPPLE_DEMOSAIC_NODE=cpu"; return false;
    }
    std::unique_lock<std::mutex> lock(mu_);
    if (!ensure(why)) return false;
    return deviceIntoLocked(d, roi, lease, why);
  }

 private:
  bool deviceIntoLocked(const Desc& d, Rect roi, const engine::DeviceImageLease& lease, std::string& why) {
    const bool halfStorage = lease.image.fmt == hal::Format::RGBA16F;
    if (lease.context != access_->context() || lease.epoch != access_->context()->epoch() ||
        !lease.completed || lease.completed->load() || !lease.image || !lease.lifetime ||
        (lease.image.fmt != hal::Format::RGBA32F && !halfStorage) || roi.w() <= 0 || roi.h() <= 0 ||
        lease.image.w < std::uint32_t(roi.w()) || lease.image.h < std::uint32_t(roi.h())) {
      why = "foreign, published or undersized reconstruction target"; return false;
    }
    if (!deviceGpu_ || residentHalf_ != halfStorage) {
      deviceGpu_.reset(); deviceGpu_ = GpuDemosaic::create(access_->device(), halfStorage, why, access_); residentHalf_ = halfStorage;
    }
    if (!deviceGpu_) return false;
    GpuDemosaic::DeviceOutput target{lease.image, &access_->device(), 0, 0};
    GpuStats stats; const auto status = deviceGpu_->run(d, roi, nullptr, 0, tile_, &stats, &target);
    if (lease.transfers) {
      auto& t=*lease.transfers;t.mosaicUploads+=stats.uploadCalls;t.mosaicUploadBytes+=stats.uploadBytes;
      ++t.reconstructionWindows;t.reconstructionPixels+=std::uint64_t(roi.w())*roi.h();
      t.reconstructionPrepNs+=std::uint64_t(stats.prepMs*1e6);t.reconstructionSetupNs+=std::uint64_t(stats.setupMs*1e6);
      t.reconstructionQueueNs+=std::uint64_t(stats.queueMs*1e6);t.reconstructionWaitNs+=std::uint64_t(stats.waitMs*1e6);
      t.reconstructionTurnWaitNs+=std::uint64_t(stats.turnWaitMs*1e6);
    }
    if (status != hal::Status::Ok || !access_->current() || (d.cancelCur && d.cancelCur->load() != d.cancelMine)) {
      why = status == hal::Status::Ok ? "cancelled or device generation changed" : deviceGpu_->error(); return false;
    }
    // run already waited its bounded submissions; never publish a partial tile.
    lease.completed->store(true, std::memory_order_release); return true;
  }
  static constexpr int kMaxAttempts = 3;  // measurements per process and kind while each one was contended
  struct Verdict {
    bool full = true, region = true;
    bool provisional = false;  // measured under load (no full-speed placement, a finger on a control, unsteady CPU times): used now, not cached
    int attempts = 1;
    double ms[4] = {0, 0, 0, 0};  // GPU frame, CPU frame, GPU region, CPU region
    std::string note;
  };
  static void logLine(const std::string& l) {
#if defined(__ANDROID__)
    __android_log_print(ANDROID_LOG_INFO, "dapple_demosaic", "%s", l.c_str());
#elif defined(__APPLE__)
    os_log(OS_LOG_DEFAULT, "dapple_demosaic: %{public}s", l.c_str());  // stderr of a release app on a device is not collected
#endif
    std::fprintf(stderr, "dapple_demosaic: %s\n", l.c_str());
  }
  static std::string noteOf(const Verdict& v, const char* tail) {
    char nt[240];
    std::snprintf(nt, sizeof nt, "frame GPU %.0f ms vs CPU %.0f ms, region GPU %.0f ms vs CPU %.0f ms%s", v.ms[0], v.ms[1], v.ms[2], v.ms[3], tail);
    return nt;
  }
  Verdict measure(const Desc& d) {
    Verdict v;
    std::string path;
    std::string dir, app, fp;
    engine::gpu::cacheConfig(&dir, &app, &fp);
    char key[200];
    const bool hf = d.half && d.cfa == Cfa::XTrans;
    std::snprintf(key, sizeof key, "%s|%s|%s|%s|%d|%d|%d|%d%s", fp.c_str(), app.c_str(), access_->api().c_str(), access_->key().c_str(), int(d.cfa), d.xtMode, d.hot ? 1 : 0, 4, hf ? "|half1" : "");
    if (!dir.empty()) {
      char nm[96];
      std::snprintf(nm, sizeof nm, "demosaic_verdict_%016llx.txt", (unsigned long long)std::hash<std::string>{}(key));
      path = (std::filesystem::path(dir) / nm).string();
      if (FILE* f = std::fopen(path.c_str(), "r")) {
        int a = -1, b = -1;
        const int n = std::fscanf(f, "%d %d %lf %lf %lf %lf", &a, &b, &v.ms[0], &v.ms[1], &v.ms[2], &v.ms[3]);
        std::fclose(f);
        if (n == 6 && (a == 0 || a == 1) && (b == 0 || b == 1)) {
          v.full = a == 1, v.region = b == 1;
          v.note = noteOf(v, " (cached)");
          logLine(std::string("verdict frame ") + (v.full ? "GPU" : "CPU") + ", region " + (v.region ? "GPU" : "CPU") + ": " + v.note);
          return v;
        }
      }
    }
    // The probe times the CPU node at the placement real work gets (section 56): the caller may be a background thread (the app's idle region warm-up,
    // a neighbour's prefetch: nice 10 on the efficiency cores, where the Note10+ measured the CPU node 4.8x slower than natively and chose the GPU).
    // The CPU node runs on threads the calling thread spawns (they inherit its placement): nice 0 and every cpu for the probe's duration. A probe that
    // could not get that, ran while a finger was on a control, or saw unsteady CPU times is used for now but not cached, and measured again later.
    const bool small = std::getenv("DAPPLE_DEMOSAIC_PROBE_SMALL") != nullptr;  // tests: a smaller probe, a shorter wait
    for (int w = 0; interactionActive() && w < (small ? 50 : 750); ++w) std::this_thread::sleep_for(std::chrono::milliseconds(4));  // up to 3 s for the finger to lift
    engine::sched::FullSpeedScope place;
    if (engine::sched::diagSched())
      logLine("probe thread before " + engine::sched::describe(place.before()) + ", during " + engine::sched::describe(place.after()) + ", work256 spawned-all " +
              std::to_string(int(engine::sched::fixedWorkMs(0))) + " ms");
    std::string contended = place.ok() ? "" : "no full-speed placement (" + engine::sched::describe(place.after()) + ")";
    if (interactionActive()) contended += contended.empty() ? "a finger on a control" : ", a finger on a control";
    bool gpuFailed = false;
    if (auto h = probeStartHook().load()) h();
    const int sizes[2][2] = {{2048, 1536}, {1024, 576}};
    const int shrink = small ? 8 : 1;  // tests: the same probe on 1/8 of the edge
    for (int k = 0; k < 2; ++k) {
      const int pw = sizes[k][0] / shrink, ph = sizes[k][1] / shrink;
      std::vector<std::uint16_t> data(std::size_t(pw) * ph);
      std::uint32_t seed = 12345u;
      const float span = 1.f / d.invSpan;
      float blk = 1e30f;
      for (int i = 0; i < d.blackRows * d.blackCols; ++i) blk = std::min(blk, d.black[i]);
      for (int y = 0; y < ph; ++y)
        for (int x = 0; x < pw; ++x) {
          seed = seed * 1664525u + 1013904223u;
          const float t = 0.05f + 0.6f * (0.5f + 0.5f * std::sin(float(x) * 0.013f + float(y) * 0.007f)) + 0.1f * float(seed >> 8) / 16777216.f;
          data[std::size_t(y) * pw + x] = std::uint16_t(std::min(65535.f, blk + t * span));
        }
      Desc p = d;
      p.width = pw, p.height = ph, p.data = data.data(), p.cancelCur = nullptr;
      const Rect all = hf ? Rect{0, 0, pw / 2, ph / 2} : Rect{0, 0, pw, ph};  // the half path outputs half-resolution pixels
      std::vector<float> out(std::size_t(all.w()) * all.h() * 3);
      using Ck = std::chrono::steady_clock;
      auto ms = [](Ck::time_point t) { return std::chrono::duration<double, std::milli>(Ck::now() - t).count(); };
      double g = 1e30, c = 1e30;
      auto gpuRun = [&] {
        GpuStats stats;
        const auto status = gpu_->run(p, all, out.data(), std::size_t(all.w()) * 3, tile_, &stats);
        if (stats.turnWaitMs > 1.0 && contended.find("device turn") == std::string::npos)
          contended += contended.empty() ? "device turn contention" : ", device turn contention";
        if (status != hal::Status::Ok) gpuFailed = true;
        return status;
      };
      if (gpuRun() == hal::Status::Ok)  // same scheduling as runtime, including warm-up
        for (int rep = 0; rep < 3; ++rep) {
          const auto t0 = Ck::now();
          if (gpuRun() != hal::Status::Ok) { g = 1e30; break; }
          g = std::min(g, ms(t0));
        }
      double cr[2] = {0, 0};
      for (int rep = 0; rep < 2; ++rep) {  // the best of two: the first run also pays the first touch of the per-thread planes
        const auto t0 = Ck::now();
        demosaic(p, all, out.data(), std::size_t(all.w()) * 3, 0);
        cr[rep] = ms(t0);
        c = std::min(c, cr[rep]);
      }
      if (cr[1] > cr[0] * 1.4 && cr[1] > 5.0 && contended.empty()) contended = "unsteady CPU times";  // the second run is never the slow one when the cores are free
      if (interactionActive() && contended.find("finger") == std::string::npos) contended += contended.empty() ? "a finger on a control" : ", a finger on a control";
      v.ms[k * 2] = g < 1e29 ? g : -1.0, v.ms[k * 2 + 1] = c;
      (k == 0 ? v.full : v.region) = hf ? g * 1.3 < c : g < c;  // half-resolution path: the GPU must win clearly (the probe is small, the real frame adds read-back and window upload per tile)
    }
    if (gpuFailed) {
      // Failed measurements are not evidence that this device's node is slow.
      // Let run() report/recover the transient failure instead of caching CPU.
      v.full = v.region = true;
      contended += contended.empty() ? "GPU measurement failed" : ", GPU measurement failed";
    }
    v.provisional = !contended.empty();
    v.note = noteOf(v, v.provisional ? (", measured under load: " + contended + ", not cached").c_str() : "");
    logLine(std::string("verdict frame ") + (v.full ? "GPU" : "CPU") + ", region " + (v.region ? "GPU" : "CPU") + ": " + v.note);
    if (!path.empty() && !v.provisional) {
      std::error_code ec;
      std::filesystem::create_directories(dir, ec);
      if (FILE* f = std::fopen(path.c_str(), "w")) {
        std::fprintf(f, "%d %d %.2f %.2f %.2f %.2f\n", v.full ? 1 : 0, v.region ? 1 : 0, v.ms[0], v.ms[1], v.ms[2], v.ms[3]);
        std::fclose(f);
      }
    }
    return v;
  }
  std::map<int, Verdict> verdicts_;

  bool ensure(std::string& why) {
    if (!engine::gpu::runtimeEnabled()) return why = "GPU runtime switch off", false;
    // Provider startup/self-tests happen before taking any device turn.
    auto owner = engine::gpu::sharedContext(&why);
    if (!owner) return false;
    if (gpu_ && access_ && access_->matches(owner)) return true;
    gpu_.reset();  // cleanup uses the saved old owner/device, not owner->core()
    deviceGpu_.reset();
    access_.reset();
    verdicts_.clear();
    access_ = std::make_shared<SharedAccess>(std::move(owner));
    gpu_ = GpuDemosaic::create(access_->device(), true, why, access_);
#if defined(__ANDROID__) || defined(__APPLE__)
    tile_ = 512;  // planes of a tile stay small on a phone (candidate planes are 68 B per pixel)
#endif
    return bool(gpu_);
  }
  std::mutex mu_;
  std::shared_ptr<SharedAccess> access_;
  std::unique_ptr<GpuDemosaic> gpu_;
  std::unique_ptr<GpuDemosaic> deviceGpu_;
  bool residentHalf_ = false;
  int tile_ = 1024;
};
}  // namespace

void setProbeStartHookForTest(void (*hook)()) { probeStartHook().store(hook); }
void setTileBoundaryHookForTest(void (*hook)()) { tileBoundaryHook().store(hook, std::memory_order_release); }

void installGpuBackend() {
  static DeviceBackend backend;
  setGpuBackend(&backend);
}

}  // namespace dapple::demosaic
