// Film exposure that keeps the photo's key (film_match.h).
#include "dapple/film_match.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <chrono>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <thread>
#include <map>
#include <mutex>
#include <set>
#include <vector>

#include "src/color/color.h"
#include "dapple/illuminant.h"
#include "film_internal.h"
#include "film_kernels.h"
#include "engine/nodes/point/point.h"
#include "film_match_render.h"

namespace dapple {

// Median CIE L* of an sRGB-encoded float image (BT.709 luminance of the linearised values).
float medianLightness(const ImageF& img) {
  const std::size_t n = std::size_t(img.width) * img.height;
  if (!n) return 0.f;
  std::vector<float> ls(n);
  std::size_t k = 0;
  for (int y = 0; y < img.height; ++y) {
    const float* r = img.row(y);
    for (int x = 0; x < img.width; ++x, ++k) {
      const float rl = color::srgbDecode(r[3 * x]), gl = color::srgbDecode(r[3 * x + 1]), bl = color::srgbDecode(r[3 * x + 2]);
      const float Y = std::clamp(0.2126f * rl + 0.7152f * gl + 0.0722f * bl, 0.f, 1.f);
      ls[k] = Y > 0.008856f ? 116.f * std::cbrt(Y) - 16.f : 903.3f * Y;
    }
  }
  std::nth_element(ls.begin(), ls.begin() + n / 2, ls.end());
  return ls[n / 2];
}

std::string filmMatchKey(const EditParams& p) {
  if (p.filmStock.empty()) return {};
  EditParams k = p;
  k.filmExposure = 0.f;
  k.filmKeyEv = 0.f;
  k.filmPrintEv = 0.f;
  k.filmBlack = 0.f;
  k.filmStrength = 100.f;
  k.filmGrain = 0.f;
  k.filmHalation = 0.f;
  k.clarity = k.texture = k.dehaze = k.grain = 0.f;
  k.sharpen = k.nrLuma = 0.f;  // vignette, nrColor and sharpRadius stay in the key: the solve's develop render reads them (matchFilmExposure clears only the fields above)
  return toJson(k);
}

FilmMatchOptions FilmMatchOptions::fromEnv() {
  FilmMatchOptions o;
  const char* full = std::getenv("DAPPLE_FILM_MATCH_FULL");
  if (const char* v = std::getenv("DAPPLE_FILM_MATCH_V4")) {
    if (v[0] && v[0] != '0') o.mode = FilmMatchMode::Window;
  }
  if (const char* v = std::getenv("DAPPLE_FILM_MATCH_V5")) {
    if (v[0] && v[0] != '0') o.v7 = false;
  }
  if (const char* v = std::getenv("DAPPLE_FILM_MATCH_PULL")) o.mode = FilmMatchMode::Pull, o.pull = std::strtof(v, nullptr);
  if (full && full[0] && full[0] != '0') o.mode = FilmMatchMode::Full, o.pull = 1.f, o.latitude = false;
  if (const char* v = std::getenv("DAPPLE_FILM_MATCH_NEG_BIAS")) o.negativeBiasEv = std::strtof(v, nullptr);
  if (const char* v = std::getenv("DAPPLE_FILM_MATCH_REV_MARGIN")) o.shoulderMarginReversal = std::strtof(v, nullptr);
  return o;
}

bool filmPaperMapStretchesBlack() { return FilmMatchOptions::fromEnv().mode == FilmMatchMode::Window; }

bool filmPaperMappingEnabled() {
  if (std::getenv("DAPPLE_FILM_MATCH_OFF") || std::getenv("DAPPLE_FILM_PAPER_MAP_OFF")) return false;
  const FilmMatchMode m = FilmMatchOptions::fromEnv().mode;
  return m == FilmMatchMode::Meter || m == FilmMatchMode::Window;
}

FilmLatitude filmLatitude(const film::FilmStock& s) {
  FilmLatitude r;
  r.reversal = s.positive();
  const std::size_t n = s.logExposure.size();
  if (n < 16 || s.densityCurves.size() != n * 3) return r;
  std::vector<double> x(n), d(n), sl(n);
  for (std::size_t i = 0; i < n; ++i) {
    x[i] = s.logExposure[i];
    d[i] = s.densityCurves[i * 3 + 1];  // green: the mid layer
    if (!std::isfinite(x[i]) || !std::isfinite(d[i])) return r;
    if (i && !(x[i] > x[i - 1])) return r;
  }
  if (x.front() > -0.3 || x.back() < 0.3) return r;
  for (std::size_t i = 0; i < n; ++i) {
    const std::size_t a = i ? i - 1 : i, b = i + 1 < n ? i + 1 : i;
    sl[i] = std::fabs((d[b] - d[a]) / (x[b] - x[a]));
  }
  double sum = 0;
  int cnt = 0;
  std::size_t i0 = 0;
  double best = 1e9;
  for (std::size_t i = 0; i < n; ++i) {
    if (std::fabs(x[i]) < best) best = std::fabs(x[i]), i0 = i;
    if (x[i] >= -0.3 && x[i] <= 0.3) sum += sl[i], ++cnt;
  }
  if (!cnt) return r;
  const double gm = sum / cnt;
  if (!(gm > 0.05)) return r;
  const double th = kFilmEdgeSlopeFrac * gm;
  std::size_t k = i0;
  while (k > 0 && sl[k] > th) --k;
  const double toe = x[k];
  k = i0;
  while (k + 1 < n && sl[k] > th) ++k;
  r.ok = true;
  r.midGamma = float(gm);
  r.toe = float(toe);
  r.shoulder = float(x[k]);
  return r;
}

static SceneStats sceneLumaStatsImpl(const ImageF& lin, const ImageF& clipSrc, const float gain[3]) {
  SceneStats st;
  const std::size_t n = std::size_t(lin.width) * lin.height;
  if (!n) return st;
  std::vector<float> y(n), yc;
  yc.reserve(n);
  std::size_t k = 0;
  std::size_t clipped = 0;
  for (int j = 0; j < lin.height; ++j) {
    const float* r = lin.row(j);
    const float* rc = clipSrc.row(j);
    for (int i = 0; i < lin.width; ++i, ++k) {
      const float v = 0.2880f * std::max(0.f, r[3 * i] * gain[0]) + 0.7119f * std::max(0.f, r[3 * i + 1] * gain[1]) +
                      0.0001f * std::max(0.f, r[3 * i + 2] * gain[2]);
      y[k] = std::isfinite(v) ? v : 0.f;
      const float mx = std::max(rc[3 * i], std::max(rc[3 * i + 1], rc[3 * i + 2]));
      if (mx >= kFilmClipLevel) ++clipped;
      else yc.push_back(y[k]);
    }
  }
  st.clipFrac = float(double(clipped) / double(n));
  {
    const std::vector<float>& base = (yc.empty() || st.clipFrac > kFilmClipMaxFrac) ? y : yc;
    double sl = 0;
    for (float v : base) sl += std::log(std::max(v, kFilmShadowFloorY));
    st.logMean = base.empty() ? 0.f : float(std::exp(sl / double(base.size())));
    st.logH0.resize(base.size());
    for (std::size_t i = 0; i < base.size(); ++i) st.logH0[i] = std::log10(std::max(base[i], kFilmShadowFloorY) / kFilmGreyCard);
    std::sort(st.logH0.begin(), st.logH0.end());
    // the meter reads the median of the counted pixels (the intended key is a median too: develop render L*)
    if (!st.logH0.empty()) st.logMean = kFilmGreyCard * std::pow(10.f, st.logH0[st.logH0.size() / 2]);
  }
  if (std::getenv("DAPPLE_MATCH_TRACE")) {
    static const float th[] = {0.5f, 0.7f, 0.8f, 0.9f, 0.95f, 0.98f, 1.0f, 1.2f};
    for (float t : th) {
      std::size_t c = 0, c2 = 0;
      for (int j = 0; j < lin.height; ++j)
        for (int i = 0; i < lin.width; ++i) {
          const float* r = lin.row(j) + 3 * i;
          c += std::max(r[0], std::max(r[1], r[2])) >= t;
          c2 += r[1] >= t;
        }
      std::fprintf(stderr, "clip trace: max-channel >= %.2f : %.1f%%  (G >= : %.1f%%)\n", double(t), 100.0 * double(c) / double(n), 100.0 * double(c2) / double(n));
    }
  }
  auto pct = [&](double q) {
    const std::size_t i = std::min(n - 1, std::size_t(q * double(n - 1) + 0.5));
    std::nth_element(y.begin(), y.begin() + i, y.end());
    return y[i];
  };
  st.p2 = pct(0.02);
  st.p50 = pct(0.50);
  if (st.clipFrac > kFilmClipMaxFrac || yc.empty()) {
    st.p995 = pct(0.90);
  } else {
    const std::size_t i = std::min(yc.size() - 1, std::size_t(0.995 * double(yc.size() - 1) + 0.5));
    std::nth_element(yc.begin(), yc.begin() + i, yc.end());
    st.p995 = yc[i];
  }
  return st;
}

SceneStats sceneLumaStats(const ImageF& lin, const float gain[3]) { return sceneLumaStatsImpl(lin, lin, gain); }
SceneStats sceneLumaStats(const ImageF& lin, const ImageF& clipSrc, const float gain[3]) { return sceneLumaStatsImpl(lin, clipSrc, gain); }

SceneStats sceneLumaStats(const SourceImage& src, const float gain[3]) {
  if (src.sceneReferred || !film::detail::displayInverseEnabled()) return sceneLumaStatsImpl(src.linear, src.linear, gain);
  ImageF inv(src.linear.width, src.linear.height);
  const film::detail::DisplayInverse& di = film::detail::displayInverse();
  for (std::size_t i = 0; i < src.linear.data.size(); i += 3) film::detail::displayInverseApply(di, &src.linear.data[i], &inv.data[i]);
  return sceneLumaStatsImpl(inv, src.linear, gain);
}

// v8: the film is exposed through the scene range fit (point::filmFitBind): the metering reads the statistics of the picture the film will see.
// The fit is a function of the proxy, the white balance, the exposure and the stock + paper (the edit `p` carries the film; `r` is the develop
// resolve of the match, film cleared). The clipping fraction still counts the picture's own white.
namespace {
struct FitProxy {
  ImageF img;  // the fitted picture, pre-gain domain; empty = no fit (scene inside the range the film shows, or switched off)
  SceneStats stats(const SourceImage& proxy, const float gain[3]) const {
    return img.empty() ? sceneLumaStats(proxy, gain) : sceneLumaStatsImpl(img, proxy.linear, gain);
  }
};
FitProxy fitProxyFor(const engine::point::Params& r, const EditParams& p, const SourceImage& proxy, const float gain[3], float targetKey) {
  FitProxy f;
  EditParams e = p;
  e.filmStrength = 100.f;
  e.filmTargetL = targetKey;  // v9: the fit places its headroom ramp at the standard render's median (filmTargetKey: 1 L* steps, NaN = none)
  engine::point::Hdr fit;
  engine::point::filmFitBind(r, e, proxy, fit);
  if (!engine::point::filmFitImage(fit, gain, proxy.linear, f.img)) f.img = ImageF();
  return f;
}
}  // namespace

namespace {
constexpr float kLog2of10 = 0.30103f;  // log10(2): log10 H per stop
constexpr float kShadowFloorY = 0.002f;  // sensor noise floor: crushed blacks do not demand an infinite push
}  // namespace

bool filmExposureWindow(const FilmLatitude& lat, const SceneStats& st, float& evLo, float& evHi,
                        float shoulderMarginReversal) {
  if (!lat.ok || !(st.p995 > 0.f) || !std::isfinite(st.p995) || !std::isfinite(st.p2)) return false;
  const float lHi = std::log10(st.p995 / 0.184f);
  const float lLo = std::log10(std::max(st.p2, kShadowFloorY) / 0.184f);
  evHi = ((lat.shoulder - (lat.reversal ? shoulderMarginReversal : kFilmShoulderMarginLogH)) - lHi) / kLog2of10;
  evLo = ((lat.toe + kFilmToeMarginLogH) - lLo) / kLog2of10;
  return true;
}

float resolveFilmKeyEv(const film::FilmStock* stock, const SceneStats& st, float evMatch, const FilmMatchOptions& opt,
                       FilmMatchInfo* info) {
  constexpr float kMaxEv = 4.f;
  FilmMatchInfo local;
  FilmMatchInfo& m = info ? *info : local;
  m.evMatch = evMatch;
  m.p2 = st.p2;
  m.p50 = st.p50;
  m.p995 = st.p995;
  m.clipFrac = st.clipFrac;
  m.evKey = opt.pull * evMatch;
  m.latitudeOk = false;
  m.conflict = false;
  m.bound = FilmBound::None;
  float ev = m.evKey;
  if (opt.latitude) {
    FilmLatitude lat;
    if (stock) lat = filmLatitude(*stock);
    float lo = 0.f, hi = 0.f;
    if (filmExposureWindow(lat, st, lo, hi, opt.shoulderMarginReversal)) {
      m.latitudeOk = true;
      m.evLo = lo;
      m.evHi = hi;
      if (lo > hi) {
        m.conflict = true;
        ev = lat.reversal ? hi : lo;  // slide: protect the highlights; negative: keep the shadows, highlights roll off
        m.bound = lat.reversal ? FilmBound::Shoulder : FilmBound::Toe;
      } else if (ev < lo) {
        ev = lo;
        m.bound = FilmBound::Toe;
      } else if (ev > hi) {
        ev = hi;
        m.bound = FilmBound::Shoulder;
      }
    } else {
      // no usable curve: a plain limit, logged once per stock
      ev = std::clamp(ev, -kFilmFallbackMaxEv, kFilmFallbackMaxEv);
      m.bound = FilmBound::Fallback;
      static std::mutex mtx;
      static std::set<std::string> seen;
      const std::string id = stock ? stock->stock : std::string("(unknown)");
      std::lock_guard<std::mutex> lock(mtx);
      if (seen.insert(id).second)
        std::fprintf(stderr, "film match: no usable density curve for '%s', key EV clamped to +-%.0f\n", id.c_str(),
                     double(kFilmFallbackMaxEv));
    }
  }
  if (!std::isfinite(ev)) ev = 0.f;
  ev = std::clamp(ev, -kMaxEv, kMaxEv);
  m.ev = ev;
  return ev;
}

float solveFilmKeyEv(const std::function<float(float)>& filmL, float target, FilmMatchInfo* info) {
  constexpr float kMaxEv = 4.f, kTol = 0.35f;
  const bool trace = std::getenv("DAPPLE_MATCH_TRACE") != nullptr;
  float ev0 = 0.f, l0 = filmL(ev0);
  int evals = 1;
  const float filmL0 = l0;
  float best = ev0, bestErr = std::fabs(l0 - target), bestL = l0;
  // L* rises ~10-18 per EV around the mid-tones: a secant iteration from a nominal slope converges in 2-3 steps
  float ev1 = std::clamp((target - l0) / 14.f, -kMaxEv, kMaxEv);
  float l1 = l0;
  for (int it = 0; it < 6 && bestErr > kTol; ++it) {
    if (std::fabs(ev1 - ev0) < 1e-3f) break;
    l1 = filmL(ev1);
    if (trace) std::fprintf(stderr, "match: ev %+.3f -> L* %.2f (target %.2f)\n", ev1, l1, target);
    ++evals;
    const float err = std::fabs(l1 - target);
    if (err < bestErr) bestErr = err, best = ev1, bestL = l1;
    float slope = (l1 - l0) / (ev1 - ev0);
    // reversal stocks get darker with exposure (negative slope); a flat (clipped) region takes a bounded step
    if (std::fabs(slope) < 2.f || !std::isfinite(slope)) slope = slope < 0.f ? -2.f : 2.f;
    const float next = std::clamp(ev1 + (target - l1) / slope, -kMaxEv, kMaxEv);
    ev0 = ev1;
    l0 = l1;
    ev1 = next;
  }
  if (!std::isfinite(best)) best = 0.f;
  if (info) {
    info->ev = best;
    info->targetL = target;
    info->filmL = bestL;
    info->filmL0 = filmL0;
    info->evals = evals;
  }
  return best;
}

static float lightnessOfY(double Y) {
  Y = std::clamp(Y, 0.0, 1.0);
  return float(Y > 0.008856 ? 116.0 * std::cbrt(Y) - 16.0 : 903.3 * Y);
}
static double yOfLightness(double L) {
  const double f = (L + 16.0) / 116.0;
  return L > 8.0 ? f * f * f : L / 903.3;
}

float chooseFilmEv(const film::FilmStock* stock, const SceneStats& st, const FilmMatchOptions& opt, FilmMatchInfo* info) {
  FilmMatchInfo local;
  FilmMatchInfo& m = info ? *info : local;
  m.p2 = st.p2;
  m.p50 = st.p50;
  m.p995 = st.p995;
  m.clipFrac = st.clipFrac;
  m.latitudeOk = false;
  m.conflict = false;
  m.bound = FilmBound::None;
  FilmLatitude lat;
  if (stock) lat = filmLatitude(*stock);
  float lo = 0.f, hi = 0.f, ev = 0.f;
  if (filmExposureWindow(lat, st, lo, hi, opt.shoulderMarginReversal)) {
    m.latitudeOk = true;
    m.evLo = lo;
    m.evHi = hi;
    m.conflict = lo > hi;
    if (lat.reversal) {  // slide: the (unclipped) highlight sits at the shoulder margin, the shadows block up if they must
      ev = hi;
      m.bound = FilmBound::Shoulder;
    } else {  // negative: shadows above the toe with the overexposure bias, never past the shoulder window
      ev = lo + opt.negativeBiasEv;
      m.bound = FilmBound::Toe;
      if (ev > hi) {
        ev = std::max(hi, lo);  // scene wider than the latitude: keep the shadows, highlights roll off
        m.bound = lo > hi ? FilmBound::Toe : FilmBound::Shoulder;
      }
    }
  } else {
    m.bound = FilmBound::Fallback;
    static std::mutex mtx;
    static std::set<std::string> seen;
    const std::string id = stock ? stock->stock : std::string("(unknown)");
    std::lock_guard<std::mutex> lock(mtx);
    if (seen.insert(id).second)
      std::fprintf(stderr, "film match: no usable density curve for '%s', film EV 0\n", id.c_str());
  }
  if (!std::isfinite(ev)) ev = 0.f;
  ev = std::clamp(ev, -4.f, 4.f);
  m.ev = ev;
  return ev;
}

// Travel of the print / scan exposure (stops each way). A negative scanned directly keeps ratios and no longer clips per channel, so a bright frame at film_shoot +1 needs
// a longer scan travel than a print does (the paper clips; the scan keeps adding detail to the highlights).
constexpr float kScanMaxEv = 6.f;  // solved scan EVs on the 8 acceptance scenes at film_shoot +-1: -5.2 .. +3.0 (portra_400 scan)

FilmPrintRange filmPrintRange(const std::shared_ptr<const film::FilmLibrary>& lib, const std::string& filmId,
                              const std::string& paperId) try {
  static std::mutex mtx;
  static std::map<std::string, FilmPrintRange> cache;
  FilmPrintRange r;
  if (!lib) return r;
  const bool mapped = filmPaperMappingEnabled();
  const std::string key = filmId + "|" + paperId + "|" + std::to_string(std::uintptr_t(lib.get())) + (mapped ? "|m" : "");
  {
    std::lock_guard<std::mutex> lock(mtx);
    auto it = cache.find(key);
    if (it != cache.end()) return it->second;
  }
  const film::FilmStock* st = lib->find(filmId);
  if (!st || st->isPrintMedium()) return r;
  const bool scan = paperId == "none" || !lib->find(paperId);
  film::FilmParams fp;
  fp.film = filmId;
  fp.paper = scan ? std::string("none") : paperId;
  fp.camera.autoExposure = false;
  applyFilmPaperMapping(fp);
  fp.disableSpatialAndStochastic();
  film::FilmSimulator sim(lib);
  auto patch = [&](float sceneEv, float printEv) -> float {
    fp.enlarger.printExposure = std::exp2(-double(printEv));
    std::string err;
    if (!sim.setParams(fp, &err)) return -1.f;
    ImageF in(8, 8), out;
    const float v = 0.184f * std::exp2(sceneEv);
    for (float& x : in.data) x = v;
    if (!sim.render(in, out)) return -1.f;
    return medianLightness(out);
  };
  // bright scene + short exposure = paper base (Dmin); dark scene + long exposure = Dmax. A film with no print (scan /
  // projection) has no paper exposure to vary: only the scene's extremes.
  const float lw = patch(8.f, scan ? 0.f : 8.f), lb = patch(-8.f, scan ? 0.f : -8.f);
  if (lw < 0.f || lb < 0.f) return r;
  r.ok = true;
  r.scan = scan;
  r.lWhite = lw;
  r.lBlack = lb;
  r.yWhite = float(yOfLightness(lw));
  r.yBlack = float(yOfLightness(lb));
  r.hiL = lightnessOfY(double(r.yWhite) * std::pow(10.0, -double(kPaperWhiteMarginD)));
  r.loL = lightnessOfY(double(r.yBlack) * std::pow(10.0, double(kPaperBlackMarginD)));
  // (a negative scanned by the lab scanner model has no clear-film white to protect: the lamp gain is the scan exposure, the tone shoulder
  // clips softly; it gets the longer scan travel kScanMaxEv)
  // (a slide's scan EV is a midtone curve anchored at the clear film: no white clip; the curve needs the longer travel too, a power on t moves the median less per stop than a gain)
  if (scan) r.evTravel = r.maxPrintEv = kScanMaxEv;
  std::lock_guard<std::mutex> lock(mtx);
  cache[key] = r;
  return r;
} catch (...) {
  return {};
}

static float printEvLimit(const FilmPrintRange& r) { return r.ok ? r.evTravel : kFilmMaxPrintEv; }

float& filmPrintStartHint() {
  thread_local float v = std::nanf("");
  return v;
}

float solvePrintEv(const std::function<float(float)>& printL, float target, const FilmPrintRange& range, FilmMatchInfo* info, float tolerance, float startEv) {
  FilmMatchInfo local;
  FilmMatchInfo& m = info ? *info : local;
  float t = target;
  PrintBound bound = PrintBound::None;
  if (range.ok) {
    m.paperLoL = range.loL;
    m.paperHiL = range.hiL;
    if (t > range.hiL) t = range.hiL, bound = PrintBound::PaperWhite;
    else if (t < range.loL) t = range.loL, bound = PrintBound::PaperBlack;
  }
  // L* rises monotonically with the print EV but not linearly (paper toe / shoulder): bracket, then Illinois regula falsi
  const float tol = tolerance;
  int evals = 0;
  auto f = [&](float e) {
    ++evals;
    return printL(e) - t;
  };
  const float evLim = printEvLimit(range);
  const float limLo = -evLim, limHi = range.ok ? std::min(range.maxPrintEv, evLim) : evLim;
  float xa = std::clamp(startEv, limLo, limHi), fa = f(xa), xb = xa, fb = fa;
  float ev = xa, fbest = fa;
  if (std::fabs(fa) > tol) {
    const float dir = fa < 0.f ? 1.f : -1.f;  // brighter print = higher L*
    float step = 1.5f;
    bool bracketed = false;
    for (int i = 0; i < 6; ++i) {
      const float xn = std::clamp(xb + dir * step, limLo, limHi);
      if (xn == xb) break;
      xa = xb, fa = fb;
      xb = xn, fb = f(xb);
      if (std::fabs(fb) < std::fabs(fbest)) ev = xb, fbest = fb;
      if ((fa < 0.f) != (fb < 0.f)) {
        bracketed = true;
        break;
      }
      step *= 1.5f;
    }
    if (bracketed) {
      float side = 0.f;
      for (int i = 0; i < 8 && std::fabs(fbest) > tol; ++i) {
        const float denom = fb - fa;
        float xm = std::fabs(denom) > 1e-6f ? xb - fb * (xb - xa) / denom : 0.5f * (xa + xb);
        xm = std::clamp(xm, std::min(xa, xb), std::max(xa, xb));
        const float fm = f(xm);
        if (std::fabs(fm) < std::fabs(fbest)) ev = xm, fbest = fm;
        if ((fm < 0.f) == (fb < 0.f)) {
          xb = xm, fb = fm;
          if (side < 0.f) fa *= 0.5f;
          side = -1.f;
        } else {
          xa = xm, fa = fm;
          if (side > 0.f) fb *= 0.5f;
          side = 1.f;
        }
      }
    }
  }
  FilmMatchInfo tmp;
  tmp.filmL = fbest + t;
  tmp.evals = evals;
  if (bound == PrintBound::None && std::fabs(fbest) > 1.0f) bound = PrintBound::SolverLimit;
  float evc = std::clamp(ev, limLo, limHi);
  float Lp = tmp.filmL;
  if (range.ok && range.maxPrintEv < evLim && fbest < -tol && evc >= limHi - 1e-4f)
    bound = PrintBound::PaperWhite;  // no print: the lamp may not lift the clear film above display white
  m.printEv = evc;
  m.keyL = t;
  m.printL = Lp;
  m.printBound = bound;
  m.printEvals = tmp.evals;
  return m.printEv;
}

float meterEv(const SceneStats& st0) {
  if (!(st0.logMean > 0.f)) return 0.f;
  return std::log2(kFilmGreyCard / st0.logMean);
}

float sceneKeyEv(float keyL, float defScale) {
  const double Y = std::max(yOfLightness(double(keyL)), 1e-4);
  float scale = defScale;  // DAPPLE_FILM_SCENE_EV_SCALE overrides (v5 default kFilmSceneKeyScale, v7 default 1)
  if (const char* v = std::getenv("DAPPLE_FILM_SCENE_EV_SCALE")) scale = std::strtof(v, nullptr);
  return std::clamp(scale * float(std::log2(Y / double(kFilmGreyCard))) / kFilmSystemGamma, kFilmSceneEvMin, kFilmSceneEvMax);
}

void filmInputAdaptation(const EditParams& p, double* x, double* y, double* D) {
  *x = *y = 0.0;
  *D = 1.0;
  // film_wb is two-sided: -1 fully neutralised, 0 half (default), +1 the film's own response to the scene light; kept share 0.5 + 0.5 * film_wb
  const double wb = 0.5 + 0.5 * std::clamp(double(p.filmWb), -1.0, 1.0);
  if (!(wb > 0.0) || !(p.filmSceneX > 0.f) || !(p.filmSceneY > 0.f)) return;
  namespace fd = film::detail;
  EditParams c = p;
  c.clamp();
  float g[3];
  engine::point::whiteBalanceGain(c, g);  // the gain the user's white balance applies to the white-balanced data
  const fd::Vec3 w = {1.0 / g[0], 1.0 / g[1], 1.0 / g[2]};  // the colour that gain turns neutral: the light the edit declares
  const fd::Vec3 xyz = fd::mul(fd::adaptationMatrix(fd::cat16(), fd::kD50x, fd::kD50y, p.filmSceneX, p.filmSceneY), fd::mul(fd::prophotoToXyz(), w));
  const double s = xyz[0] + xyz[1] + xyz[2];
  if (!(s > 0.0)) return;
  *x = xyz[0] / s;
  *y = xyz[1] / s;
  *D = 1.0 - wb;
}

void applyFilmWb(film::FilmParams& fp, const EditParams& p) {
  double x, y, D;
  filmInputAdaptation(p, &x, &y, &D);
  fp.camera.sceneWhiteX = x;
  fp.camera.sceneWhiteY = y;
  fp.camera.adaptationDegree = D;
}

bool filmReferenceXy(const film::FilmStock& s, double* x, double* y) {
  film::detail::Spec e;
  if (!film::detail::illuminant(s.referenceIlluminant, e)) return false;
  film::detail::xyOfXyz(film::detail::illuminantXyz(e), *x, *y);
  return true;
}

void scenePlacement(const FilmLatitude& lat, const SceneStats& st, float ev, float* belowToe, float* aboveShoulder) {
  if (belowToe) *belowToe = 0.f;
  if (aboveShoulder) *aboveShoulder = 0.f;
  if (!lat.ok || !(st.p995 > 0.f)) return;
  const float lHi = std::log10(st.p995 / 0.184f) + ev * 0.30103f;
  const float lLo = std::log10(std::max(st.p2, kShadowFloorY) / 0.184f) + ev * 0.30103f;
  if (belowToe) *belowToe = std::max(0.f, (lat.toe - lLo) / 0.30103f);
  if (aboveShoulder) *aboveShoulder = std::max(0.f, (lHi - lat.shoulder) / 0.30103f);
}

// ---- print-exposure calibrations on disk (wave 9) ----------------------------------------------------------------------------------------------------
// filmPrintConstant costs ~190 ms per (stock, paper, EV bucket) on a phone and does not depend on the photo: one 40-byte file per constant in the film table
// directory (setFilmCalibrationDisk, called with the table directory), keyed by the pack content hash + build salt + the cache key, checksummed, written
// atomically from a detached thread (never on the calling frame thread), a bad file is ignored and recomputed.
namespace {
struct CalibDisk {
  std::mutex m;
  std::string dir, salt;
};
CalibDisk& calibDisk() {
  static CalibDisk* c = new CalibDisk;
  return *c;
}
std::uint64_t calibFnv(const void* p, std::size_t n, std::uint64_t h = 14695981039346656037ull) {
  const auto* b = static_cast<const unsigned char*>(p);
  for (std::size_t i = 0; i < n; ++i) h = (h ^ b[i]) * 1099511628211ull;
  return h;
}
std::string calibPath(const std::string& key, std::string& dirOut) {
  std::string salt;
  {
    CalibDisk& c = calibDisk();
    std::lock_guard<std::mutex> lock(c.m);
    dirOut = c.dir, salt = c.salt;
  }
  if (dirOut.empty()) {  // not configured by the app: the directory of tests and benches
    if (const char* e = std::getenv("DAPPLE_FILM_TABLE_DIR")) dirOut = e, salt = "env";
  }
  if (dirOut.empty() || std::getenv("DAPPLE_FILM_DISK_OFF")) return {};
  const std::uint64_t pack = film::libraryContentHash();
  std::uint64_t h = calibFnv(salt.data(), salt.size(), calibFnv(&pack, sizeof pack));
  h = calibFnv(key.data(), key.size(), h);
  char nm[64];
  std::snprintf(nm, sizeof nm, "calib_%016llx.bin", (unsigned long long)h);
  return (std::filesystem::path(dirOut) / nm).string();
}
// layout: magic u32, format u32, key hash u64, value f32, checksum u64 of the preceding bytes
bool calibLoad(const std::string& path, const std::string& key, float& v) {
  std::ifstream in(path, std::ios::binary);
  if (!in) return false;
  char b[28];
  in.read(b, sizeof b);
  if (in.gcount() != std::streamsize(sizeof b)) return false;
  std::uint32_t magic, ver;
  std::uint64_t kh, sum;
  float val;
  std::memcpy(&magic, b, 4), std::memcpy(&ver, b + 4, 4), std::memcpy(&kh, b + 8, 8), std::memcpy(&val, b + 16, 4), std::memcpy(&sum, b + 20, 8);
  if (magic != 0x42434644u || ver != 1 || kh != calibFnv(key.data(), key.size()) || sum != calibFnv(b, 20) || !std::isfinite(val)) {
    std::error_code ec;
    in.close();
    std::filesystem::remove(path, ec);
    return false;
  }
  v = val;
  return true;
}
void calibStore(const std::string& path, const std::string& key, float v) {
  char b[28];
  const std::uint32_t magic = 0x42434644u, ver = 1;
  const std::uint64_t kh = calibFnv(key.data(), key.size());
  std::memcpy(b, &magic, 4), std::memcpy(b + 4, &ver, 4), std::memcpy(b + 8, &kh, 8), std::memcpy(b + 16, &v, 4);
  const std::uint64_t sum = calibFnv(b, 20);
  std::memcpy(b + 20, &sum, 8);
  static const std::string tag = std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()) + "_" + std::to_string(reinterpret_cast<std::uintptr_t>(&tag));
  const std::string tmp = path + "." + tag + ".tmp";
  std::error_code ec;
  std::filesystem::create_directories(std::filesystem::path(path).parent_path(), ec);
  {
    std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
    if (!out) return;
    out.write(b, sizeof b);
  }
  std::filesystem::rename(tmp, path, ec);
  if (ec) {
    std::filesystem::remove(path, ec);
    std::filesystem::rename(tmp, path, ec);
    if (ec) std::filesystem::remove(tmp, ec);
  }
}
}  // namespace
void setFilmCalibrationDisk(const std::string& dir, const std::string& salt) {
  CalibDisk& c = calibDisk();
  std::lock_guard<std::mutex> lock(c.m);
  c.dir = dir, c.salt = salt;
}

