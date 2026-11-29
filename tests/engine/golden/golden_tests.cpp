// Golden corpus + hash harness for the engine migration (docs/engine/pipeline-architecture.md 10.1, step a0).
//
//   dapple_golden record <corpus.txt>            records the corpus from the CURRENT engine (the old renderer that produced the first
//                                                recording is gone: re-record only for a deliberate, reviewed change of the pixels)
//   dapple_golden verify <corpus.txt> [full]     every frame must hash to the recorded value (gate B); the mode word is accepted for
//                                                the old command line and ignored (there is one renderer)
//   dapple_golden selfcheck [film.dfp]           no corpus: engine-internal checks on THIS machine that mean something on any architecture
//                                                (x86_64, arm64 NEON, the emulator), the recorded corpus is arch-specific, these are not:
//                                                whole frame vs tiled execution (max code 1) (two tile sizes), 8-bit frame == the float frame quantised,
//                                                exact variant vs baked variant inside the dE2000 budgets, merged-DNG reopen round trip
//                                                and determinism, the Resize node. The film pack is optional (path argument; without it
//                                                the film scenarios are skipped).
//
// Inputs are synthetic (deterministic integer-hash scenes, no private photos). Each scenario is a short sequence of
// frames through dapple_session_render_frame on one session, so cache state (lattice reuse, tone tables, the
// interactive noise rule) is part of what is hashed. Plus core-API renders (RGBA8 direct, float baked, float direct).
// The corpus is tied to the platform it was recorded on (the film kernels pick AVX2 at run time): the file header
// carries a platform tag and a mismatching run exits 77 (skipped) instead of failing.
//
// The C API under test is compiled into this executable (like dapple_film_tests): the registry and the thread pool are
// process singletons.
#include "../../deterministic.h"
#include "../../../core/src/capi/session.h"
#include "dapple/merge.h"
#include "src/adjustments/local/local_eval.h"
#include "../../../cli/colour_metrics.h"

#include <chrono>
#include <algorithm>
#include <cstdint>
#include <cmath>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <map>
#include <sstream>

#include "dapple/look.h"
#include "../../test_tmp.h"

