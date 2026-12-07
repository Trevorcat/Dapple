// v8: the scene range fit in front of the film (point::filmFitBind, docs/engine/pipeline-architecture.md section 18, v8).
//   * a scene with a mid-grey subject and a +6 EV bright region, rendered with kodak_portra_400 and the automatic film match: the film's
//     median L* stays within 3 of the standard render's and the bright region does not land more than 8 L* above its standard render
//     (without the fit the film's paper white took everything a few stops above the key);
//   * a scene whose range the film shows well is byte-identical with the fit on and off (DAPPLE_FILM_RANGE_FIT=0).
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <string>
#include <vector>

#include "dapple/camera.h"
#include "dapple/film.h"
#include "dapple/film_match.h"
#include "src/film/film_match_render.h"
#include "engine/nodes/film/film_node_internal.h"
#include "engine/nodes/film/film_nodes.h"
#include "src/film/film_kernels.h"
#include "src/adjustments/tone/hdr_field.h"

using namespace dapple;

static int g_fail = 0;
#define CHECK(c, ...)                                  \
  do {                                                 \
    if (!(c)) {                                        \
      ++g_fail;                                        \
      std::printf("FAIL %s:%d: ", __FILE__, __LINE__); \
      std::printf(__VA_ARGS__);                        \
      std::printf("\n");                               \
    }                                                  \
  } while (0)

static void setFit(bool on) {
#ifdef _WIN32
  _putenv_s("DAPPLE_FILM_RANGE_FIT", on ? "1" : "0");
#else
  setenv("DAPPLE_FILM_RANGE_FIT", on ? "1" : "0", 1);
#endif
}

// A scene-referred picture: a mid-grey subject (left 4/5), a dark band (bottom) and a +6 EV bright region (right 1/5, top 3/5), a little texture.
static SourceImage highRangeScene(int w, int h) {
  SourceImage s;
  s.sceneReferred = true;
  s.linear = ImageF(w, h);
  const float mid = 0.18f;  // the subject: mid-grey
  for (int y = 0; y < h; ++y)
    for (int x = 0; x < w; ++x) {
      float* p = s.linear.row(y) + 3 * x;
      const float tex = 1.f + 0.06f * std::sin(0.9f * float(x)) * std::sin(0.7f * float(y));
      float v = mid * tex;
      if (x >= 4 * w / 5 && y < 3 * h / 5) v = mid * 64.f * tex;  // +6 EV
      else if (x >= 3 * w / 5 && x < 4 * w / 5 && y < 3 * h / 5) v = mid * 2.83f * tex;  // +1.5 EV
      else if (y >= 5 * h / 6) v = mid * 0.12f * tex;             // shadows
      p[0] = v * 1.05f, p[1] = v, p[2] = v * 0.92f;
    }
  return s;
}

// A scene of about 2 EV: inside what the film shows.
static SourceImage lowRangeScene(int w, int h) {
  SourceImage s;
  s.sceneReferred = true;
  s.linear = ImageF(w, h);
  for (int y = 0; y < h; ++y)
    for (int x = 0; x < w; ++x) {
      float* p = s.linear.row(y) + 3 * x;
      const float v = 0.04f * std::exp2(2.f * float(x) / float(w)) * (1.f + 0.05f * std::sin(0.8f * float(y)));
      p[0] = v * 1.05f, p[1] = v, p[2] = v * 0.92f;
    }
  return s;
}

static ImageF crop(const ImageF& im, int x0, int y0, int x1, int y1) {
  ImageF c(x1 - x0, y1 - y0);
  for (int y = y0; y < y1; ++y)
    for (int x = x0; x < x1; ++x)
      for (int k = 0; k < 3; ++k) c.row(y - y0)[3 * (x - x0) + k] = im.row(y)[3 * x + k];
  return c;
}