namespace {
// Reference calibration, kept for the tests and DAPPLE_FILM_CALIB_BAKED=1: an 8 x 8 grey patch through a freshly baked simulator for every probe of the solve.
float calibrateBaked(const std::shared_ptr<const film::FilmLibrary>& lib, const std::string& filmId, const std::string& paperId, float deltaEv) {
  const film::FilmStock* st = lib ? lib->find(filmId) : nullptr;
  if (!st || st->isPrintMedium() || paperId == "none" || !lib->find(paperId)) return 0.f;
  const FilmPrintRange range = filmPrintRange(lib, filmId, paperId);
  if (!range.ok) return 0.f;
  film::FilmParams fp;
  fp.film = filmId;
  fp.paper = paperId;
  fp.camera.autoExposure = false;
  applyFilmPaperMapping(fp);
  fp.disableSpatialAndStochastic();
  film::FilmSimulator sim(lib);
  const float conv = st->positive() ? kFilmReversalBiasEv : kFilmNegativeBiasEv;
  const float g = std::exp2(conv + deltaEv);
  const float gain3[3] = {g, g, g};
  auto patch = [&](float printEv) -> float {
    fp.enlarger.printExposure = std::exp2(-double(printEv));
    std::string err;
    if (!sim.setParams(fp, &err)) return 0.f;
    ImageF in(8, 8), out;
    for (float& x : in.data) x = kFilmGreyCard;
    if (!sim.render(in, out, nullptr, gain3)) return 0.f;
    return medianLightness(out);
  };
  // mid grey: L* 50 relative to the paper white as displayed (Y = 0.184 * white Y)
  const float target = lightnessOfY(double(kFilmGreyCard) * double(range.yWhite));
  FilmPrintRange open;  // no limits: this is a calibration, not a target
  return solvePrintEv(patch, target, open, nullptr);
}

// The calibration by direct evaluation of the film model: the display colour of the one grey pixel (the 8 x 8 patch is uniform) at each probed print exposure,
// the model built once for all the requested EV buckets (a table bake per probe took 190 ms on a phone and ~400 ms per bucket on the desktop; the model
// alone is built once and a probe costs microseconds). The solve runs to a tight tolerance because probes are free.
bool calibrateDirect(const std::shared_ptr<const film::FilmLibrary>& lib, const std::string& filmId, const std::string& paperId, const std::vector<float>& deltas,
                     std::vector<float>& out) {
  out.assign(deltas.size(), 0.f);
  const film::FilmStock* st = lib ? lib->find(filmId) : nullptr;
  if (!st || st->isPrintMedium() || paperId == "none" || !lib->find(paperId)) return false;
  const FilmPrintRange range = filmPrintRange(lib, filmId, paperId);
  if (!range.ok) return false;
  film::FilmParams fp;
  fp.film = filmId;
  fp.paper = paperId;
  fp.camera.autoExposure = false;
  applyFilmPaperMapping(fp);
  fp.disableSpatialAndStochastic();
  film::FilmSimulator sim(lib);
  const float conv = st->positive() ? kFilmReversalBiasEv : kFilmNegativeBiasEv;
  const float target = lightnessOfY(double(kFilmGreyCard) * double(range.yWhite));
  FilmPrintRange open;
  return sim.probeUniform(fp, [&](const film::FilmSimulator::UniformEval& eval) {
    for (std::size_t k = 0; k < deltas.size(); ++k) {
      const double g = double(kFilmGreyCard) * std::exp2(double(conv + deltas[k]));
      const double rgb[3] = {g, g, g};
      auto patch = [&](float printEv) -> float {
        double o[3];
        eval(rgb, std::exp2(-double(printEv)), o);
        ImageF px(1, 1);
        for (int c = 0; c < 3; ++c) px.data[c] = float(o[c]);
        return medianLightness(px);
      };
      out[k] = solvePrintEv(patch, target, open, nullptr, 0.02f);
    }
  });
}

std::mutex gCalMtx;
std::map<std::string, float> gCalMem;
// "|v2": direct-evaluation constants (the on-disk files of the baked calibration have other keys and are never read)
std::string calibKeyOf(const std::shared_ptr<const film::FilmLibrary>& lib, const std::string& filmId, const std::string& paperId, float deltaEv, bool scan) {
  return filmId + "|" + (scan ? std::string("none") : paperId) + "|" + std::to_string(std::uintptr_t(lib.get())) + (filmPaperMappingEnabled() ? "|m" : "") +
         (filmPaperMapStretchesBlack() ? "b" : "") + "|d" + std::to_string(int(std::lround(deltaEv * 1000.f))) + "|v3";
}
std::string diskKeyOf(const std::string& key, const std::shared_ptr<const film::FilmLibrary>& lib) {  // without the library pointer (the pack hash is in the file name)
  std::string dkey = key;
  const std::string ps = std::to_string(std::uintptr_t(lib.get()));
  const auto pp = dkey.find("|" + ps);
  if (pp != std::string::npos) dkey.erase(pp + 1, ps.size());
  return dkey;
}
// DAPPLE_FILM_CALIB_BAKED=1: the previous table-bake calibration, one bucket per miss, no prefill (A/B switch of the bench, golden hashes of before)
bool bakedCalibration() {
  static const bool baked = [] {
    const char* e = std::getenv("DAPPLE_FILM_CALIB_BAKED");
    return e && e[0] && e[0] != '0';
  }();
  return baked;
}
// The buckets a film_shoot drag can reach (+-3 EV, the constant interpolates to the next bucket): the order of the prewarm, outward from 0.
std::vector<float> reachableBuckets() {
  std::vector<float> d;
  for (int i = 0; i < 15; ++i) d.push_back(i == 0 ? 0.f : (i & 1 ? 0.5f : -0.5f) * float((i + 1) / 2));
  return d;
}

// Fills memory and disk with the constants of the requested buckets and returns the number of buckets that had to be evaluated. One model serves them all.
int ensureConstants(const std::shared_ptr<const film::FilmLibrary>& lib, const std::string& filmId, const std::string& paperId, const std::vector<float>& deltas) {
  std::vector<std::string> keys(deltas.size());
  std::vector<std::size_t> need;
  for (std::size_t i = 0; i < deltas.size(); ++i) {
    keys[i] = calibKeyOf(lib, filmId, paperId, deltas[i], false);
    {
      std::lock_guard<std::mutex> lock(gCalMtx);
      if (gCalMem.count(keys[i])) continue;
    }
    std::string dir;
    const std::string dkey = diskKeyOf(keys[i], lib), f = calibPath(dkey, dir);
    float v = 0.f;
    if (!f.empty() && calibLoad(f, dkey, v)) {
      std::lock_guard<std::mutex> lock(gCalMtx);
      gCalMem[keys[i]] = v;
    } else {
      need.push_back(i);
    }
  }
  if (need.empty()) return 0;
  std::vector<float> want, res;
  for (std::size_t i : need) want.push_back(deltas[i]);
  bool ok;
  if (bakedCalibration()) {
    for (float d : want) res.push_back(calibrateBaked(lib, filmId, paperId, d));
    ok = true;
  } else {
    ok = calibrateDirect(lib, filmId, paperId, want, res);
  }
  if (!ok) return 0;
  std::vector<std::pair<std::string, float>> disk;
  {
    std::lock_guard<std::mutex> lock(gCalMtx);
    for (std::size_t k = 0; k < need.size(); ++k) {
      gCalMem[keys[need[k]]] = res[k];
      disk.push_back({keys[need[k]], res[k]});
    }
  }
  std::string dir;
  if (!calibPath("probe", dir).empty())  // the disk cache is configured: one detached writer for the whole set
    std::thread([disk, lib] {
      for (const auto& kv : disk) {
        std::string d;
        const std::string dkey = diskKeyOf(kv.first, lib);
        const std::string f = calibPath(dkey, d);
        if (!f.empty()) calibStore(f, dkey, kv.second);
      }
    }).detach();
  return int(need.size());
}
}  // namespace