namespace {

using namespace dapple;
namespace fs = std::filesystem;
using capi::cameras;

// ---- hashing ------------------------------------------------------------------------------------------------------------
struct Fnv {
  std::uint64_t h = 1469598103934665603ull;
  void bytes(const void* p, std::size_t n) {
    const auto* b = static_cast<const std::uint8_t*>(p);
    for (std::size_t i = 0; i < n; ++i) {
      h ^= b[i];
      h *= 1099511628211ull;
    }
  }
  void i32(std::int32_t v) { bytes(&v, 4); }
};

std::string hex(std::uint64_t v) {
  char b[24];
  std::snprintf(b, sizeof b, "%016llx", (unsigned long long)v);
  return b;
}

// ---- synthetic scenes (integer hash noise + polynomial gradients: no libm in the input) -----------------------------------
std::uint32_t hash32(std::uint32_t x) {
  x ^= x >> 16;
  x *= 0x7feb352dU;
  x ^= x >> 15;
  x *= 0x846ca68bU;
  x ^= x >> 16;
  return x;
}
float rnd(std::uint32_t a, std::uint32_t b, std::uint32_t c) { return float(hash32(a * 73856093u ^ b * 19349663u ^ c * 83492791u) >> 8) * (1.f / 16777216.f); }

SourceImage makeScene(int w, int h, std::uint32_t seed, bool scene) {
  SourceImage s;
  s.sceneReferred = scene;
  s.linear = ImageF(w, h);
  for (int y = 0; y < h; ++y)
    for (int x = 0; x < w; ++x) {
      const float u = float(x) / float(w - 1), v = float(y) / float(h - 1);
      float* p = s.linear.row(y) + 3 * x;
      // sky-to-ground gradient with colour variation, a bright disc (highlights above 1), a dark band, textured patches
      float r = 0.08f + 0.9f * u * (1.f - 0.4f * v), g = 0.05f + 0.7f * (1.f - u) * v + 0.15f * u, b = 0.04f + 0.8f * (1.f - v) * (1.f - 0.5f * u);
      const float dx = u - 0.72f, dy = v - 0.28f;
      if (dx * dx + dy * dy < 0.012f) { r = 2.4f; g = 2.1f; b = 1.6f; }
      if (v > 0.78f && v < 0.9f) { r *= 0.05f; g *= 0.05f; b *= 0.06f; }
      if (u > 0.1f && u < 0.35f && v > 0.5f && v < 0.7f) {  // saturated patch
        r = 0.9f; g = 0.12f; b = 0.1f;
      }
      const float n = rnd(seed, std::uint32_t(x), std::uint32_t(y));
      const float n2 = rnd(seed + 7, std::uint32_t(x >> 2), std::uint32_t(y >> 2));
      const float tex = 1.f + 0.12f * (n - 0.5f) + 0.2f * (n2 - 0.5f) * ((x / 16 + y / 16) & 1);
      p[0] = std::max(0.f, r * tex);
      p[1] = std::max(0.f, g * tex);
      p[2] = std::max(0.f, b * tex);
      if (!scene) {  // display-referred: clip to 1
        for (int c = 0; c < 3; ++c) p[c] = std::min(p[c], 1.f);
      }
    }
  return s;
}

// ---- frame description ------------------------------------------------------------------------------------------------------
struct Frame {
  std::string label;
  EditParams p;
  int flags = 0;
  int longEdge = 0;
  int bake = 0;
  float region[4] = {0, 0, 0, 0};
  int regionLong = 0;
  std::string lut;
  std::string active;  // DappleFrameRequest::active_param (the slider being dragged), "" = none
};

struct Scenario {
  std::string name;
  bool sceneReferred = true;
  int w = 640, h = 427;
  std::vector<Frame> frames;
};

enum { I = DAPPLE_FRAME_INTERACTIVE, A = DAPPLE_FRAME_ANALYSIS, X = DAPPLE_FRAME_EXACT };

EditParams base() {
  EditParams p;
  p.exposure = 0.35f;
  p.contrast = 12.f;
  p.highlights = -20.f;
  p.shadows = 18.f;
  p.toneStrength = 0.f;
  return p;
}

std::vector<Scenario> buildScenarios(const std::string& cubePath, bool haveFilm) {
  std::vector<Scenario> out;
  auto one = [&](const std::string& name, const EditParams& p, int flags, int le, int bake = 0, bool scene = true) {
    Scenario s;
    s.name = name;
    s.sceneReferred = scene;
    Frame f;
    f.label = "f0";
    f.p = p;
    f.flags = flags;
    f.longEdge = le;
    f.bake = bake;
    s.frames.push_back(f);
    out.push_back(std::move(s));
  };
  const EditParams b = base();

  // direct / baked / interactive / RGBA8
  one("direct_default", EditParams{}, X | A, 0);
  one("direct_base", b, X | A, 480);
  one("baked_final_default", EditParams{}, A, 0);
  one("baked_final_base", b, A, 480);
  one("baked_interactive_base", b, I | A, 320);
  one("baked_bake33", b, A, 400, 33);
  one("baked_jpeg_source", b, A, 0, 0, false);
  one("direct_jpeg_source", b, X, 0, 0, false);

  // region (zoom detail)
  {
    Scenario s;
    s.name = "region";
    for (int k = 0; k < 3; ++k) {
      Frame f;
      f.label = "r" + std::to_string(k);
      f.p = b;
      f.p.clarity = 20.f;
      f.flags = k == 1 ? (I | A) : A;
      f.longEdge = 0;
      f.region[0] = 0.2f + 0.05f * k;
      f.region[1] = 0.1f;
      f.region[2] = 0.7f;
      f.region[3] = 0.6f + 0.1f * k;
      f.regionLong = 400;
      s.frames.push_back(f);
    }
    out.push_back(std::move(s));
  }

  // geometry
  {
    Scenario s;
    s.name = "geometry";
    const char* crops[] = {"1:1", "4:5", "3:4", "16:9", "9:16", "orig"};
    for (const char* c : crops) {
      Frame f;
      f.label = std::string("crop_") + c;
      f.p = b;
      f.p.crop = c;
      f.p.vignette = -30.f;
      f.flags = A;
      f.longEdge = 420;
      s.frames.push_back(f);
    }
    for (int rot : {90, 180, 270}) {
      Frame f;
      f.label = "rot" + std::to_string(rot);
      f.p = b;
      f.p.rotate = rot;
      f.p.flip = rot == 180;
      f.flags = A;
      f.longEdge = 420;
      s.frames.push_back(f);
    }
    for (float st : {-6.5f, 3.25f, 17.f}) {
      Frame f;
      f.label = "straighten" + std::to_string(int(st * 100));
      f.p = b;
      f.p.straighten = st;
      f.p.crop = "4:5";
      f.p.sharpen = 70.f;
      f.flags = A;
      f.longEdge = 420;
      s.frames.push_back(f);
    }
    Frame f;
    f.label = "exact_geo";
    f.p = b;
    f.p.straighten = 4.f;
    f.p.rotate = 90;
    f.p.flip = true;
    f.flags = X | A;
    f.longEdge = 420;
    s.frames.push_back(f);
    out.push_back(std::move(s));
  }

  // curves
  {
    Scenario s;
    s.name = "curves";
    Frame f;
    f.label = "master";
    f.p = b;
    f.p.toneCurve = {{0, 0}, {64, 52}, {192, 208}, {255, 255}};
    f.flags = A;
    f.longEdge = 400;
    s.frames.push_back(f);
    f.label = "channels";
    f.p.toneCurveRed = {{0, 6}, {128, 140}, {255, 250}};
    f.p.toneCurveBlue = {{0, 0}, {100, 90}, {255, 255}};
    s.frames.push_back(f);
    f.label = "parametric";
    f.p.parametricShadows = 25.f;
    f.p.parametricLights = -30.f;
    f.p.parametricMidtoneSplit = 44.f;
    f.p.channelParametric[1][2] = 20.f;
    s.frames.push_back(f);
    f.label = "interactive";
    f.flags = I | A;
    s.frames.push_back(f);
    f.label = "exact";
    f.flags = X | A;
    s.frames.push_back(f);
    out.push_back(std::move(s));
  }

  // grading + colour
  {
    Scenario s;
    s.name = "grading";
    Frame f;
    f.longEdge = 400;
    f.flags = A;
    f.label = "split";
    f.p = b;
    f.p.gradeShadows = {220.f, 30.f, 5.f};
    f.p.gradeHighlights = {40.f, 25.f, -3.f};
    f.p.gradeBlend = 70.f;
    f.p.gradeBalance = 20.f;
    s.frames.push_back(f);
    f.label = "midglobal";
    f.p.gradeMidtones = {120.f, 20.f, 0.f};
    f.p.gradeGlobal = {300.f, 10.f, 2.f};
    s.frames.push_back(f);
    f.label = "hsl";
    f.p.hsl[kOrange].saturation = 30.f;
    f.p.hsl[kBlue].hue = -20.f;
    f.p.hsl[kRed].luminance = 25.f;
    f.p.vibrance = 30.f;
    f.p.saturation = 12.f;
    s.frames.push_back(f);
    f.label = "palette";
    f.p.hasPalette = true;
    f.p.paletteX = 0.3f;
    f.p.paletteY = 0.7f;
    f.p.look = "warm";
    s.frames.push_back(f);
    f.label = "exact";
    f.flags = X | A;
    s.frames.push_back(f);
    out.push_back(std::move(s));
  }

  // grain
  {
    Scenario s;
    s.name = "grain";
    Frame f;
    f.longEdge = 480;
    f.p = b;
    f.p.grain = 45.f;
    f.label = "final";
    f.flags = A;
    s.frames.push_back(f);
    f.label = "interactive";
    f.flags = I | A;
    s.frames.push_back(f);
    f.label = "region";
    f.flags = A;
    f.region[0] = 0.1f; f.region[1] = 0.1f; f.region[2] = 0.6f; f.region[3] = 0.7f;
    f.regionLong = 320;
    s.frames.push_back(f);
    f.region[0] = f.region[1] = f.region[2] = f.region[3] = 0;
    f.regionLong = 0;
    f.label = "exact";
    f.flags = X;
    s.frames.push_back(f);
    out.push_back(std::move(s));
  }

  // tonal class (fast vs exact analysis, reuse, the move)
  {
    Scenario s;
    s.name = "tonal_class";
    Frame f;
    f.longEdge = 480;
    f.p = b;
    f.p.toneStrength = 60.f;
    f.p.toneTarget = "low-long";
    f.label = "interactive";
    f.flags = I | A;
    s.frames.push_back(f);
    f.label = "final";
    f.flags = A;
    s.frames.push_back(f);
    f.p.toneTarget = "high-short";
    f.label = "interactive_hs";
    f.flags = I | A;
    s.frames.push_back(f);
    f.p.toneTarget = "";
    f.label = "own_class";
    s.frames.push_back(f);
    f.p.exposure += 0.4f;
    f.label = "own_class_exp";
    s.frames.push_back(f);
    f.label = "final_exp";
    f.flags = A;
    s.frames.push_back(f);
    f.label = "exact";
    f.flags = X | A;
    s.frames.push_back(f);
    out.push_back(std::move(s));
  }

  // looks
  {
    Scenario s;
    s.name = "looks";
    for (const auto& l : looks()) {
      Frame f;
      f.label = l.id;
      f.p = b;
      f.p.look = l.id;
      f.p.lookStrength = 80.f;
      f.flags = A;
      f.longEdge = 360;
      s.frames.push_back(f);
    }
    out.push_back(std::move(s));
  }

  // detail stages, one at a time and together
  {
    Scenario s;
    s.name = "detail";
    auto add = [&](const char* label, auto&& edit, int flags) {
      Frame f;
      f.label = label;
      f.p = b;
      f.p.sharpen = 0.f;
      f.p.nrColor = 0.f;
      edit(f.p);
      f.flags = flags;
      f.longEdge = 420;
      s.frames.push_back(f);
    };
    add("sharpen", [](EditParams& p) { p.sharpen = 80.f; p.sharpRadius = 15.f; }, A);
    add("nr_color", [](EditParams& p) { p.nrColor = 50.f; }, A);
    add("nr_luma", [](EditParams& p) { p.nrLuma = 40.f; }, A);
    add("clarity", [](EditParams& p) { p.clarity = 45.f; }, A);
    add("texture", [](EditParams& p) { p.texture = -30.f; }, A);
    add("dehaze", [](EditParams& p) { p.dehaze = 35.f; }, A);
    add("dehaze_neg", [](EditParams& p) { p.dehaze = -30.f; }, A);
    add("all", [](EditParams& p) { p.sharpen = 60.f; p.nrColor = 30.f; p.nrLuma = 25.f; p.clarity = 30.f; p.texture = 20.f; p.dehaze = 15.f; p.grain = 20.f; p.vignette = -25.f; }, A);
    add("all_interactive", [](EditParams& p) { p.sharpen = 60.f; p.nrColor = 30.f; p.nrLuma = 25.f; p.clarity = 30.f; p.texture = 20.f; p.dehaze = 15.f; p.grain = 20.f; }, I | A);
    add("all_exact", [](EditParams& p) { p.sharpen = 60.f; p.nrColor = 30.f; p.nrLuma = 25.f; p.clarity = 30.f; p.texture = 20.f; p.dehaze = 15.f; p.grain = 20.f; }, X);
    out.push_back(std::move(s));
  }

  // LUT
  if (!cubePath.empty()) {
    Scenario s;
    s.name = "lut";
    Frame f;
    f.p = b;
    f.p.lutAmount = 70.f;
    f.lut = cubePath;
    f.flags = A;
    f.longEdge = 400;
    f.label = "final";
    s.frames.push_back(f);
    f.label = "interactive";
    f.flags = I | A;
    s.frames.push_back(f);
    f.label = "exact";
    f.flags = X;
    s.frames.push_back(f);
    out.push_back(std::move(s));
  }

  // film on / off / blend / exact
  if (haveFilm) {
    Scenario s;
    s.name = "film";
    Frame f;
    f.longEdge = 400;
    f.p = b;
    f.p.filmStock = "kodak_portra_400";
    f.p.filmStrength = 100.f;
    f.label = "full_final";
    f.flags = A;
    s.frames.push_back(f);
    f.label = "full_interactive";
    f.flags = I | A;
    s.frames.push_back(f);
    f.p.filmWarmth = 25.f;
    f.p.filmTint = -10.f;
    f.p.filmExposure = 0.5f;
    f.label = "full_warm_interactive";
    s.frames.push_back(f);
    f.p.filmStrength = 50.f;
    f.p.vignette = -20.f;
    f.label = "blend50_interactive";
    s.frames.push_back(f);
    f.label = "blend50_final";
    f.flags = A;
    s.frames.push_back(f);
    f.p.filmStrength = 100.f;
    f.p.clarity = 25.f;
    f.p.grain = 15.f;
    f.label = "full_spatial_final";
    s.frames.push_back(f);
    f.p.crop = "4:5";
    f.p.straighten = 2.f;
    f.label = "full_geometry";
    s.frames.push_back(f);
    f.p.crop = "orig";
    f.p.straighten = 0.f;
    f.label = "full_region";
    f.region[0] = 0.2f; f.region[1] = 0.2f; f.region[2] = 0.7f; f.region[3] = 0.7f;
    f.regionLong = 300;
    s.frames.push_back(f);
    f.region[0] = f.region[1] = f.region[2] = f.region[3] = 0;
    f.regionLong = 0;
    f.p.filmStrength = 0.f;
    f.label = "strength0";
    s.frames.push_back(f);
    f.p.filmStock = "";
    f.label = "off";
    s.frames.push_back(f);
    f.p.filmStock = "kodak_portra_400";
    f.p.filmStrength = 60.f;
    f.label = "exact_blend";
    f.flags = X | A;
    s.frames.push_back(f);
    out.push_back(std::move(s));
  }

  // drag sequences: lattice reuse, tone-only changes, spatial-only changes, revisits, interactive -> final
  {
    auto seq = [&](const char* name, bool scene, auto&& vary, int n, int firstFlags, int restFlags, bool endFinal) {
      Scenario s;
      s.name = name;
      s.sceneReferred = scene;
      for (int k = 0; k < n; ++k) {
        Frame f;
        f.label = "d" + std::to_string(k);
        f.p = base();
        f.p.toneStrength = 40.f;
        vary(f.p, k);
        f.flags = (k == 0 ? firstFlags : restFlags) | A;
        f.longEdge = 480;
        s.frames.push_back(f);
      }
      if (endFinal) {
        Frame f = s.frames.back();
        f.label = "final";
        f.flags = A;
        s.frames.push_back(f);
        f.label = "final_again";
        s.frames.push_back(f);
      }
      out.push_back(std::move(s));
    };
    seq("drag_exposure", true, [](EditParams& p, int k) { p.exposure = 0.1f * float(k); }, 6, I, I, true);
    seq("drag_saturation", true, [](EditParams& p, int k) { p.saturation = 4.f * float(k); }, 6, I, I, true);
    seq("drag_clarity", true, [](EditParams& p, int k) { p.clarity = 7.f * float(k); }, 6, I, I, true);
    seq("drag_contrast_tc", true, [](EditParams& p, int k) { p.contrast = 8.f * float(k); p.toneTarget = "low-long"; }, 5, I, I, true);
    seq("drag_nr", true, [](EditParams& p, int k) { p.nrLuma = 9.f * float(k); }, 5, I, I, true);
    seq("drag_exposure_jpeg", false, [](EditParams& p, int k) { p.exposure = 0.1f * float(k); }, 4, I, I, true);
    // revisit: A B A C A D (retention of the last three bakes)
    seq("revisit", true, [](EditParams& p, int k) {
      static const float ev[] = {0.f, 0.3f, 0.f, 0.6f, 0.f, 0.9f, 0.3f, 0.f};
      p.exposure = ev[k % 8];
      p.saturation = (k == 3 || k == 5) ? 10.f : 0.f;
    }, 8, I, I, false);
    // bake size flows: interactive 57 -> final 65 -> interactive again (reuses the 65 lattice) -> explicit sizes
    {
      Scenario s;
      s.name = "bake_sizes";
      const int sizes[] = {0, 0, 0, 33, 41, 0, 65, 25};
      const int flags[] = {I, 0, I, I, 0, I, 0, I};
      int k = 0;
      for (int n : sizes) {
        Frame f;
        f.label = "b" + std::to_string(k);
        f.p = base();
        f.p.toneStrength = 30.f;
        if (k >= 5) f.p.shadows += 10.f;
        f.flags = flags[k] | A;
        f.longEdge = 420;
        f.bake = n;
        s.frames.push_back(f);
        ++k;
      }
      out.push_back(std::move(s));
    }
  }

  // single-image HDR (EditParams::hdr): engine only, the old Renderer ignores it (selfcheck skips these frames). Last on purpose: scenarios share
  // process state (bake caches), a scenario in the middle shifts the cache classification of every later one.
  {
    Scenario s;
    s.name = "hdr";
    auto add = [&](const char* label, auto&& edit, int flags) {
      Frame f;
      f.label = label;
      f.p = b;
      f.p.sharpen = 0.f;
      f.p.nrColor = 0.f;
      edit(f.p);
      f.flags = flags;
      f.longEdge = 420;
      s.frames.push_back(f);
    };
    add("hdr_50", [](EditParams& p) { p.hdr = 50.f; }, A);
    add("hdr_100_interactive", [](EditParams& p) { p.hdr = 100.f; }, I | A);
    add("hdr_100_exact_clarity", [](EditParams& p) { p.hdr = 100.f; p.clarity = 25.f; p.exposure = -0.4f; }, X);
    out.push_back(std::move(s));
  }

  // the modern rendering family (filmStock = modern_*, section 37): engine only, like hdr (the old Renderer ignores it). Last, as hdr.
  {
    Scenario s;
    s.name = "modern";
    auto add = [&](const char* label, auto&& edit, int flags) {
      Frame f;
      f.label = label;
      f.p = b;
      f.p.sharpen = 0.f;
      f.p.nrColor = 0.f;
      edit(f.p);
      f.flags = flags;
      f.longEdge = 420;
      s.frames.push_back(f);
    };
    add("clean", [](EditParams& p) { p.filmStock = "modern_clean"; }, A);
    add("vivid", [](EditParams& p) { p.filmStock = "modern_vivid"; }, A);
    add("soft", [](EditParams& p) { p.filmStock = "modern_soft"; }, A);
    add("vivid_interactive", [](EditParams& p) { p.filmStock = "modern_vivid"; }, I | A);
    add("clean_55_look_edits", [](EditParams& p) { p.filmStock = "modern_clean"; p.filmStrength = 55.f; p.look = "teal"; p.contrast = 12.f; p.exposure = 0.3f; }, A);
    add("vivid_exact_clarity", [](EditParams& p) { p.filmStock = "modern_vivid"; p.clarity = 20.f; p.exposure = -0.4f; }, X);
    out.push_back(std::move(s));
  }

  // local adjustments through masks (docs/engine/pipeline-architecture.md section 40): engine only, like hdr / modern (the old Renderer ignores
  // them). Every component kind and every op; the raster plane is synthetic (a soft vertical edge), put into the process-wide store here.
  {
    std::vector<std::uint8_t> ras(96 * 64);
    for (int y = 0; y < 64; ++y)
      for (int x = 0; x < 96; ++x) ras[std::size_t(y) * 96 + x] = std::uint8_t(std::clamp(int(255.f * (0.5f + 0.5f * std::tanh((40.f - x) / 2.f))), 0, 255));
    dapple::local::rasterSet("golden_edge", 96, 64, ras.data(), 96);
    Scenario s;
    s.name = "local";
    auto add = [&](const char* label, auto&& edit, int flags) {
      Frame f;
      f.label = label;
      f.p = b;
      f.p.sharpen = 0.f;
      f.p.nrColor = 0.f;
      edit(f.p);
      f.flags = flags;
      f.longEdge = 420;
      s.frames.push_back(f);
    };
    auto radial = [](float cx, float cy, float r, float feather) {
      MaskComponent m;
      m.kind = MaskKind::Radial;
      m.cx = cx, m.cy = cy, m.rx = r, m.ry = r * 0.7f, m.angle = 25.f, m.feather = feather;
      return m;
    };
    auto gradientSky = [](EditParams& p) {
      LocalAdjustment a;
      a.id = "sky";
      MaskComponent m;
      m.kind = MaskKind::Linear;
      m.x0 = 0.5f, m.y0 = 0.f, m.x1 = 0.5f, m.y1 = 0.6f;
      a.mask.push_back(m);
      a.ops.v[kLoExposure] = -0.9f;
      a.ops.v[kLoHighlights] = -40.f;
      a.ops.v[kLoTemp] = -15.f;
      p.local.push_back(a);
    };
    auto subject = [&](EditParams& p, bool window) {
      LocalAdjustment a;
      a.id = "subject";
      a.mask.push_back(radial(0.55f, 0.6f, 0.2f, 60.f));
      a.ops.v[kLoExposure] = 0.6f;
      a.ops.v[kLoShadows] = 30.f;
      a.ops.v[kLoSaturation] = 15.f;
      if (window) a.ops.v[kLoClarity] = 35.f, a.ops.v[kLoTexture] = -30.f;
      p.local.push_back(a);
    };
    add("gradient_radial", [&](EditParams& p) { gradientSky(p); subject(p, false); }, A);
    add("ranges_brush_detail_interactive", [&](EditParams& p) {
      LocalAdjustment a;
      a.id = "bright";
      MaskComponent l;
      l.kind = MaskKind::Luminance;
      l.lo = 50.f, l.hi = 100.f, l.lumFeather = 12.f;
      a.mask.push_back(l);
      MaskComponent c;
      c.kind = MaskKind::Colour;
      c.op = MaskOp::Subtract;
      c.hue = 140.f, c.hueRange = 40.f, c.satMin = 10.f;
      a.mask.push_back(c);
      a.ops.v[kLoDehaze] = 35.f;
      a.ops.v[kLoContrast] = 20.f;
      p.local.push_back(a);
      LocalAdjustment br;
      br.id = "brush";
      MaskComponent m;
      m.kind = MaskKind::Brush;
      BrushStroke st;
      st.size = 0.05f, st.hardness = 30.f, st.flow = 90.f;
      for (int i = 0; i <= 12; ++i) st.pts.push_back(0.2f + 0.05f * i), st.pts.push_back(0.75f - 0.02f * i);
      m.strokes.push_back(st);
      br.mask.push_back(m);
      br.ops.v[kLoSharpen] = 50.f;
      br.ops.v[kLoNoise] = 40.f;
      br.ops.v[kLoVibrance] = 30.f;
      br.ops.v[kLoColorHue] = 30.f;
      br.ops.v[kLoColorSat] = 30.f;
      p.local.push_back(br);
    }, I | A);
    add("all_exact", [&](EditParams& p) {
      gradientSky(p);
      subject(p, true);
      LocalAdjustment r;
      r.id = "raster";
      MaskComponent m;
      m.kind = MaskKind::Raster;
      m.ref = "golden_edge";
      m.refine = 60.f;
      r.mask.push_back(m);
      r.mask.push_back(radial(0.2f, 0.3f, 0.1f, 0.f));
      r.mask.back().op = MaskOp::Intersect;
      r.mask.back().invert = true;
      r.ops.v[kLoWhites] = 25.f;
      r.ops.v[kLoBlacks] = -20.f;
      r.ops.v[kLoTint] = 10.f;
      r.ops.v[kLoDehaze] = -25.f;
      r.strength = 70.f;
      p.local.push_back(r);
      p.clarity = 10.f;
    }, X);
    add("crop_rotate_detail", [&](EditParams& p) { subject(p, true); p.crop = "4:5"; p.rotate = 90; p.straighten = 3.f; p.flip = true; }, A);
    // portrait retouch (docs/engine/pipeline-architecture.md section 43): every retouch op on a radial "face", automatic + manual heal spots, whiten
    auto retouch = [&](EditParams& p) {
      LocalAdjustment a;
      a.id = "skin";
      a.mask.push_back(radial(0.5f, 0.5f, 0.3f, 40.f));
      a.face = 0.12f;
      a.ops.v[kLoSmooth] = 60.f, a.ops.v[kLoEven] = 50.f, a.ops.v[kLoRedness] = 50.f, a.ops.v[kLoShine] = 50.f, a.ops.v[kLoHeal] = 100.f;
      a.ops.v[kLoTexture] = 10.f;
      p.local.push_back(a);
      LocalAdjustment u;
      u.id = "ue";
      u.mask.push_back(radial(0.4f, 0.4f, 0.06f, 60.f));
      u.face = 0.12f;
      u.ops.v[kLoUnderEye] = 70.f, u.ops.v[kLoFaceLight] = 40.f, u.ops.v[kLoWhiten] = 50.f;
      p.local.push_back(u);
      LocalAdjustment h;
      h.id = "spots";
      h.spots.push_back({0.62f, 0.55f, 0.012f, 0.f, 0.f, false});
      h.spots.push_back({0.35f, 0.62f, 0.008f, 0.02f, -0.01f, true});
      p.local.push_back(h);
    };
    add("retouch_ops", [&](EditParams& p) { retouch(p); }, I | A);
    add("retouch_crop_exact", [&](EditParams& p) { retouch(p); p.crop = "4:5"; p.straighten = 2.f; }, X);
    out.push_back(std::move(s));
  }
  return out;
}

struct GoldenHash {
  std::string name;
  std::string hash;
  char bake = '-';  // B = lattice evaluated, R = lattice reused (tone table rebuilt), H = no bake work (full hit / exact)
};

std::string writeCube() {
  // one file per process: parallel test processes (ctest -j) used to rewrite the same path while another read it (torn LUT -> a lut/interactive hash mismatch under load)
  static const fs::path p = fs::temp_directory_path() / ("dapple_golden_" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()) + "_" + std::to_string(reinterpret_cast<std::uintptr_t>(&p)) + ".cube");
  static const struct Cleanup {
    ~Cleanup() {
      std::error_code ec;
      fs::remove(p, ec);
    }
  } cleanup;
  std::ofstream f(p);
  f << "TITLE \"golden\"\nLUT_3D_SIZE 4\n";
  for (int b = 0; b < 4; ++b)
    for (int g = 0; g < 4; ++g)
      for (int r = 0; r < 4; ++r) {
        const float rr = float(r) / 3.f, gg = float(g) / 3.f, bb = float(b) / 3.f;
        f << rr * 0.9f + 0.05f * gg << " " << gg * 0.95f + 0.04f * bb << " " << bb * 0.85f + 0.1f * rr << "\n";
      }
  return p.string();
}