int main() {
  std::string err;
  const char* envData = std::getenv("DAPPLE_FILM_DATA");
  const std::filesystem::path pack = (envData ? std::filesystem::path(envData) : std::filesystem::path(DAPPLE_SOURCE_DIR) / "core" / "data" / "film") / "dapple.dfp";
  if (!film::setLibraryPath(pack, &err)) return std::printf("SKIP: no film pack (%s)\n", err.c_str()), 77;
  const CameraRegistry cams = CameraRegistry::withBuiltins();
  const CameraProfile& cam = cams.resolve("", "");

  {  // 1. the +6 EV region
    const int W = 200, H = 120;
    const SourceImage src = highRangeScene(W, H);
    EditParams std0;  // the standard render
    EditParams pf;
    pf.filmStock = "kodak_portra_400";
    setFit(true);
    FilmMatchOptions opt;
    const FilmExposure fe = matchFilmExposure(pf, cam, nullptr, src, nullptr, &opt);
    pf.filmKeyEv = fe.filmEv, pf.filmPrintEv = fe.printEv, pf.filmTargetL = fe.targetL;
    const ImageF a = renderMatchProxy(std0, cam, nullptr, src);
    const ImageF b = renderMatchProxy(pf, cam, nullptr, src);
    const float medA = medianLightness(a), medB = medianLightness(b);
    const float brA = medianLightness(crop(a, 4 * W / 5 + 4, 4, W - 4, 3 * H / 5 - 4)), brB = medianLightness(crop(b, 4 * W / 5 + 4, 4, W - 4, 3 * H / 5 - 4));
    const float mdA = medianLightness(crop(a, 3 * W / 5 + 4, 4, 4 * W / 5 - 4, 3 * H / 5 - 4)), mdB = medianLightness(crop(b, 3 * W / 5 + 4, 4, 4 * W / 5 - 4, 3 * H / 5 - 4));
    const float subA = medianLightness(crop(a, 8, 4, 3 * W / 5 - 4, 5 * H / 6 - 4)), subB = medianLightness(crop(b, 8, 4, 3 * W / 5 - 4, 5 * H / 6 - 4));
    std::printf("  +6 EV scene: median L* standard %.1f film %.1f | subject %.1f / %.1f | +1.5 EV %.1f / %.1f (lift %+.1f) | +6 EV %.1f / %.1f (lift %+.1f)\n", medA, medB, subA, subB,
                mdA, mdB, mdB - mdA, brA, brB, brB - brA);
    CHECK(std::fabs(medB - medA) <= 3.f, "film median L* %.1f vs standard %.1f", medB, medA);
    CHECK(brB - brA <= 8.f, "+6 EV region lifted by %.1f L* over the standard render", brB - brA);
    CHECK(mdB - mdA <= 8.f, "+1.5 EV region lifted by %.1f L* over the standard render", mdB - mdA);
    setFit(false);
    const ImageF c = renderMatchProxy(pf, cam, nullptr, src);
    const float mdC = medianLightness(crop(c, 3 * W / 5 + 4, 4, 4 * W / 5 - 4, 3 * H / 5 - 4));
    std::printf("  (fit off, same exposure: +1.5 EV region %.1f)\n", mdC);
    CHECK(mdC >= mdB - 0.05f, "the fit brightened a region (%.1f vs %.1f without it)", mdB, mdC);
    setFit(true);
    engine::point::Params r = engine::point::resolve(pf, cam, nullptr);
    engine::point::Hdr fit;
    engine::point::filmFitBind(r, pf, src, fit);
    CHECK(fit.active(), "the fit is not active on a +6 EV scene (range %.2f EV, shown %.2f EV)", fit.range, fit.shown);
    std::printf("  scene range %.2f EV, the film shows %.2f EV, lift %.2f / pull %.2f EV\n", fit.range, fit.shown, fit.ls, fit.hp);
  }
  {  // 2. a scene inside the range the film shows: untouched
    const int W = 160, H = 100;
    const SourceImage src = lowRangeScene(W, H);
    EditParams pf;
    pf.filmStock = "kodak_portra_400";
    pf.filmKeyEv = 0.3f, pf.filmPrintEv = 0.2f;
    setFit(true);
    const ImageF on = renderMatchProxy(pf, cam, nullptr, src);
    setFit(false);
    const ImageF off = renderMatchProxy(pf, cam, nullptr, src);
    const bool same = on.width == off.width && on.height == off.height && on.data == off.data;
    CHECK(same, "a low-range scene differs with the fit on and off");
    {
      engine::point::Params r = engine::point::resolve(pf, cam, nullptr);
      engine::point::Hdr fit;
      engine::point::filmFitBind(r, pf, src, fit);
      CHECK(!fit.active(), "the fit is active on a 2 EV scene");
    }
    setFit(true);
    FilmMatchOptions opt;
    const FilmExposure e1 = matchFilmExposure(pf, cam, nullptr, src, nullptr, &opt);
    setFit(false);
    const FilmExposure e0 = matchFilmExposure(pf, cam, nullptr, src, nullptr, &opt);
    CHECK(e1.filmEv == e0.filmEv && e1.printEv == e0.printEv, "the film match of a low-range scene changed (%.3f/%.3f vs %.3f/%.3f)", e1.filmEv, e1.printEv, e0.filmEv,
          e0.printEv);
  }
  {  // 3. hdr::applyRow (the vectorised row form) against hdr::apply: per-channel relative difference <= 2e-3
    const int W = 128, H = 96;
    std::vector<float> lum(std::size_t(W) * H);
    unsigned s = 12345u;
    auto rnd = [&s]() {
      s = s * 1664525u + 1013904223u;
      return float(s >> 8) / float(1u << 24);
    };
    for (int y = 0; y < H; ++y)
      for (int x = 0; x < W; ++x)
        lum[std::size_t(y) * W + x] = std::exp2(-3.f + 4.f * std::sin(0.07f * float(x)) * std::cos(0.09f * float(y)) + 2.f * (rnd() - 0.5f) - 2.f * float(x > W / 2));
    const auto field = hdr::buildField(lum, W, H);
    CHECK(field != nullptr, "no field");
    if (field) {
      struct Case {
        float ev, ls, hp, yn = 0.002f, yclip = 1.f;
      };
      const Case cases[] = {{0.f, 0.f, 0.6f}, {1.2f, 0.7f, 0.f}, {-0.8f, 0.5f, 0.9f}, {0.3f, 1.1f, 1.4f}, {0.f, 0.f, 0.f}, {0.6f, 0.9f, 0.7f, 0.01f, 2.5f}, {-1.f, 0.4f, 0.3f, 0.0004f, 0.6f}};
      const int N = 4096;
      const float gain[3] = {1.9f, 1.f, 1.4f};
      for (const Case& cs : cases) {
        HdrParams p;
        p.ev = cs.ev, p.key = field->key0 + cs.ev, p.lo = field->lo0 + cs.ev, p.hi = field->hi0 + cs.ev, p.ls = cs.ls, p.hp = cs.hp;
        p.yn = cs.yn, p.yclip = cs.yclip;
        const hdr::HdrRowConsts k = hdr::HdrRowConsts::make(*field, p);
        std::vector<float> u(N), v(N), in(std::size_t(N) * 3);
        for (int i = 0; i < N; ++i) {
          u[i] = rnd(), v[i] = rnd();
          const float Y = std::exp2(std::log2(1e-5f) + rnd() * (std::log2(30.f) - std::log2(1e-5f)));
          for (int c = 0; c < 3; ++c) in[std::size_t(i) * 3 + c] = Y * std::exp2(2.f * (rnd() - 0.5f) * (i % 3 == 0 ? 3.f : 1.f));
        }
        std::vector<float> a = in;
        hdr::applyRow(*field, k, u.data(), v.data(), gain, a.data(), N);
        double worst = 0;
        for (int i = 0; i < N; ++i) {
          float r[3];
          for (int c = 0; c < 3; ++c) r[c] = std::max(0.f, in[std::size_t(i) * 3 + c] * gain[c]);
          bool skip;
          {
            const float Yq = hdr::kLumR * r[0] + hdr::kLumG * r[1] + hdr::kLumB * r[2];
            const float bq = hdr::sliceBase(*field, u[i], v[i], std::log2(std::max(Yq * std::exp2(-p.ev), hdr::kFloor))) + p.ev;
            skip = std::fabs(bq - p.hi) < 5e-3f || std::fabs(bq - p.lo) < 5e-3f;  // the detail slope jumps at lo and hi: a pixel on the edge goes either way
          }
          hdr::apply(*field, p, u[i], v[i], r);
          if (!skip) for (int c = 0; c < 3; ++c) {
            const double want = double(r[c]) / double(gain[c]), got = a[std::size_t(i) * 3 + c];
            worst = std::max(worst, std::fabs(got - want) / (std::fabs(want) + 1e-9));
          }
        }
        CHECK(worst <= 2e-3, "applyRow vs apply (ev %.1f ls %.1f hp %.1f): worst relative difference %.2e", cs.ev, cs.ls, cs.hp, worst);
        std::printf("applyRow ev %.1f ls %.1f hp %.1f: worst %.2e\n", cs.ev, cs.ls, cs.hp, worst);
        {  // one v per row (the profile path, blocks of 256 sharing a RowScratch) and no gain (bit-exact where the fit does nothing)
          double worst2 = 0;
          int exactBad = 0, exactN = 0;
          std::vector<float> b = in;
          hdr::RowScratch scr;
          const float vrow = 0.37f;
          std::vector<float> vc(N, vrow);
          for (int i0 = 0; i0 < N; i0 += 256) hdr::applyRow(*field, k, u.data() + i0, vc.data() + i0, nullptr, b.data() + 3 * std::size_t(i0), 256, &scr);
          for (int i = 0; i < N; ++i) {
            float r[3] = {in[std::size_t(i) * 3], in[std::size_t(i) * 3 + 1], in[std::size_t(i) * 3 + 2]};
            const float Y = hdr::kLumR * r[0] + hdr::kLumG * r[1] + hdr::kLumB * r[2];
            const float lc0 = std::log2(std::max(Y * std::exp2(-p.ev), hdr::kFloor));
            const float bb = hdr::sliceBase(*field, u[i], vrow, lc0) + p.ev;
            hdr::apply(*field, p, u[i], vrow, r);
            if (std::fabs(bb - p.lo) > 5e-3f && std::fabs(bb - p.hi) > 5e-3f)  // the detail slope jumps at lo and hi: a pixel on the edge goes either way
              for (int c = 0; c < 3; ++c) {
                const double e = std::fabs(double(b[std::size_t(i) * 3 + c]) - r[c]) / (std::fabs(double(r[c])) + 1e-9);
                worst2 = std::max(worst2, e);
              }
            if (bb < std::min(p.lo, std::log2(p.yn)) - 0.2f && hdr::gainEv(p, lc0 + p.ev, bb) == 0.f) {
              ++exactN;
              for (int c = 0; c < 3; ++c) exactBad += b[std::size_t(i) * 3 + c] != in[std::size_t(i) * 3 + c];
            }
          }
          CHECK(worst2 <= 2e-3, "applyRow (one v per row) vs apply (ev %.1f ls %.1f hp %.1f): worst relative difference %.2e", cs.ev, cs.ls, cs.hp, worst2);
          CHECK(exactBad == 0, "applyRow: %d channels of untouched pixels (g == 1) differ from the input (of %d pixels)", exactBad, exactN);
          std::printf("applyRow one-v: worst %.2e, untouched pixels bit-exact: %d\n", worst2, exactN);
        }
        if (cs.hp > 0.5f && cs.ls > 0.f) {  // speed (informational): one thread, rows of a 4096-wide image
          std::vector<float> a2(std::size_t(N) * 3);
          const auto t0 = std::chrono::steady_clock::now();
          const int reps = 400;
          for (int r = 0; r < reps; ++r) {
            a2 = in;
            hdr::applyRow(*field, k, u.data(), v.data(), gain, a2.data(), N);
          }
          const double ns = std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - t0).count() / (double(reps) * N);
          std::printf("applyRow: %.1f ns/pixel (one thread)\n", ns);
          std::vector<float> vc(N, 0.37f);  // a row of the no-geometry case: one v, blocks of 256 sharing a scratch
          const auto t1 = std::chrono::steady_clock::now();
          for (int r = 0; r < reps; ++r) {
            a2 = in;
            hdr::RowScratch scr;
            for (int i0 = 0; i0 < N; i0 += 256) hdr::applyRow(*field, k, u.data() + i0, vc.data() + i0, gain, a2.data() + 3 * std::size_t(i0), 256, &scr);
          }
          const double ns2 = std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - t1).count() / (double(reps) * N);
          std::printf("applyRow (one v per row): %.1f ns/pixel (one thread)\n", ns2);
        }
      }
    }
  }
  {  // 4. the film-fused fit (dapple/film_fit.h): the table form against its scalar twins, and the kernels against the formula
    namespace ef = engine::filmnode;
    namespace fd = film::detail;
    {  // 4a. fitTermsRow against fitTermsRef (same table, scalar) and fitTermsExact (gainEv, no table); untouched pixels are exactly (0, 0)
      const int W = 128, H = 96;
      std::vector<float> lum(std::size_t(W) * H);
      unsigned s = 777u;
      auto rnd = [&s]() {
        s = s * 1664525u + 1013904223u;
        return float(s >> 8) / float(1u << 24);
      };
      for (int y = 0; y < H; ++y)
        for (int x = 0; x < W; ++x)
          lum[std::size_t(y) * W + x] = std::exp2(-3.f + 4.f * std::sin(0.07f * float(x)) * std::cos(0.09f * float(y)) + 2.f * (rnd() - 0.5f) - 2.f * float(x > W / 2));
      const auto field = hdr::buildField(lum, W, H);
      CHECK(field != nullptr, "no field (fused fit)");
      if (field) {
        struct Case {
          float ev, ls, hp, yn = 0.002f, yclip = 1.f;
        };
        const Case cases[] = {{0.f, 0.f, 0.6f}, {1.2f, 0.7f, 0.f}, {-0.8f, 0.5f, 0.9f}, {0.3f, 1.1f, 1.4f}, {0.f, 0.f, 0.f}, {0.6f, 0.9f, 0.7f, 0.01f, 2.5f}, {-1.f, 0.4f, 0.3f, 0.0004f, 0.6f}};
        const int N = 4096;
        const float gain[3] = {1.9f, 1.f, 1.4f};
        for (const Case& cs : cases) {
          HdrParams p;
          p.ev = cs.ev, p.key = field->key0 + cs.ev, p.lo = field->lo0 + cs.ev, p.hi = field->hi0 + cs.ev, p.ls = cs.ls, p.hp = cs.hp;
          p.yn = cs.yn, p.yclip = cs.yclip;
          const hdr::HdrRowConsts kf = hdr::HdrRowConsts::make(*field, p, true);
          std::vector<float> u(N), v(N), in(std::size_t(N) * 3), dl(N), ds(N), dl2(N), ds2(N);
          for (int i = 0; i < N; ++i) {
            u[i] = rnd(), v[i] = rnd();
            const float Y = std::exp2(std::log2(1e-5f) + rnd() * (std::log2(30.f) - std::log2(1e-5f)));
            for (int c = 0; c < 3; ++c) in[std::size_t(i) * 3 + c] = Y * std::exp2(2.f * (rnd() - 0.5f) * (i % 3 == 0 ? 3.f : 1.f));
          }
          hdr::fitTermsRow(*field, kf, u.data(), v.data(), in.data(), gain, dl.data(), ds.data(), N);
          // one v per row, blocks of 256 sharing a scratch
          std::vector<float> vc(N, 0.37f), dlr(N), dsr(N);
          hdr::RowScratch scr;
          for (int i0 = 0; i0 < N; i0 += 256)
            hdr::fitTermsRow(*field, kf, u.data() + i0, vc.data() + i0, in.data() + 3 * std::size_t(i0), gain, dlr.data() + i0, dsr.data() + i0, 256, &scr);
          double wRef = 0, wEx = 0, wExS = 0, wRef1 = 0;
          int exactN = 0, exactBad = 0;
          for (int i = 0; i < N; ++i) {
            const float* r = &in[std::size_t(i) * 3];
            const float Yq = hdr::kLumR * std::max(0.f, r[0] * gain[0]) + hdr::kLumG * std::max(0.f, r[1] * gain[1]) + hdr::kLumB * std::max(0.f, r[2] * gain[2]);
            const float bq = hdr::sliceBase(*field, u[i], v[i], std::log2(std::max(Yq * std::exp2(-p.ev), hdr::kFloor))) + p.ev;
            const bool skip = std::fabs(bq - p.hi) < 5e-3f || std::fabs(bq - p.lo) < 5e-3f;  // the detail slope jumps at lo and hi
            float rl, rs, el, es;
            hdr::fitTermsRef(*field, kf, u[i], v[i], r, gain, &rl, &rs);
            hdr::fitTermsExact(*field, p, u[i], v[i], r, gain, &el, &es);
            if (!skip) {
              wRef = std::max(wRef, double(std::max(std::fabs(dl[i] - rl), std::fabs(ds[i] - rs))));
              wEx = std::max(wEx, double(std::fabs(dl[i] - el))), wExS = std::max(wExS, double(std::fabs(ds[i] - es)));
            }
            float rl1, rs1;
            hdr::fitTermsRef(*field, kf, u[i], 0.37f, r, gain, &rl1, &rs1);
            if (!skip) wRef1 = std::max(wRef1, double(std::max(std::fabs(dlr[i] - rl1), std::fabs(dsr[i] - rs1))));
            if (el == 0.f && es == 0.f && !skip && bq < std::min(p.lo, std::log2(p.yn)) - 0.2f) {  // well inside the region the fit leaves alone (a pixel next to a touched cell interpolates a little)
              ++exactN;
              exactBad += (dl[i] != 0.f || ds[i] != 0.f);
            }
          }
          CHECK(wRef <= 2e-4, "fitTermsRow vs its scalar reference (ev %.1f ls %.1f hp %.1f): worst %.2e", cs.ev, cs.ls, cs.hp, wRef);
          CHECK(wRef1 <= 2e-4, "fitTermsRow (one v per row) vs its scalar reference (ev %.1f ls %.1f hp %.1f): worst %.2e", cs.ev, cs.ls, cs.hp, wRef1);
          CHECK(wEx <= 6e-3 && wExS <= 6e-3, "fitTermsRow vs the exact gain (ev %.1f ls %.1f hp %.1f): worst dl %.2e ds %.2e", cs.ev, cs.ls, cs.hp, wEx, wExS);
          CHECK(exactBad == 0, "fitTermsRow: %d of %d untouched pixels do not give exactly (0, 0)", exactBad, exactN);
          std::printf("fitTermsRow ev %.1f ls %.1f hp %.1f: vs scalar %.2e (one v %.2e), vs exact %.2e, untouched %d\n", cs.ev, cs.ls, cs.hp, wRef, wRef1, wEx, exactN);
          if (cs.hp > 0.5f && cs.ls > 0.f) {  // speed (informational)
            const int reps = 400;
            const auto t1 = std::chrono::steady_clock::now();
            for (int r = 0; r < reps; ++r) {
              hdr::RowScratch sc2;
              for (int i0 = 0; i0 < N; i0 += 256) hdr::fitTermsRow(*field, kf, u.data() + i0, vc.data() + i0, in.data() + 3 * std::size_t(i0), gain, dl2.data() + i0, ds2.data() + i0, 256, &sc2);
            }
            std::printf("fitTermsRow (one v per row): %.1f ns/pixel (one thread)\n", std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - t1).count() / (double(reps) * N));
          }
        }
      }
    }
    {  // 4b. the kernels: exposure() / block() with a fit hook against the formula x' = x + ds (x - w.x - kc) + dl; (0, 0) bit-exact; neutral stays neutral
      const auto lib = film::defaultLibrary();
      CHECK(lib != nullptr, "no film library");
      const int N = 1536;
      ef::FilmFrameArgs a;
      a.lib = lib.get();
      a.stock = "kodak_portra_400";
      a.paper = "none";
      a.gain[0] = 1.3f, a.gain[1] = 1.f, a.gain[2] = 0.8f;
      a.w = N, a.h = 1, a.quality = 0;
      ef::FilmResolved r;
      ef::FilmTablesHandle tb;
      if (lib && ef::filmFrameResolved(a, r) && ef::tablesFor(r, tb)) {
        unsigned s = 99u;
        auto rnd = [&s]() {
          s = s * 1664525u + 1013904223u;
          return float(s >> 8) / float(1u << 24);
        };
        struct Terms {
          std::vector<float> dl, ds;
        } terms;
        terms.dl.resize(N), terms.ds.resize(N);
        std::vector<float> in(std::size_t(N) * 3);
        for (int i = 0; i < N; ++i) {
          const float Y = std::exp2(-9.f + 11.f * rnd());
          for (int c = 0; c < 3; ++c) in[std::size_t(i) * 3 + c] = Y * std::exp2(2.f * (rnd() - 0.5f) * (i % 4 == 0 ? 2.5f : 0.8f));
          const bool none = i % 5 == 0;  // pixels the fit does not touch
          terms.dl[i] = none ? 0.f : 0.5f * (rnd() - 0.5f);
          terms.ds[i] = none ? 0.f : -0.6f * rnd();
        }
        const dapple::film::FitHook hook{&terms, [](const void* ctx, std::size_t p0, const float*, int n, float* dl, float* ds) {
                                           const Terms& t = *static_cast<const Terms*>(ctx);
                                           for (int i = 0; i < n; ++i) dl[i] = t.dl[p0 + std::size_t(i)], ds[i] = t.ds[p0 + std::size_t(i)];
                                         }};
        float mi0[12], mi1[12];
        fd::FitView fv;
        const fd::KView vNo = ef::viewOf(tb.raw.get(), tb.curves.get(), tb.print.get(), r.gain, mi0);
        const fd::KView vFit = ef::viewOf(tb.raw.get(), tb.curves.get(), tb.print.get(), r.gain, mi1, false, &hook, &fv);
        CHECK(vFit.fit != nullptr, "no fit view");
        CHECK(std::fabs(fv.w[0] + fv.w[1] + fv.w[2] - 1.f) < 1e-5f, "neutral weights sum %.6f", fv.w[0] + fv.w[1] + fv.w[2]);
        std::printf("fit neutral: w %.3f %.3f %.3f  kc %.3f %.3f %.3f\n", fv.w[0], fv.w[1], fv.w[2], fv.kc[0], fv.kc[1], fv.kc[2]);
        std::vector<const fd::KernelSet*> sets{&fd::selectKernels()};
        if (sets[0] != &fd::kBase) sets.push_back(&fd::kBase);
        for (const fd::KernelSet* ks : sets) {
          std::vector<float> e0(std::size_t(N) * 3), e1(std::size_t(N) * 3), o0(std::size_t(N) * 3), o1(std::size_t(N) * 3);
          ks->exposure(vNo, in.data(), e0.data(), N, 1.f, 0);
          ks->exposure(vFit, in.data(), e1.data(), N, 1.f, 0);
          double worst = 0;
          int bad = 0, touched = 0;
          for (int i = 0; i < N; ++i) {
            if (terms.dl[i] == 0.f && terms.ds[i] == 0.f) {
              for (int c = 0; c < 3; ++c) bad += e1[std::size_t(i) * 3 + c] != e0[std::size_t(i) * 3 + c];
              continue;
            }
            ++touched;
            double x[3], mx = 0;
            for (int c = 0; c < 3; ++c) x[c] = std::log10(std::max(double(e0[std::size_t(i) * 3 + c]), 0.0) + 1e-10), mx += double(fv.w[c]) * x[c];
            for (int c = 0; c < 3; ++c) {
              const double xp = x[c] + double(terms.ds[i]) * (x[c] - mx - double(fv.kc[c])) + double(terms.dl[i]);
              const double want = std::pow(10.0, xp) - 1e-10, got = e1[std::size_t(i) * 3 + c];
              if (want > 1e-7) worst = std::max(worst, std::fabs(got - want) / want);
            }
          }
          CHECK(bad == 0, "%s: exposure with a fit changed %d channels of untouched pixels", ks->name, bad);
          CHECK(worst <= 1e-3, "%s: exposure with a fit vs the formula: worst relative difference %.2e", ks->name, worst);
          std::printf("kernels %s: exposure+fit vs formula worst %.2e (%d touched pixels), untouched bit-exact\n", ks->name, worst, touched);
          // block: the fit on the log exposure; untouched pixels equal the fit-off output bit for bit; a pure gain (ds = 0) equals the scaled input
          ks->block(vNo, in.data(), o0.data(), N, 1.f, 0);
          ks->block(vFit, in.data(), o1.data(), N, 1.f, 0);
          int bad2 = 0;
          for (int i = 0; i < N; ++i)
            if (terms.dl[i] == 0.f && terms.ds[i] == 0.f)
              for (int c = 0; c < 3; ++c) bad2 += o1[std::size_t(i) * 3 + c] != o0[std::size_t(i) * 3 + c];
          CHECK(bad2 == 0, "%s: block with a fit changed %d channels of untouched pixels", ks->name, bad2);
          Terms gt;
          gt.dl.resize(N), gt.ds.assign(N, 0.f);
          std::vector<float> scaled = in;
          for (int i = 0; i < N; ++i) {
            gt.dl[i] = 0.4f * (rnd() - 0.5f);
            const float g = std::pow(10.f, gt.dl[i]);
            for (int c = 0; c < 3; ++c) scaled[std::size_t(i) * 3 + c] *= g;
          }
          const dapple::film::FitHook hg{&gt, hook.terms};
          fd::FitView fvg;
          float mi2[12];
          const fd::KView vG = ef::viewOf(tb.raw.get(), tb.curves.get(), tb.print.get(), r.gain, mi2, false, &hg, &fvg);
          std::vector<float> o2(std::size_t(N) * 3), o3(std::size_t(N) * 3);
          ks->block(vG, in.data(), o2.data(), N, 1.f, 0);
          ks->block(vNo, scaled.data(), o3.data(), N, 1.f, 0);
          double wd = 0;
          for (std::size_t i = 0; i < o2.size(); ++i) wd = std::max(wd, double(std::fabs(o2[i] - o3[i])));
          CHECK(wd <= 2e-3, "%s: block with a pure gain term vs the scaled input: worst %.2e", ks->name, wd);
          std::printf("kernels %s: block untouched bit-exact; pure gain vs scaled input worst %.2e\n", ks->name, wd);
          {  // speed (informational): block with and without the fit, one thread (the terms are zeros: this is the cost of the fused application itself)
            Terms zt;
            zt.dl.assign(N, 0.f), zt.ds.assign(N, 0.f);
            const dapple::film::FitHook hz{&zt, hook.terms};
            fd::FitView fvz;
            float mi4[12];
            const fd::KView vZ = ef::viewOf(tb.raw.get(), tb.curves.get(), tb.print.get(), r.gain, mi4, false, &hz, &fvz);
            const int reps = 300;
            double ms[2];
            for (int k2 = 0; k2 < 2; ++k2) {
              const auto t0 = std::chrono::steady_clock::now();
              for (int rr = 0; rr < reps; ++rr) ks->block(k2 ? vZ : vNo, in.data(), o0.data(), N, 1.f, 0);
              ms[k2] = std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - t0).count() / (double(reps) * N);
            }
            std::printf("kernels %s: block %.1f ns/pixel without the fit, %.1f with a zero-term fit (one thread)\n", ks->name, ms[0], ms[1]);
          }
        }
        {  // a neutral stays neutral: gained rgb (1, 1, 1) is the film's neutral
          const float neu[3] = {1.f / r.gain[0], 1.f / r.gain[1], 1.f / r.gain[2]};
          Terms nt;
          nt.dl.assign(1, 0.f), nt.ds.assign(1, -0.5f);
          const dapple::film::FitHook hn{&nt, hook.terms};
          fd::FitView fvn;
          float mi3[12];
          const fd::KView vN = ef::viewOf(tb.raw.get(), tb.curves.get(), tb.print.get(), r.gain, mi3, false, &hn, &fvn);
          float en0[3], en1[3];
          fd::selectKernels().exposure(vNo, neu, en0, 1, 1.f, 0);
          fd::selectKernels().exposure(vN, neu, en1, 1, 1.f, 0);
          double wn = 0;
          for (int c = 0; c < 3; ++c) wn = std::max(wn, std::fabs(double(en1[c]) - en0[c]) / en0[c]);
          CHECK(wn <= 2e-4, "a neutral moved under a chroma scale: relative %.2e", wn);
          std::printf("neutral under ds = -0.5: relative change %.2e\n", wn);
        }
      }
    }
  }
  setFit(true);
  std::printf(g_fail ? "film_fit: %d FAILED\n" : "film_fit: ok\n", g_fail);
  return g_fail ? 1 : 0;
}