float filmPrintConstantBaked(const std::shared_ptr<const film::FilmLibrary>& lib, const std::string& filmId, const std::string& paperId, float deltaEv) {
  return calibrateBaked(lib, filmId, paperId, deltaEv);
}

float filmPrintConstant(const std::shared_ptr<const film::FilmLibrary>& lib, const std::string& filmId, const std::string& paperId,
                        float deltaEv) try {
  if (!lib) return 0.f;
  const film::FilmStock* st = lib->find(filmId);
  if (!st || st->isPrintMedium()) return 0.f;
  const bool scan = paperId == "none" || !lib->find(paperId);
  if (scan) return 0.f;  // the clear film is display white (the paper mapping): a lamp constant would only dim it, the slide is what it is
  const std::string key = calibKeyOf(lib, filmId, paperId, deltaEv, false);
  {
    std::lock_guard<std::mutex> lock(gCalMtx);
    auto it = gCalMem.find(key);
    if (it != gCalMem.end()) return it->second;
  }
  // a miss: every bucket a drag of this stock can reach is evaluated with the one model (about the cost of one bucket), the rest stay for later
  std::vector<float> deltas = reachableBuckets();
  bool listed = false;
  for (float d : deltas) listed |= std::fabs(d - deltaEv) < 1e-4f;
  if (!listed || bakedCalibration()) deltas = {deltaEv};
  ensureConstants(lib, filmId, paperId, deltas);
  std::lock_guard<std::mutex> lock(gCalMtx);
  auto it = gCalMem.find(key);
  return it != gCalMem.end() ? it->second : 0.f;
} catch (...) {
  return 0.f;
}