// session on a synthetic source
DappleSession* openSynthetic(const Scenario& sc, std::uint32_t seed) {
  auto* s = new DappleSession;
  s->source = makeScene(sc.w, sc.h, seed, sc.sceneReferred);
  s->camera = &cameras().resolve("SONY", "ILCE-7M4");
  return s;
}

void runScenario(const Scenario& sc, std::uint32_t seed, std::vector<GoldenHash>& out) {
  DappleSession* s = openSynthetic(sc, seed);
  for (const Frame& f : sc.frames) {
    DappleFrameRequest rq{};
    rq.size = sizeof rq;
    rq.long_edge = f.longEdge;
    rq.flags = f.flags;
    rq.bake_size = f.bake;
    for (int i = 0; i < 4; ++i) rq.region[i] = f.region[i];
    rq.region_long_edge = f.regionLong;
    rq.active_param = f.active.empty() ? nullptr : f.active.c_str();
    DappleImage im{};
    char* an = nullptr;
    const std::string pj = toJson(f.p);
    const auto ev0 = bakeCounters().latticeEvaluated.load(), re0 = bakeCounters().latticeReused.load();
    const int rc = dapple_session_render_frame(s, pj.c_str(), f.lut.empty() ? nullptr : f.lut.c_str(), &rq, &im,
                                               (f.flags & DAPPLE_FRAME_ANALYSIS) ? &an : nullptr);
    GoldenHash r;
    r.name = sc.name + "/" + f.label;
    r.bake = bakeCounters().latticeEvaluated.load() > ev0 ? 'B' : (bakeCounters().latticeReused.load() > re0 ? 'R' : 'H');
    if (rc != DAPPLE_OK) {
      r.hash = "ERROR:" + std::string(dapple_last_error() ? dapple_last_error() : "");
    } else {
      Fnv h;
      h.i32(im.width);
      h.i32(im.height);
      h.bytes(im.rgba, std::size_t(im.width) * im.height * 4);
      Fnv a;
      if (an) {  // the analysis content; the frame's measured "timing" (wall times, appended last) is not part of it
        const char* t = std::strstr(an, ",\"timing\"");
        a.bytes(an, t ? std::size_t(t - an) : std::strlen(an));
        if (t) a.bytes("}", 1);  // the JSON as it was without the timing object (the hashes recorded before it existed)
      }
      r.hash = hex(h.h) + (an ? ":" + hex(a.h) : "");
      if (const char* dd = std::getenv("DAPPLE_GOLDEN_DUMP")) {  // raw RGBA8 of every frame (name with '/' -> '_'), for `dapple_golden diff`
        std::string fn = r.name;
        for (char& c : fn) if (c == '/') c = '_';
        std::error_code ec;
        fs::create_directories(dd, ec);
        std::ofstream o(fs::path(dd) / (fn + ".rgba"), std::ios::binary);
        const std::int32_t wh[2] = {im.width, im.height};
        o.write(reinterpret_cast<const char*>(wh), sizeof wh);
        o.write(reinterpret_cast<const char*>(im.rgba), std::streamsize(std::size_t(im.width) * im.height * 4));
      }
    }
    dapple_free_image(&im);
    dapple_free_string(an);
    out.push_back(std::move(r));
  }
  delete s;
}