int filmPrintConstantsPrefill(const std::shared_ptr<const film::FilmLibrary>& lib, const std::string& filmId, const std::string& paperId) try {
  const film::FilmStock* st = lib ? lib->find(filmId) : nullptr;
  if (!st || st->isPrintMedium() || paperId == "none" || !lib->find(paperId) || bakedCalibration()) return 0;
  return ensureConstants(lib, filmId, paperId, reachableBuckets());
} catch (...) {
  return 0;
}

float filmPrintConstantAt(const std::shared_ptr<const film::FilmLibrary>& lib, const std::string& filmId, const std::string& paperId,
                          float deltaEv) {
  if (std::fabs(deltaEv) < 1e-4f) return filmPrintConstant(lib, filmId, paperId, 0.f);
  const float step = 0.5f;
  const float lo = std::floor(deltaEv / step) * step;
  const float t = (deltaEv - lo) / step;
  const float a = filmPrintConstant(lib, filmId, paperId, lo);
  if (t < 1e-4f) return a;
  const float b = filmPrintConstant(lib, filmId, paperId, lo + step);
  return a + (b - a) * t;
}

float inRangeFraction(const SceneStats& st, const FilmLatitude& lat, float ev) {
  if (!lat.ok || st.logH0.empty()) return 1.f;
  const float shift = ev * 0.30103f;  // logH = logH0 + shift in [toe, shoulder]
  const auto lo = std::lower_bound(st.logH0.begin(), st.logH0.end(), lat.toe - shift);
  const auto hi = std::upper_bound(st.logH0.begin(), st.logH0.end(), lat.shoulder - shift);
  return float(std::max<std::ptrdiff_t>(0, hi - lo)) / float(st.logH0.size());
}

float rangeFractionFor(float l) {
  l = std::clamp(l, -1.f, 1.f);
  return l < 0.f ? kFilmRangeFraction + (kFilmRangeFractionMin - kFilmRangeFraction) * (-l)
                 : kFilmRangeFraction + (kFilmRangeFractionMax - kFilmRangeFraction) * l;
}

namespace {
// Rule A: keep the shared exposure when `target` of the scene is inside the range, else the nearest EV (smallest move) that reaches
// it, else the EV that maximises the share (ties: nearest to the shared exposure).
float placeEv(const SceneStats& st, const FilmLatitude& lat, float shared, float target) {
  if (!lat.ok || st.logH0.empty()) return shared;
  if (inRangeFraction(st, lat, shared) >= target) return shared;
  float bestReach = shared, bestReachDist = 1e9f, bestAny = shared, bestFrac = -1.f, bestAnyDist = 1e9f;
  for (int i = -120; i <= 120; ++i) {
    const float ev = shared + 0.05f * float(i);
    const float f = inRangeFraction(st, lat, ev), d = std::fabs(ev - shared);
    if (f >= target && d < bestReachDist) bestReach = ev, bestReachDist = d;
    if (f > bestFrac + 1e-6f || (std::fabs(f - bestFrac) <= 1e-6f && d < bestAnyDist)) bestAny = ev, bestFrac = f, bestAnyDist = d;
  }
  return bestReachDist < 1e8f ? bestReach : bestAny;
}

// film_shoot: between the EV where the share falls to kFilmShootEdgeFraction on the under side and on the over side
float shootEv(const SceneStats& st, const FilmLatitude& lat, float autoEv, float s) {
  s = std::clamp(s, -1.f, 1.f);
  if (s == 0.f || !lat.ok) return autoEv;
  const bool under = s < 0.f;
  const float dir = under ? -1.f : 1.f;
  float ev = autoEv;
  if (inRangeFraction(st, lat, autoEv) >= kFilmShootEdgeFraction) {
    while (std::fabs(ev + dir * 0.05f - autoEv) <= kFilmShootMaxEv && inRangeFraction(st, lat, ev + dir * 0.05f) >= kFilmShootEdgeFraction)
      ev += dir * 0.05f;
  } else {
    ev = autoEv + dir * 1.f;  // the scene does not fit this stock at all: a fixed, safe travel
  }
  return autoEv + std::fabs(s) * (ev - autoEv);
}

// A scan (no print) may be exposed above the automatic lamp cap: raise the print range to `newMax` stops (the white limit follows).
void liftScanRange(FilmPrintRange& r, float newMax) {
  if (!(newMax > r.maxPrintEv)) return;
  r.hiL = lightnessOfY(yOfLightness(double(r.hiL)) * std::exp2(double(newMax - r.maxPrintEv)));
  r.maxPrintEv = newMax;
}

float compEv(float def, const char* env) {  // the env override is for measurements
  const char* e = std::getenv(env);
  return e ? std::strtof(e, nullptr) : def;
}
float scanCompUpEv() { return compEv(kFilmScanCompUpEv, "DAPPLE_FILM_SCAN_COMP_UP_EV"); }
float scanCompDownEv() { return compEv(kFilmScanCompDownEv, "DAPPLE_FILM_SCAN_COMP_DOWN_EV"); }
}  // namespace