// core API: RGBA8 direct render, float baked render, float direct render
void runCoreApi(std::vector<GoldenHash>& out) {
  const CameraProfile& cam = cameras().resolve("SONY", "ILCE-7M4");
  SourceImage src = makeScene(320, 214, 11, true);
  SourceImage proxy;
  proxy.sceneReferred = true;
  proxy.linear = resizeToLongEdge(src.linear, 256);
  EditParams p = base();
  p.clarity = 20.f;
  p.nrLuma = 15.f;
  p.grain = 10.f;
  p.toneStrength = 50.f;
  auto hashFloat = [](const ImageF& im) {
    Fnv h;
    h.i32(im.width);
    h.i32(im.height);
    h.bytes(im.data.data(), im.data.size() * 4);
    return hex(h.h);
  };
  {
    engine::point::Params r = engine::point::resolve(p, cam, nullptr);
    engine::point::setToneProxy(r, &proxy);
    // the exact variant through the engine (a private session per render), with the proxy as the tone reference
    auto exact = [&](bool spatial, bool asFloat, Image8& i8, ImageF& f) {
      engine::EngineSession es;
      engine::EngineSession::ExactOptions o;
      o.spatial = spatial;
      o.hasProxy = true;
      if (asFloat) o.outFloat = &f;
      std::string err;
      if (!es.renderExact(p, r, src, o, i8, &err)) std::fprintf(stderr, "golden: exact render failed: %s\n", err.c_str());
    };
    Image8 i8, unused8;
    ImageF fS, fN, unusedF;
    exact(true, false, i8, unusedF);
    exact(true, true, unused8, fS);
    exact(false, true, unused8, fN);
    Fnv h;
    h.i32(i8.width);
    h.i32(i8.height);
    h.bytes(i8.data.data(), i8.data.size());
    out.push_back({"core/render_rgb8", hex(h.h)});
    out.push_back({"core/render_float", hashFloat(fS)});
    out.push_back({"core/render_float_nospatial", hashFloat(fN)});
    for (int n : {25, 41}) {
      FastOptions fo;
      // the baked variant: one frame of the engine (tables + executor), float and RGBA8
      auto frame = [&](bool asFloat, ImageF& f) {
        engine::EngineSession es;
        engine::FrameJob job{p, r, src, &proxy, cam, nullptr, {}, {}, {}};
        job.request.bakeSize = n;
        job.fastOptions = fo;
        if (asFloat) job.outFloat = &f;
        engine::FrameResult res;
        if (!es.renderFrame(job, res)) std::fprintf(stderr, "golden: baked frame failed: %s\n", res.error.c_str());
        return res;
      };
      ImageF bf;
      frame(true, bf);
      out.push_back({"core/baked_float_n" + std::to_string(n), hashFloat(bf)});
      ImageF none;
      engine::FrameResult fr = frame(false, none);
      Fnv hh;
      if (fr.rgba) hh.bytes(fr.rgba, std::size_t(fr.w) * fr.h * 4);
      std::free(fr.rgba);
      out.push_back({"core/baked_rgba_n" + std::to_string(n), hex(hh.h)});
      const auto lut = engine::point::bake(r, src, n);
      Fnv tl;
      tl.bytes(lut->tone.data(), lut->tone.size() * 4);
      tl.bytes(lut->rgb->data(), lut->rgb->size() * 4);
      out.push_back({"core/bake_tables_n" + std::to_string(n), hex(tl.h)});
    }
    const auto fast = engine::point::bake(r, src, 33, nullptr, true);
    Fnv tl;
    tl.bytes(fast->tone.data(), fast->tone.size() * 4);
    tl.bytes(fast->analysis.histogram.data(), fast->analysis.histogram.size() * 4);
    out.push_back({"core/bake_fast_analysis", hex(tl.h)});
  }
}

std::string platformTag() {
  std::string t = "arch=";
#if defined(__x86_64__) || defined(_M_X64)
  t += "x86_64";
  t += __builtin_cpu_supports("avx2") && __builtin_cpu_supports("fma") ? " avx2=1" : " avx2=0";
#elif defined(__aarch64__)
  t += "arm64";
#else
  t += "other";
#endif
  return t;
}

std::vector<GoldenHash> runAll(bool haveFilm) {
  std::vector<GoldenHash> all;
  const std::string cube = writeCube();
  const auto scenarios = buildScenarios(cube, haveFilm);
  std::uint32_t seed = 100;
  for (const Scenario& sc : scenarios) runScenario(sc, seed++, all);
  runCoreApi(all);
  return all;
}

}  // namespace

// ---- selfcheck: engine-internal consistency on the same machine ----------------------------------------------------------------------
bool sameImageF(const ImageF& a, const ImageF& b) {
  return a.width == b.width && a.height == b.height &&
         std::memcmp(a.data.data(), b.data.data(), std::size_t(a.width) * a.height * 3 * sizeof(float)) == 0;
}

int selfcheckOneShot(bool haveFilm) {
  int bad = 0;
  static const CameraRegistry reg = CameraRegistry::withBuiltins();
  const CameraProfile& cam = reg.resolve("SONY", "ILCE-7M4");
  const SourceImage src = makeScene(480, 320, 21, true);
  struct Case {
    const char* name;
    EditParams p;
  };
  std::vector<Case> cases;
  cases.push_back({"default", EditParams{}});
  cases.push_back({"base", base()});
  {
    EditParams p = base();
    p.clarity = 40, p.texture = 30, p.nrLuma = 30, p.nrColor = 25, p.sharpen = 60, p.dehaze = 25, p.grain = 30;
    cases.push_back({"spatial", p});
  }
  {
    EditParams p = base();
    p.rotate = 90, p.straighten = 3.f, p.vignette = -30.f, p.crop = "4:5";
    cases.push_back({"geometry", p});
  }
  {
    EditParams p = base();
    p.toneStrength = 60.f;
    p.hsl[1].saturation = 20.f;
    cases.push_back({"tone-colour", p});
  }
  if (haveFilm) {
    EditParams p = base();
    p.filmStock = "kodak_portra_400";
    p.filmStrength = 100.f;
    cases.push_back({"film", p});
    p.filmStrength = 50.f;
    cases.push_back({"film-blend", p});
  }
  for (const Case& c : cases) {
    std::string err;
    // 1. the 8-bit frame is the float frame quantised (the engine's 8-bit target and its float target agree)
    Image8 got;
    ImageF gotF;
    bool ok = engine::renderImage8(c.p, cam, nullptr, src, got, &err) && engine::renderImageF(c.p, cam, nullptr, src, true, gotF, &err) &&
              got.width == gotF.width && got.height == gotF.height && got.data.size() == gotF.data.size();
    for (std::size_t i = 0; ok && i < got.data.size(); ++i) ok = got.data[i] == std::uint8_t(gotF.data[i] * 255.f + 0.5f);
    std::printf("  8-bit frame == float frame quantised  %-12s %s %s\n", c.name, ok ? "identical" : "DIFFERENT", err.c_str());
    if (!ok) ++bad;
    // 2. whole-frame execution == tiled execution, at two tile sizes that divide neither side (the planner's halo / band logic is what is under test).
    //    The tiles sum the frame-global statistics in a different order than the whole frame, so the budget is that of exec_tests: no code off by more
    //    than one, mean dE2000 < 0.01
    for (const int tile : {96, 160}) {
      engine::point::Params r = engine::point::resolve(c.p, cam, nullptr);
      engine::EngineSession es;
      engine::EngineSession::ExactOptions o;
      o.mode = engine::ExecMode::TiledExport;
      o.tile = tile;
      Image8 tiled;
      ok = es.renderExact(c.p, r, src, o, tiled, &err) && tiled.width == got.width && tiled.height == got.height && tiled.data.size() == got.data.size();
      int maxCode = 0;
      double meanDe = 0;
      if (ok) {
        std::size_t differing = 0;
        for (std::size_t i = 0; i < got.data.size(); i += 3) {
          const float a[3] = {got.data[i] / 255.f, got.data[i + 1] / 255.f, got.data[i + 2] / 255.f};
          const float b[3] = {tiled.data[i] / 255.f, tiled.data[i + 1] / 255.f, tiled.data[i + 2] / 255.f};
          bool d = false;
          for (int c3 = 0; c3 < 3; ++c3) {
            maxCode = std::max(maxCode, std::abs(int(got.data[i + c3]) - int(tiled.data[i + c3])));
            d |= got.data[i + c3] != tiled.data[i + c3];
          }
          if (d) {
            ++differing;
            meanDe += metrics::deltaE2000(metrics::srgbToLab(a), metrics::srgbToLab(b));
          }
        }
        meanDe /= double(got.data.size() / 3);
        ok = maxCode <= 1 && meanDe < 0.01;
      }
      std::printf("  whole vs tiled (%3d px)  %-12s max code %d, mean dE2000 %.5f %s %s\n", tile, c.name, maxCode, meanDe, ok ? "ok" : "DIFFERENT", err.c_str());
      if (!ok) ++bad;
    }
    // 3. the exact variant against the baked variant (lattice 65, no neighbourhood stages) inside the budget of core_tests: mean dE2000 < 0.3
    {
      EditParams np = c.p;
      np.clarity = np.texture = np.dehaze = np.grain = 0;
      np.sharpen = np.nrLuma = np.nrColor = 0;
      ImageF ex, bk;
      ok = engine::renderImageF(np, cam, nullptr, src, false, ex, &err);
      {
        engine::point::Params r = engine::point::resolve(np, cam, nullptr);
        engine::EngineSession es;
        engine::FrameJob job{np, r, src, nullptr, cam, nullptr, {}, {}, {}};
        job.request.bakeSize = 65;
        job.fastOptions.spatial = SpatialQuality::Off;
        job.outFloat = &bk;
        engine::FrameResult res;
        ok = ok && es.renderFrame(job, res);
        if (!res.error.empty()) err = res.error;
      }
      double mean = 0;
      ok = ok && ex.width == bk.width && ex.height == bk.height && !ex.data.empty();
      if (ok) {
        const std::size_t px = ex.data.size() / 3;
        for (std::size_t i = 0; i < px; ++i) mean += metrics::deltaE2000(metrics::srgbToLab(&ex.data[3 * i]), metrics::srgbToLab(&bk.data[3 * i]));
        mean /= double(px);
        ok = mean < 0.3;
      }
      std::printf("  exact vs baked 65^3  %-12s mean dE2000 %.4f %s %s\n", c.name, mean, ok ? "within budget" : "OVER BUDGET", err.c_str());
      if (!ok) ++bad;
    }
  }
  {  // the Resize node's output is the resampler's output; cached; a no-op at the source's own size
    const SourceImage big = makeScene(640, 427, 3, true);
    engine::EngineSession es;
    const auto sc = es.resizedSource(big, 300);
    const ImageF want = resizeToLongEdge(big.linear, 300);
    const bool ok = sc && sameImageF(sc->linear, want) && es.resizedSource(big, 300) == sc && !es.resizedSource(big, 640);
    std::printf("  Resize node 640 -> 300 (cached, no-op at own size) %s\n", ok ? "identical" : "DIFFERENT");
    if (!ok) ++bad;
  }
  return bad;
}