namespace {
float encodedLightness(const double o[3]) {
  const float rl = color::srgbDecode(float(std::clamp(o[0], 0.0, 1.0))), gl = color::srgbDecode(float(std::clamp(o[1], 0.0, 1.0))),
              bl = color::srgbDecode(float(std::clamp(o[2], 0.0, 1.0)));
  const float Y = std::clamp(0.2126f * rl + 0.7152f * gl + 0.0722f * bl, 0.f, 1.f);
  return Y > 0.008856f ? 116.f * std::cbrt(Y) - 16.f : 903.3f * Y;
}
}  // namespace
// v9: the headroom of the film + print chain around the scene key, see film_match.h.
bool filmHeadroom(const std::shared_ptr<const film::FilmLibrary>& lib, const std::string& filmId, const std::string& paperId, float targetL,
                  float keyOffsetEv, float& up, float& down) try {
  up = down = 0.f;
  if (!lib) return false;
  const film::FilmStock* st = lib->find(filmId);
  if (!st || st->isPrintMedium()) return false;
  const bool scan = paperId == "none" || !lib->find(paperId);
  const bool haveT = std::isfinite(targetL);
  const int tq = haveT ? int(std::lround(targetL)) : -1000;  // cache: the target to 1 L*, the key to a quarter stop
  const float keyOff = 0.25f * std::round(std::clamp(keyOffsetEv, -6.f, 6.f) * 4.f);
  static std::mutex mtx;
  static std::map<std::string, std::pair<float, float>> cache;
  const std::string key = filmId + "|" + (scan ? std::string("none") : paperId) + "|" + std::to_string(std::uintptr_t(lib.get())) +
                          (filmPaperMappingEnabled() ? "|m|" : "|") + std::to_string(tq) + "|" + std::to_string(int(keyOff * 4.f));
  {
    std::lock_guard<std::mutex> lock(mtx);
    auto it = cache.find(key);
    if (it != cache.end()) return up = it->second.first, down = it->second.second, true;
  }
  FilmPrintRange range = filmPrintRange(lib, filmId, paperId);
  if (!range.ok) return false;
  film::FilmParams fp;
  fp.film = filmId;
  fp.paper = scan ? std::string("none") : paperId;
  fp.camera.autoExposure = false;
  applyFilmPaperMapping(fp);
  fp.disableSpatialAndStochastic();
  const bool reversal = st->positive();
  const double conv = reversal ? kFilmReversalBiasEv : kFilmNegativeBiasEv;
  float printEv = scan ? 0.f : filmPrintConstant(lib, filmId, paperId, 0.f);
  constexpr int kN = 73, kI0 = 36;  // -9 .. +9 EV around the key, quarter steps
  float L[kN];
  film::FilmSimulator sim(lib);
  const bool ok = sim.probeUniform(fp, [&](const film::FilmSimulator::UniformEval& eval) {
    auto lAt = [&](float rel, float shift, float pev) {
      const double g = double(kFilmGreyCard) * std::exp2(conv + double(keyOff + rel + shift));
      const double rgb[3] = {g, g, g};
      double o[3];
      eval(rgb, std::exp2(-double(pev)), o);
      return encodedLightness(o);
    };
    float shift = 0.f;
    if (haveT) {  // the print / scan exposure that puts the key at the target; a slide whose scan ran out moves the film EV (as v7 does)
      if (range.scan) liftScanRange(range, std::max(range.maxPrintEv, printEv) + scanCompUpEv());
      auto solveAt = [&](float sh, FilmMatchInfo* o) {
        auto pl = [&](float e) { return lAt(0.f, sh, e); };
        return solvePrintEv(pl, targetL, range, o, 0.2f, printEv);
      };
      FilmMatchInfo mi;
      float pe = solveAt(0.f, &mi);
      const bool bound = mi.printBound == PrintBound::PaperWhite || mi.printBound == PrintBound::PaperBlack || mi.printBound == PrintBound::SolverLimit;
      if ((reversal || range.scan) && bound && std::fabs(mi.printL - targetL) > 3.f) {
        const float dir = mi.printL < targetL ? 1.f : -1.f;
        float good = 0.f, bad = dir * 4.f;
        FilmMatchInfo e;
        float pb = solveAt(bad, &e);
        if (std::fabs(e.printL - targetL) <= 3.f) {
          for (int i = 0; i < 6; ++i) {
            const float mid = 0.5f * (good + bad);
            FilmMatchInfo t2;
            const float pm = solveAt(mid, &t2);
            if (std::fabs(t2.printL - targetL) <= 3.f) bad = mid, pb = pm;
            else good = mid;
          }
        }
        shift = bad, pe = pb;
      }
      printEv = pe;
    }
    for (int i = 0; i < kN; ++i) L[i] = lAt(0.25f * float(i - kI0), shift, printEv);
  });
  if (!ok) return false;
  const float hiL = range.lWhite - 4.f, loL = range.lBlack + 4.f;
  up = down = 9.f;
  for (int i = kI0; i + 1 < kN; ++i)
    if (L[i + 1] >= hiL) {
      up = 0.25f * float(i - kI0) + 0.25f * std::clamp((hiL - L[i]) / std::max(L[i + 1] - L[i], 1e-3f), 0.f, 1.f);
      break;
    }
  if (L[kI0] >= hiL) up = 0.f;
  for (int i = kI0; i > 0; --i)
    if (L[i - 1] <= loL) {
      down = 0.25f * float(kI0 - i) + 0.25f * std::clamp((L[i] - loL) / std::max(L[i] - L[i - 1], 1e-3f), 0.f, 1.f);
      break;
    }
  if (L[kI0] <= loL) down = 0.f;
  std::lock_guard<std::mutex> lock(mtx);
  cache[key] = {up, down};
  return true;
} catch (...) {
  up = down = 0.f;
  return false;
}