// A merged (HDR / panorama) result leaves the app as a linear DNG and is reopened by the normal session path. The merge itself needs OpenCV
// (merge_tests covers it); this part does not: write a synthetic linear DNG exactly like dapple_session_save_linear does, reopen it with
// dapple_session_open, and render it in two fresh sessions: the two must agree bit for bit, and the pixels must survive the round trip.
int selfcheckMergedDng() {
  int bad = 0;
  const SourceImage src = makeScene(480, 320, 5, true);
  const std::filesystem::path path = std::filesystem::temp_directory_path() / ("dapple_golden_merged_" + testUniqueTag() + ".dng");
  if (auto w = writeLinearDng(src, path); !w) {
    std::printf("  merged DNG write failed: %s\n", w.error().message.c_str());
    return 1;
  }
  const std::string pj = toJson(base());
  std::string hashes[2];
  for (int m = 0; m < 2; ++m) {
    DappleSession* s = dapple_session_open(path.string().c_str(), 0, 0);
    if (!s) {
      std::printf("  merged DNG reopen failed (session %d): %s\n", m, dapple_last_error());
      ++bad;
      continue;
    }
    if (m == 0) {
      const ImageF& a = s->source.linear;
      // the DNG stores the pixels divided by a power-of-two headroom (BaselineExposure restores it); compare up to that gain
      double num = 0, den = 0, err = 0, sum = 0, peak = 0;
      const bool dims = a.width == src.linear.width && a.height == src.linear.height;
      if (dims) {
        const std::size_t n = std::size_t(a.width) * a.height * 3;
        for (std::size_t i = 0; i < n; ++i) {
          num += double(src.linear.data[i]) * a.data[i];
          den += double(a.data[i]) * a.data[i];
          peak = std::max<double>(peak, src.linear.data[i]);
        }
        const double gain = den > 0 ? num / den : 0;
        for (std::size_t i = 0; i < n; ++i) {
          const double d = std::fabs(gain * a.data[i] - src.linear.data[i]);
          err = std::max(err, d);
          sum += d;
        }
        err /= std::max(peak, 1e-6);
        sum /= std::max(peak, 1e-6) * double(n);
      }
      const bool ok = dims && err < 0.03 && sum < 0.005;  // gamut clipping of the saturated patch is the max; the mean is quantisation
      std::printf("  merged DNG round trip %dx%d max error %.5f mean %.6f (of peak) %s\n", a.width, a.height, err, sum, ok ? "ok" : "BAD");
      if (!ok) ++bad;
    }
    DappleImage im{};
    const int rc = dapple_session_render_frame(s, pj.c_str(), nullptr, nullptr, &im, nullptr);
    if (rc != DAPPLE_OK || !im.rgba) {
      std::printf("  merged DNG render failed (session %d): %s\n", m, dapple_last_error());
      ++bad;
    } else {
      Fnv h;
      h.i32(im.width);
      h.i32(im.height);
      h.bytes(im.rgba, std::size_t(im.width) * im.height * 4);
      hashes[m] = hex(h.h);
      dapple_free_image(&im);
    }
    dapple_session_close(s);
  }
  std::error_code ec;
  std::filesystem::remove(path, ec);
  const bool same = !hashes[0].empty() && hashes[0] == hashes[1];
  std::printf("  merged DNG render, session 1 %s session 2 %s %s\n", hashes[0].c_str(), hashes[1].c_str(), same ? "identical" : "DIFFERENT");
  if (!same) ++bad;
  return bad;
}

int selfcheck(bool haveFilm) {
  int bad = 0;
  std::printf("selfcheck %s\n", platformTag().c_str());
  const int oneshot = selfcheckOneShot(haveFilm);
  std::printf("selfcheck engine consistency: %d differences\n", oneshot);
  bad += oneshot;
  const int merged = selfcheckMergedDng();
  std::printf("selfcheck merged DNG: %d differences\n", merged);
  bad += merged;
  std::printf(bad ? "SELFCHECK FAILED (%d)\n" : "SELFCHECK OK (%d)\n", bad);
  return bad ? 1 : 0;
}

// Cached film exposure match against the uncached one (docs/engine/pipeline-architecture.md 26.2): sequences with interleaved geometry, stock,
// white balance, film_wb, vignette, exposure and drags of every pad parameter; every non-interactive frame must be bit identical.
// DAPPLE_FILM_MATCH_UNCACHED is read per frame, so both runs happen in this process.
void setEnv(const char* k, const char* v) {
#ifdef _WIN32
  _putenv_s(k, v);
#else
  setenv(k, v, 1);
#endif
}

int seqCheck() {
  const char* kStocks[] = {"kodak_portra_400", "fujifilm_velvia_100", "kodak_ektar_100"};
  std::vector<Scenario> all;
  auto frame = [](const EditParams& p, int flags, const char* label, const char* active = "") {
    Frame f;
    f.p = p;
    f.flags = flags;
    f.longEdge = 400;
    f.label = label;
    f.active = active;
    return f;
  };
  {
    Scenario s;
    s.name = "mixed";
    EditParams p = base();
    p.filmStock = kStocks[0];
    s.frames.push_back(frame(p, 0, "plain"));
    p.crop = "4:5", p.straighten = 2.f;
    s.frames.push_back(frame(p, 0, "geometry"));
    p.vignette = -20.f;
    s.frames.push_back(frame(p, 0, "vignette"));
    p.rotate = 90;
    s.frames.push_back(frame(p, 0, "rotate"));
    p.temperature = 18.f, p.tint = -7.f;
    s.frames.push_back(frame(p, 0, "wb"));
    p.filmStock = kStocks[1];
    s.frames.push_back(frame(p, 0, "slide"));
    p.filmShoot = 0.5f;
    s.frames.push_back(frame(p, 0, "slide_shoot"));
    p.filmStock = kStocks[2], p.filmShoot = 0.f;
    s.frames.push_back(frame(p, 0, "ektar"));
    p.filmWb = 0.6f;
    s.frames.push_back(frame(p, 0, "film_wb"));
    p.exposure = -0.5f, p.nrColor = 30.f, p.sharpRadius = 20.f;
    s.frames.push_back(frame(p, 0, "exposure_nr"));
    p.vignette = 0.f, p.crop = "orig", p.straighten = 0.f, p.rotate = 0;
    s.frames.push_back(frame(p, 0, "back"));
    p.filmStock = kStocks[0];
    s.frames.push_back(frame(p, 0, "portra_again"));
    all.push_back(std::move(s));
  }
  struct Drag {
    const char* key;
    void (*set)(EditParams&, float);
    float lo, hi;
  };
  const Drag drags[] = {{"film_shoot", [](EditParams& p, float v) { p.filmShoot = v; }, -1, 1},
                        {"film_print", [](EditParams& p, float v) { p.filmPrint = v; }, -1, 1},
                        {"film_black", [](EditParams& p, float v) { p.filmBlack = v; }, -1, 1},
                        {"film_latitude", [](EditParams& p, float v) { p.filmLatitude = v; }, -1, 1},
                        {"film_wb", [](EditParams& p, float v) { p.filmWb = v; }, -1, 1},
                        {"film_warmth", [](EditParams& p, float v) { p.filmWarmth = v; }, -30, 30},
                        {"film_tint", [](EditParams& p, float v) { p.filmTint = v; }, -30, 30},
                        {"exposure", [](EditParams& p, float v) { p.exposure = v; }, -1, 1}};
  for (const char* stock : {kStocks[0], kStocks[1]})
    for (const Drag& d : drags) {
      Scenario s;
      s.name = std::string("drag_") + d.key + (stock == kStocks[1] ? "_slide" : "");
      EditParams p = base();
      p.filmStock = stock;
      p.vignette = -15.f;
      s.frames.push_back(frame(p, 0, "start"));
      for (int i = 0; i < 6; ++i) {
        d.set(p, d.lo + (d.hi - d.lo) * float(i) / 5.f);
        s.frames.push_back(frame(p, DAPPLE_FRAME_INTERACTIVE, ("drag" + std::to_string(i)).c_str(), d.key));
      }
      s.frames.push_back(frame(p, 0, "settled"));
      d.set(p, d.lo + (d.hi - d.lo) * 0.37f);
      s.frames.push_back(frame(p, DAPPLE_FRAME_INTERACTIVE, "drag_b", d.key));
      s.frames.push_back(frame(p, 0, "settled_b"));
      all.push_back(std::move(s));
    }
  int bad = 0, n = 0;
  for (const Scenario& sc : all) {
    std::vector<GoldenHash> a, b;
    setEnv("DAPPLE_FILM_MATCH_UNCACHED", "1");
    runScenario(sc, 7, a);
    setEnv("DAPPLE_FILM_MATCH_UNCACHED", "");
    runScenario(sc, 7, b);
    for (std::size_t i = 0; i < sc.frames.size(); ++i) {
      if (sc.frames[i].flags & DAPPLE_FRAME_INTERACTIVE) continue;
      ++n;
      if (a[i].hash != b[i].hash || a[i].hash.rfind("ERROR", 0) == 0) {
        ++bad;
        std::printf("MISMATCH %s: uncached %s cached %s\n", a[i].name.c_str(), a[i].hash.c_str(), b[i].hash.c_str());
      }
    }
  }
  std::printf("seqcheck: %d settled frames in %zu sequences, %d mismatches\n", n, all.size(), bad);
  return bad ? 1 : 0;
}