FilmExposure solveMeter(const MeterInputs& in, FilmMatchInfo* info) try {
  FilmMatchInfo local;
  FilmMatchInfo& mi = info ? *info : local;
  const film::FilmStock* stock = in.lib ? in.lib->find(in.film) : nullptr;
  const bool reversal = stock && stock->positive();
  FilmLatitude lat;
  if (stock) lat = filmLatitude(*stock);
  mi.meterY = in.st0.logMean;
  mi.evMeter = meterEv(in.st0);
  const bool v7 = std::isfinite(in.targetL) && bool(in.medianL);
  mi.evScene = sceneKeyEv(in.keyL0, v7 ? 1.f : kFilmSceneKeyScale);
  mi.keyL0 = in.keyL0;
  mi.p2 = in.stFull.p2, mi.p50 = in.stFull.p50, mi.p995 = in.stFull.p995, mi.clipFrac = in.stFull.clipFrac;
  const float conv = reversal ? kFilmReversalBiasEv : in.negativeBiasEv;
  const float shared = std::clamp(mi.evMeter + mi.evScene + conv, -6.f, 6.f);
  mi.sharedEv = shared;
  const float target = rangeFractionFor(in.latitude);
  float autoEv = placeEv(in.stFull, lat, shared, target);
  {  // a slide is exposed for its highlights: never past the EV that puts the scene's p99.5 at the shoulder margin. Only a cap: a scene with
     // room above keeps its placement (setting the EV to that limit over-exposes a low-contrast slide, which the scan then pulls down flat);
     // a high-contrast one (sunlit subject, dark surround) keeps its colour in the highlights and the scan lifts the midtones to the key.
     // At most kSlideProtectMaxEv: beyond it the highlight is a source / specular a photographer lets go, and the scan that lifts the
     // midtones back starts lifting the paper black too (14 stop ramp, share at L* < 8: 17 % at 0 / 1 stop, 12 % at 1.5, 0 % at 2)
    constexpr float kSlideProtectMaxEv = 1.f;
    float lo = 0.f, hi = 0.f;
    if (reversal && filmExposureWindow(lat, in.stFull, lo, hi)) autoEv = std::max(std::min(autoEv, hi), autoEv - kSlideProtectMaxEv);
  }
  float filmEv = std::clamp(shootEv(in.stFull, lat, autoEv, in.shoot), -9.f, 9.f);
  // film_shoot is the character of the exposure on the film, not the brightness: a slide (or any scan: the lamp constant is fixed) shows
  // every shoot step directly as brightness, so the scan exposure is solved to hold the median of the automatic render. The compensation
  // is bounded (kFilmScanCompUpEv / kFilmScanCompDownEv); the film EV travel is shortened (bisection) to what that bound can hold.
  float holdTarget = 0.f, holdPrint = 0.f;
  bool hold = false;
  FilmPrintRange holdRange;
  if (!v7 && in.shoot != 0.f && in.medianL) {
    holdRange = filmPrintRange(in.lib, in.film, in.paper);
    if (holdRange.ok && (reversal || holdRange.scan)) {
      hold = true;
      holdPrint = filmPrintConstant(in.lib, in.film, in.paper, 0.f);
      const float autoFilmEv = std::clamp(autoEv, -9.f, 9.f);
      holdTarget = in.medianL(autoFilmEv, holdPrint);
      const float up = scanCompUpEv(), down = scanCompDownEv();
      holdRange.hiL = std::max(holdRange.hiL, holdTarget);  // the target is a median that the automatic render already reaches
      holdRange.loL = std::min(holdRange.loL, holdTarget);
      if (holdRange.scan) liftScanRange(holdRange, std::max(holdRange.maxPrintEv, holdPrint) + up);
      const bool under = in.shoot < 0.f;
      // holdable: the lamp can bring the median of this film EV back to the target within +up / -down (the direction follows the stock:
      // an under-exposed slide is dark, an under-exposed negative scanned as it is is light)
      auto holdable = [&](float e) {
        if (in.medianL(e, holdPrint) < holdTarget) return in.medianL(e, std::min(holdPrint + up, printEvLimit(holdRange))) >= holdTarget;
        return in.medianL(e, std::max(holdPrint - down, -printEvLimit(holdRange))) <= holdTarget;
      };
      // the travel of the axis ends at the film EV whose hold needs +kFilmScanCompUpEv (-1) / -kFilmScanCompDownEv (+1) of scan exposure; the full
      // -1..+1 maps linearly in film EV onto that range (never wider than the latitude rule allows)
      float edge = std::clamp(shootEv(in.stFull, lat, autoEv, under ? -1.f : 1.f), -9.f, 9.f);
      if (!holdable(edge)) {
        float good = autoFilmEv, bad = edge;
        for (int i = 0; i < 8; ++i) {
          const float mid = 0.5f * (good + bad);
          (holdable(mid) ? good : bad) = mid;
        }
        edge = good;
      }
      filmEv = autoFilmEv + std::fabs(std::clamp(in.shoot, -1.f, 1.f)) * (edge - autoFilmEv);
    }
  }
  mi.shootEv = filmEv;
  mi.ev = filmEv;
  mi.printDelta = filmEv - shared;
  mi.fracShared = inRangeFraction(in.stFull, lat, shared);
  mi.fracFinal = inRangeFraction(in.stFull, lat, filmEv);
  if (lat.ok && !in.stFull.logH0.empty()) {
    const float shift = filmEv * 0.30103f;
    const auto& v = in.stFull.logH0;
    mi.fracBelowToe = float(std::lower_bound(v.begin(), v.end(), lat.toe - shift) - v.begin()) / float(v.size());
    mi.fracAboveShoulder = float(v.end() - std::upper_bound(v.begin(), v.end(), lat.shoulder - shift)) / float(v.size());
    float lo = 0.f, hi = 0.f;
    if (filmExposureWindow(lat, in.stFull, lo, hi)) mi.latitudeOk = true, mi.evLo = lo, mi.evHi = hi;
    scenePlacement(lat, in.stFull, filmEv, &mi.stopsBelowToe, &mi.stopsAboveShoulder);
  }
  // print / scan exposure: the per stock + paper constant; a negative whose EV moved is printed down / up by the lab
  float printEv = reversal ? filmPrintConstant(in.lib, in.film, in.paper, 0.f)
                           : filmPrintConstantAt(in.lib, in.film, in.paper, mi.printDelta);
  mi.printConst = printEv;
  if (v7) {
    // v7: the film EV is the character of the exposure; the print / scan exposure is solved per image to the target key (the develop render's
    // median at the user's exposure), within what the paper / scan reaches (solvePrintEv clamps and reports the bound).
    FilmPrintRange range = filmPrintRange(in.lib, in.film, in.paper);
    if (range.ok) {
      const float hint = printEv;
      if (range.scan) liftScanRange(range, std::max(range.maxPrintEv, hint) + scanCompUpEv());
      int evals = 0;
      auto solveAt = [&](float fev, FilmMatchInfo* o) {
        auto pl = [&](float e) { ++evals; return in.medianL(fev, e); };
        return solvePrintEv(pl, in.targetL, range, o, 0.5f, hint);
      };
      printEv = solveAt(filmEv, &mi);
      // an under-exposed slide (film_shoot < 0): the scan lifts it by at most kSlideScanLiftEv over the scan of the automatic exposure. Beyond
      // that a scan only brings up the dense film's dye / base colour (fwolny Velvia at film_shoot -0.8: +4.2 EV over the automatic scan, purple
      // milky shadows and a magenta face); the rest of the under-exposure stays as what it is on a light table, a darker, denser slide
      constexpr float kSlideScanLiftEv = 1.5f;
      const float autoFilmEv = std::clamp(autoEv, -9.f, 9.f);
      if (reversal && filmEv < autoFilmEv - 1e-3f) {
        FilmMatchInfo autoInfo;
        const float autoScan = solveAt(autoFilmEv, &autoInfo);
        if (printEv > autoScan + kSlideScanLiftEv) {
          range.maxPrintEv = std::min(range.maxPrintEv, autoScan + kSlideScanLiftEv);
          printEv = solveAt(filmEv, &mi);
        }
      }
      // a slide (scan) whose scan exposure ran out: move the film EV toward the target inside the latitude window (re-solving the scan each step)
      float wlo = 0.f, whi = 0.f;
      const bool bound = mi.printBound == PrintBound::PaperWhite || mi.printBound == PrintBound::PaperBlack || mi.printBound == PrintBound::SolverLimit;
      if ((reversal || range.scan) && in.shoot == 0.f && bound && std::fabs(mi.printL - in.targetL) > 3.f && lat.ok &&
          filmExposureWindow(lat, in.stFull, wlo, whi)) {
        const bool up = mi.printL < in.targetL;
        const float edge = std::clamp(up ? whi : wlo, -9.f, 9.f);
        if (up ? edge > filmEv : edge < filmEv) {
          FilmMatchInfo bestInfo;
          float good = filmEv, badEv = edge, best = edge;
          float bestPe = solveAt(edge, &bestInfo);
          if (std::fabs(bestInfo.printL - in.targetL) <= 3.f) {  // the window end reaches it: bisect for the smallest move that does
            for (int i = 0; i < 4; ++i) {
              const float mid = 0.5f * (good + badEv);
              FilmMatchInfo t2;
              const float pm = solveAt(mid, &t2);
              if (std::fabs(t2.printL - in.targetL) <= 3.f) badEv = mid, best = mid, bestPe = pm, bestInfo = t2;
              else good = mid;
            }
          }
          {
            filmEv = best;
            printEv = bestPe;
            mi.keyL = bestInfo.keyL, mi.printL = bestInfo.printL, mi.printBound = bestInfo.printBound;
            mi.shootEv = mi.ev = filmEv;
            mi.printDelta = filmEv - shared;
            mi.fracFinal = inRangeFraction(in.stFull, lat, filmEv);
            if (!in.stFull.logH0.empty()) {
              const auto& v = in.stFull.logH0;
              mi.fracBelowToe = float(std::lower_bound(v.begin(), v.end(), lat.toe - filmEv * 0.30103f) - v.begin()) / float(v.size());
              mi.fracAboveShoulder = float(v.end() - std::upper_bound(v.begin(), v.end(), lat.shoulder - filmEv * 0.30103f)) / float(v.size());
              scenePlacement(lat, in.stFull, filmEv, &mi.stopsBelowToe, &mi.stopsAboveShoulder);
            }
          }
        }
      }
      mi.printConst = printEv;
      mi.printEvals = evals;
      if (std::getenv("DAPPLE_MATCH_TRACE"))
        std::fprintf(stderr, "v7: film EV %+.2f print EV %+.2f target %.1f median %.1f bound %d medianL evals %d\n", filmEv, printEv, in.targetL, mi.printL,
                     int(mi.printBound), evals);
    }
  }
  if (hold) {
    FilmMatchInfo held;
    auto pl = [&](float e) { return in.medianL(filmEv, e); };
    printEv = solvePrintEv(pl, holdTarget, holdRange, &held, 0.3f, holdPrint);
    mi.printConst = printEv;
    if (std::getenv("DAPPLE_MATCH_TRACE"))
      std::fprintf(stderr, "scan hold: shoot %+.2f film EV %+.2f (auto %+.2f) scan EV %+.2f median target %.1f\n", in.shoot, filmEv, std::clamp(autoEv, -9.f, 9.f), printEv, holdTarget);
  }
  if (in.print != 0.f && in.medianL) {
    FilmPrintRange range = filmPrintRange(in.lib, in.film, in.paper);
    if (range.ok) {
      const float s = std::clamp(in.print, -1.f, 1.f);
      const float hiL0 = range.hiL;  // the usable white before a scan lift: the lift moves the lamp cap, not the median ceiling
      if (range.scan && s > 0.f) {  // no print: the positive end may lift the scan above the automatic cap by a bounded amount
        const float cap = std::max(range.maxPrintEv, printEv);
        const float raised = cap + kFilmScanLiftEv * s;
        range.hiL = lightnessOfY(yOfLightness(double(range.hiL)) * std::exp2(double(raised - range.maxPrintEv)));
        range.maxPrintEv = raised;
      }
      // v10: film_print is a change of the picture's brightness, not of the lamp: the median's display luminance times 2^(s kFilmPrintStops)
      // (s > 0 = lighter), the same number of output stops on any stock and photo. The print / scan EV is solved for it. A fixed lamp step (v9)
      // was amplified by the paper's contrast: Vision3 on 2383 moved the median of a dark photo from L* 21 to 7 / 45 where Portra (scanned)
      // moved it to 16 / 25. The target stays inside what the paper / scan reaches ([loL, hiL], unless the automatic median already lies beyond).
      const float autoPrint = printEv;
      const float lAuto = in.medianL(filmEv, autoPrint), tHi = std::max(hiL0, lAuto), tLo = std::min(range.loL, lAuto);
      const float want = lightnessOfY(yOfLightness(double(lAuto)) * std::exp2(double(s * kFilmPrintStops)));
      const float tgt = std::clamp(want, tLo, tHi);
      auto pl = [&](float e) { return in.medianL(filmEv, e); };
      FilmMatchInfo solved;
      float ev = solvePrintEv(pl, tgt, range, &solved, 0.35f, autoPrint + 0.5f * s * kFilmPrintStops);
      ev = s > 0.f ? std::max(ev, autoPrint) : std::min(ev, autoPrint);  // never against the sign of the move
      mi.printBound = solved.printBound;
      mi.printL = in.medianL(filmEv, ev);
      printEv = ev;
    }
  }
  mi.printEv = printEv;
  return {filmEv, printEv};
} catch (...) {
  return {};
}

FilmPadInfo filmPadInfo(const MeterInputs& in) try {
  FilmPadInfo pad;
  const film::FilmStock* stock = in.lib ? in.lib->find(in.film) : nullptr;
  if (!stock) return pad;
  FilmMatchInfo mi;
  MeterInputs base = in;
  base.shoot = base.print = 0.f;
  const FilmExposure autoE = solveMeter(base, &mi);
  pad.ok = true;
  pad.sharedEv = mi.sharedEv;
  pad.finalEv = autoE.filmEv;
  pad.fractionAtFinal = mi.fracFinal;
  const FilmLatitude lat = filmLatitude(*stock);
  (void)lat;
  // the solved values at both ends (film_shoot: with the usable-median guard of a slide; film_print: with the lamp cap), and whether
  // each end differs from the automatic render
  MeterInputs lo = in, hi = in;
  lo.shoot = -1.f, hi.shoot = 1.f;
  lo.print = hi.print = 0.f;
  const FilmExposure sLo = solveMeter(lo), sHi = solveMeter(hi);
  pad.shootEv[0] = sLo.filmEv, pad.shootEv[1] = autoE.filmEv, pad.shootEv[2] = sHi.filmEv;
  pad.effectiveLo[0] = std::fabs(sLo.filmEv - autoE.filmEv) > 0.02f;
  pad.effectiveHi[0] = std::fabs(sHi.filmEv - autoE.filmEv) > 0.02f;
  {  // film_latitude: an end is effective only when the rescue moves the solved film EV (on most photos the share is already above the target)
    MeterInputs l0 = in, lLo = in, lHi = in;
    l0.shoot = lLo.shoot = lHi.shoot = 0.f;
    l0.print = lLo.print = lHi.print = 0.f;
    l0.latitude = 0.f, lLo.latitude = -1.f, lHi.latitude = 1.f;
    const FilmExposure e0 = solveMeter(l0), eLo = solveMeter(lLo), eHi = solveMeter(lHi);
    pad.effectiveLo[4] = std::fabs(eLo.filmEv - e0.filmEv) > 0.02f;
    pad.effectiveHi[4] = std::fabs(eHi.filmEv - e0.filmEv) > 0.02f;
  }
  for (int k = 0; k < 3; ++k) pad.latitude[k] = k == 0 ? kFilmRangeFractionMin : (k == 1 ? kFilmRangeFraction : kFilmRangeFractionMax);
  const FilmPrintRange range = filmPrintRange(in.lib, in.film, in.paper);
  if (range.ok) {
    pad.whiteL = range.lWhite;
    pad.blackL[0] = lightnessOfY(double(kFilmMatteBlackY));
    pad.blackL[1] = range.lBlack;
    pad.blackL[2] = lightnessOfY(double(0.00077));
    pad.printEv[1] = autoE.printEv;
    if (in.medianL) {
      MeterInputs pl = in, ph = in;
      pl.shoot = ph.shoot = 0.f;
      pl.print = -1.f, ph.print = 1.f;
      const FilmExposure eLo = solveMeter(pl), eHi = solveMeter(ph);
      pad.printEv[0] = eLo.printEv, pad.printEv[2] = eHi.printEv;
      pad.printL[0] = in.medianL(autoE.filmEv, eLo.printEv);
      pad.printL[1] = in.medianL(autoE.filmEv, autoE.printEv);
      pad.printL[2] = in.medianL(autoE.filmEv, eHi.printEv);
      pad.effectiveLo[1] = std::fabs(pad.printL[0] - pad.printL[1]) > 0.5f;
      pad.effectiveHi[1] = std::fabs(pad.printL[2] - pad.printL[1]) > 0.5f;
    }
  }
  const bool mapped = filmPaperMappingEnabled();
  pad.effectiveLo[2] = pad.effectiveHi[2] = mapped;  // film_black needs the paper mapping
  // film_wb: the assumed scene illuminant against the stock's reference illuminant; the axis does nothing when they coincide
  {
    double rx = 0, ry = 0;
    const bool haveRef = stock && filmReferenceXy(*stock, &rx, &ry);
    if (haveRef) pad.referenceCct = float(xyToCct(rx, ry));
    if (in.sceneX > 0 && in.sceneY > 0) pad.sceneCct = float(xyToCct(in.sceneX, in.sceneY));
    pad.effectiveHi[3] = pad.effectiveLo[3] = haveRef && in.sceneX > 0 && std::hypot(in.sceneX - rx, in.sceneY - ry) > 0.004;  // both ends move the light
  }
  return pad;
} catch (...) {
  return {};
}