// film pack: DAPPLE_FILM_DATA (a phone: the pushed folder holding dapple.dfp), else the source tree
static fs::path packPathFromEnv() {
  const char* e = std::getenv("DAPPLE_FILM_DATA");
  return (e && *e ? fs::path(e) : fs::path(DAPPLE_SOURCE_DIR) / "core" / "data" / "film") / "dapple.dfp";
}

int main(int argc, char** argv) {
  // DAPPLE_DETERMINISTIC=1 is pinned by tests/deterministic.h (included above): the golden hashes are exact frames
  if (argc >= 2 && std::string(argv[1]) == "seqcheck") {
    const std::string ps = (packPathFromEnv()).string();
    if (!fs::exists(ps) || dapple_film_load_pack(ps.c_str()) != DAPPLE_OK) return 77;
    return seqCheck();
  }
  if (argc >= 2 && std::string(argv[1]) == "selfcheck") {
    bool film = false;
    if (argc >= 3) {
      film = dapple_film_load_pack(argv[2]) == DAPPLE_OK;
    } else {
      const std::string ps = (packPathFromEnv()).string();
      film = fs::exists(ps) && dapple_film_load_pack(ps.c_str()) == DAPPLE_OK;
    }
    if (!film) std::fputs("note: film pack not loaded, film scenarios skipped\n", stderr);
    return selfcheck(film);
  }
  if (argc >= 4 && std::string(argv[1]) == "diff") {  // diff <dirA> <dirB>: mean / max display-level difference per dumped frame (DAPPLE_GOLDEN_DUMP)
    int changed = 0;
    for (const auto& e : fs::directory_iterator(argv[2])) {
      const fs::path b = fs::path(argv[3]) / e.path().filename();
      if (e.path().extension() != ".rgba" || !fs::exists(b)) continue;
      std::ifstream fa(e.path(), std::ios::binary), fb(b, std::ios::binary);
      std::vector<unsigned char> da((std::istreambuf_iterator<char>(fa)), {}), db((std::istreambuf_iterator<char>(fb)), {});
      if (da.size() != db.size() || da.size() < 8) {
        std::printf("%-40s size differs\n", e.path().stem().string().c_str());
        ++changed;
        continue;
      }
      double sum = 0;
      int mx = 0;
      std::size_t n = 0, nd = 0;
      for (std::size_t i = 8; i < da.size(); ++i) {
        if ((i - 8) % 4 == 3) continue;
        const int d = std::abs(int(da[i]) - int(db[i]));
        sum += d, mx = std::max(mx, d), ++n, nd += d != 0;
      }
      if (nd) {
        ++changed;
        std::printf("%-40s mean %.4f  max %d  differing samples %zu of %zu\n", e.path().stem().string().c_str(), sum / double(n), mx, nd, n);
      }
    }
    std::printf("%d frame(s) differ\n", changed);
    return 0;
  }
  if (argc < 3) {
    std::fputs("usage: dapple_golden record|verify <corpus.txt> [full] | selfcheck [film.dfp] | seqcheck | diff <dirA> <dirB>\n", stderr);
    return 2;
  }
  const std::string cmd = argv[1], file = argv[2];
  const fs::path pack = packPathFromEnv();
  bool haveFilm = false;
  if (fs::exists(pack)) {
    const std::string ps = pack.string();
    haveFilm = dapple_film_load_pack(ps.c_str()) == DAPPLE_OK;
  }
  if (!haveFilm) std::fputs("warning: film pack not loaded, film scenarios skipped\n", stderr);

  if (cmd == "record") {
    const auto r1 = runAll(haveFilm);
    const auto r2 = runAll(haveFilm);  // a second run in a fresh state must agree (determinism of the corpus itself)
    int bad = 0;
    for (std::size_t i = 0; i < r1.size(); ++i)
      if (r1[i].hash != r2[i].hash) {
        std::printf("NONDETERMINISTIC %s: %s vs %s\n", r1[i].name.c_str(), r1[i].hash.c_str(), r2[i].hash.c_str());
        ++bad;
      }
    if (bad) return 1;
    std::ofstream f(file);
    f << "# dapple golden corpus (docs/engine/pipeline-architecture.md 10.1). First recorded from the old renderer, which the engine reproduced bit for bit.\n";
    f << "# platform " << platformTag() << (haveFilm ? " film=1" : " film=0") << "\n";
    for (const GoldenHash& r : r1) f << r.name << " " << r.hash << "\n";
    std::printf("recorded %zu hashes to %s (%s)\n", r1.size(), file.c_str(), platformTag().c_str());
    return 0;
  }
  if (cmd == "verify") {
    std::map<std::string, std::string> want;
    std::string platform;
    {
      std::ifstream f(file);
      std::string line;
      while (std::getline(f, line)) {
        if (line.rfind("# platform ", 0) == 0) platform = line.substr(11);
        if (line.empty() || line[0] == '#') continue;
        const auto sp = line.find(' ');
        want[line.substr(0, sp)] = line.substr(sp + 1);
      }
    }
    if (want.empty()) {
      std::fprintf(stderr, "corpus %s is empty or missing\n", file.c_str());
      return 1;
    }
    const std::string have = platformTag() + (haveFilm ? " film=1" : " film=0");
    if (platform != have) {
      std::printf("corpus recorded on '%s', this machine is '%s': skipped\n", platform.c_str(), have.c_str());
      return 77;
    }
    int failures = 0;
    for (const std::string m : {"full"}) {  // the mode words of the old command line (off | full) are accepted and ignored: one renderer
      const auto r = runAll(haveFilm);
      int bad = 0;
      for (const GoldenHash& x : r) {
        const auto it = want.find(x.name);
        if (it == want.end()) {
          std::printf("[%s] NEW (not in corpus) %s %s\n", m.c_str(), x.name.c_str(), x.hash.c_str());
          ++bad;
        } else if (it->second != x.hash) {
          std::printf("[%s] MISMATCH %s: got %s want %s\n", m.c_str(), x.name.c_str(), x.hash.c_str(), it->second.c_str());
          ++bad;
        }
      }
      if (r.size() != want.size()) {
        std::printf("[%s] frame count %zu vs corpus %zu\n", m.c_str(), r.size(), want.size());
        ++bad;
      }
      std::printf("[%s] %zu frames, %d mismatches  %s\n", m.c_str(), r.size(), bad, dapple_engine_info_json());
      if (std::getenv("DAPPLE_GOLDEN_TRACE")) {  // per-frame bake classification, to diff the modes against each other
        std::string seq;
        for (const GoldenHash& x : r) seq += x.name + " " + x.bake + "\n";
        std::ofstream("golden_trace_" + m + ".txt") << seq;
      }
      failures += bad;
    }
    return failures ? 1 : 0;
  }
  return 2;
}