FilmPadInfo filmPadFor(const EditParams& p, const CameraProfile& camera, const Lut3D* lut, const SourceImage& proxy) try {
  const FilmMatchOptions opt = FilmMatchOptions::fromEnv();
  if (p.filmStock.empty() || opt.mode != FilmMatchMode::Meter || proxy.linear.width <= 0) return {};
  std::shared_ptr<const film::FilmLibrary> lib = film::defaultLibrary();
  if (!lib) return {};
  EditParams ref = p;
  ref.filmStock.clear();
  ref.filmKeyEv = ref.filmPrintEv = 0.f;
  ref.clarity = ref.texture = ref.dehaze = ref.grain = 0.f;
  ref.sharpen = ref.nrLuma = 0.f;
  float gain[3], keyL0, keyT;
  FitProxy fit;
  {
    engine::point::Params r = engine::point::resolve(ref, camera, lut);
    engine::point::setToneProxy(r, &proxy);
    engine::point::sceneGain(r, proxy, gain);
    keyT = opt.v7 ? medianLightness(renderMatchProxy(ref, camera, lut, proxy)) : std::nanf("");
    fit = fitProxyFor(r, p, proxy, gain, filmTargetKey(keyT));
    EditParams ref0 = ref;
    ref0.exposure = 0.f;
    keyL0 = medianLightness(renderMatchProxy(ref0, camera, lut, proxy));
  }
  float g0[3];
  for (int c = 0; c < 3; ++c) g0[c] = gain[c] / std::exp2(p.exposure);
  std::string paper = p.filmPaper;
  if (paper.empty() || (paper != "none" && !(lib->find(paper) && lib->find(paper)->isPrintMedium())))
    paper = film::defaultPaperFor(*lib, p.filmStock);
  auto fp = std::make_shared<EditParams>(p);
  fp->filmStrength = 100.f;
  fp->filmExposure = 0.f;
  fp->vignette = 0.f;
  fp->filmTargetL = filmTargetKey(keyT);
  MeterInputs in;
  in.lib = lib;
  in.film = p.filmStock;
  in.paper = paper;
  in.st0 = fit.stats(proxy, g0);
  in.stFull = fit.stats(proxy, gain);
  in.keyL0 = keyL0;
  in.targetL = keyT;
  in.shoot = p.filmShoot;
  in.print = p.filmPrint;
  in.latitude = p.filmLatitude;
  {
    EditParams wb1 = p;
    wb1.filmWb = 1.f;
    double sd;
    filmInputAdaptation(wb1, &in.sceneX, &in.sceneY, &sd);
  }
  in.negativeBiasEv = opt.negativeBiasEv;
  in.medianL = [fp, &camera, lut, &proxy](float fev, float pev) {
    fp->filmKeyEv = fev;
    fp->filmPrintEv = pev;
    return medianLightness(renderMatchProxy(*fp, camera, lut, proxy));
  };
  return filmPadInfo(in);
} catch (...) {
  return {};
}

FilmExposure matchFilmExposure(const EditParams& p, const CameraProfile& camera, const Lut3D* lut, const SourceImage& proxy,
                               FilmMatchInfo* info, const FilmMatchOptions* optIn) try {
  if (info) *info = FilmMatchInfo{};
  if (p.filmStock.empty() || proxy.linear.width <= 0 || proxy.linear.height <= 0) return {};

  // the target: the normal develop render of this edit (film off), tonal analysis taken on this same proxy
  EditParams ref = p;
  ref.filmStock.clear();
  ref.filmKeyEv = 0.f;
  ref.filmPrintEv = 0.f;
  ref.clarity = ref.texture = ref.dehaze = ref.grain = 0.f;
  ref.sharpen = ref.nrLuma = 0.f;
  float target;
  float gain[3];
  FitProxy fit;
  const FilmMatchOptions opt = optIn ? *optIn : FilmMatchOptions::fromEnv();
  float tKey;  // v9: the target the scene range fit places its headroom with (v5 has none: the automatic placement)
  {
    engine::point::Params r = engine::point::resolve(ref, camera, lut);
    engine::point::setToneProxy(r, &proxy);
    target = medianLightness(renderMatchProxy(ref, camera, lut, proxy));
    tKey = opt.v7 ? filmTargetKey(target) : std::nanf("");
    engine::point::sceneGain(r, proxy, gain);
    fit = fitProxyFor(r, p, proxy, gain, tKey);
  }

  // the film alone (strength 100), spatial stages off
  EditParams fp = p;
  fp.filmStrength = 100.f;
  fp.filmExposure = 0.f;
  fp.vignette = 0.f;
  fp.filmKeyEv = 0.f;
  fp.filmPrintEv = 0.f;
  fp.filmTargetL = tKey;
  auto render = [&](const EditParams& e) {
    return medianLightness(renderMatchProxy(e, camera, lut, proxy));
  };

  FilmMatchInfo local;
  FilmMatchInfo& mi = info ? *info : local;
  const SceneStats st = fit.stats(proxy, gain);
  std::shared_ptr<const film::FilmLibrary> lib = film::defaultLibrary();
  const film::FilmStock* stock = lib ? lib->find(p.filmStock) : nullptr;

  if (opt.mode == FilmMatchMode::Pull || opt.mode == FilmMatchMode::Full) {  // v2 / v3: one EV on the film, the digital median as target
    auto evalAt = [&](float ev) {
      fp.filmKeyEv = ev;
      return render(fp);
    };
    const float evMatch = solveFilmKeyEv(evalAt, target, &mi);
    return {resolveFilmKeyEv(stock, st, evMatch, opt, &mi), 0.f, tKey};
  }

  std::string paper = p.filmPaper;
  if (lib && (paper.empty() || (paper != "none" && !(lib->find(paper) && lib->find(paper)->isPrintMedium()))))
    paper = film::defaultPaperFor(*lib, p.filmStock);

  if (opt.mode == FilmMatchMode::Window) {  // v4: A (latitude window) and B (print solved to the key) per image and stock
    const float filmEv = chooseFilmEv(stock, st, opt, &mi);
    mi.targetL = target;
    const FilmPrintRange range = filmPrintRange(lib, p.filmStock, paper);
    fp.filmKeyEv = filmEv;
    mi.filmL0 = render(fp);
    auto printL = [&](float ev) {
      fp.filmPrintEv = ev;
      return render(fp);
    };
    const float printEv = solvePrintEv(printL, target, range, &mi);
    mi.filmL = mi.printL;
    mi.ev = filmEv;
    return {filmEv, printEv, tKey};
  }

  // v5: metering (stock independent) -> film exposure; print = per stock + paper constant (film_match.h, solveMeter)
  EditParams ref0 = ref;
  ref0.exposure = 0.f;
  float keyL0;
  {
    keyL0 = medianLightness(renderMatchProxy(ref0, camera, lut, proxy));
  }
  float g0[3];
  const float expGain = std::exp2(p.exposure);
  for (int c = 0; c < 3; ++c) g0[c] = gain[c] / expGain;  // the scene as the camera recorded it, before the develop exposure
  MeterInputs mi_in;
  mi_in.lib = lib;
  mi_in.film = p.filmStock;
  mi_in.paper = paper;
  mi_in.st0 = fit.stats(proxy, g0);
  mi_in.stFull = st;
  mi_in.keyL0 = keyL0;
  if (opt.v7) mi_in.targetL = target;  // v7: the print / scan is solved to the develop render's key at the user's exposure
  mi_in.shoot = p.filmShoot;
  mi_in.print = p.filmPrint;
  mi_in.latitude = p.filmLatitude;
  mi_in.negativeBiasEv = opt.negativeBiasEv;
  mi_in.medianL = [&](float fev, float pev) {
    fp.filmKeyEv = fev;
    fp.filmPrintEv = pev;
    return render(fp);
  };
  FilmExposure fe = solveMeter(mi_in, &mi);
  fe.targetL = tKey;
  mi.targetL = target;
  fp.filmKeyEv = fe.filmEv;
  fp.filmPrintEv = fe.printEv;
  mi.printL = mi.filmL = render(fp);
  return fe;
} catch (...) {
  return {};
}

}  // namespace dapple
