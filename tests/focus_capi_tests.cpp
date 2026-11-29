#include "capi_frame.h"
// Public-API-only Android regression runner. No owner photographs are read or changed.
// argv[1] is a scratch output directory; fixtures are synthetic RGB PNGs.
// Build with NDK clang++ -std=c++17 -Icore/include -Ithird_party/stb ... -ldapple -lc++_shared.
#include "dapple/dapple_c.h"
#define STB_IMAGE_WRITE_IMPLEMENTATION
#include <stb_image_write.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <functional>
#include <memory>
#include <random>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

namespace fs = std::filesystem;
namespace {
using Session = std::unique_ptr<DappleSession, decltype(&dapple_session_close)>;
constexpr int W = 384, H = 256;
constexpr const char* Neutral = "{\"look\":\"std\",\"lookStrength\":0,\"toneStrength\":0}";

void require(bool condition, const std::string& why) {
  if (!condition) throw std::runtime_error(why);
}
std::string error() { return dapple_last_error() ? dapple_last_error() : "(no error)"; }

std::vector<uint8_t> checker(int w, int h) {
  std::vector<uint8_t> out(std::size_t(w) * h * 3);
  for (int y = 0; y < h; ++y) for (int x = 0; x < w; ++x) {
    const uint8_t v = ((x / 8 + y / 8) & 1) ? 210 : 40;
    for (int c = 0; c < 3; ++c) out[(std::size_t(y) * w + x) * 3 + c] = v;
  }
  return out;
}
std::vector<uint8_t> blurred(const std::vector<uint8_t>& input, int w, int h) {
  constexpr int radius = 5;
  std::vector<float> horizontal(input.size());
  std::vector<uint8_t> out(input.size());
  for (int y = 0; y < h; ++y) for (int x = 0; x < w; ++x) for (int c = 0; c < 3; ++c) {
    float sum = 0;
    for (int d = -radius; d <= radius; ++d) sum += input[(std::size_t(y) * w + std::clamp(x + d, 0, w - 1)) * 3 + c];
    horizontal[(std::size_t(y) * w + x) * 3 + c] = sum / float(2 * radius + 1);
  }
  for (int y = 0; y < h; ++y) for (int x = 0; x < w; ++x) for (int c = 0; c < 3; ++c) {
    float sum = 0;
    for (int d = -radius; d <= radius; ++d) sum += horizontal[(std::size_t(std::clamp(y + d, 0, h - 1)) * w + x) * 3 + c];
    out[(std::size_t(y) * w + x) * 3 + c] = uint8_t(std::lround(sum / float(2 * radius + 1)));
  }
  return out;
}
void png(const fs::path& path, const std::vector<uint8_t>& data, int w, int h) {
  require(stbi_write_png(path.string().c_str(), w, h, 3, data.data(), w * 3) != 0, "could not write fixture " + path.string());
}

struct Progress {
  float last = -1;
  bool valid = true, cancel = false;
  int calls = 0;
  std::set<std::string> stages;
  float cancelAfter = -1, flagAfter = -1;
  volatile int32_t* flag = nullptr;
};
int32_t progress(float fraction, const char* stage, void* user) {
  auto& p = *static_cast<Progress*>(user);
  p.valid = p.valid && std::isfinite(fraction) && fraction >= 0 && fraction <= 1 && fraction + 1e-5f >= p.last;
  p.last = fraction;
  ++p.calls;
  p.stages.insert(stage ? stage : "");
  if (p.flag && p.flagAfter >= 0 && fraction >= p.flagAfter) *p.flag = 1;
  return p.cancel || (p.cancelAfter >= 0 && fraction >= p.cancelAfter) ? 1 : 0;
}

std::vector<uint8_t> nonperiodic(int w, int h) {
  std::mt19937 random(20261129);
  const int gridW = (w + 31) / 32, gridH = (h + 31) / 32;
  std::vector<float> cells(std::size_t(gridW) * gridH);
  for (auto& value : cells) value = float(random() % 1000) / 999.f;
  std::vector<uint8_t> out(std::size_t(w) * h * 3);
  for (int y = 0; y < h; ++y) for (int x = 0; x < w; ++x) {
    const double v = 70 + 100 * cells[std::size_t(y / 32) * gridW + x / 32] + (((x / 8 + y / 8) & 1) ? 22 : -22);
    for (int c = 0; c < 3; ++c) out[(std::size_t(y) * w + x) * 3 + c] = uint8_t(std::lround(v));
  }
  return out;
}
std::vector<uint8_t> breathing(const std::vector<uint8_t>& input, int w, int h) {
  std::vector<uint8_t> out(input.size(), 128);
  constexpr double scale = 1.015, dx = 3.25, dy = -2.5;
  const double cx = (w - 1) * .5, cy = (h - 1) * .5;
  for (int y = 0; y < h; ++y) for (int x = 0; x < w; ++x) {
    const double sx = (x - cx - dx) / scale + cx, sy = (y - cy - dy) / scale + cy;
    if (sx < 0 || sy < 0 || sx >= w - 1 || sy >= h - 1) continue;
    const int x0 = int(sx), y0 = int(sy);
    const double fx = sx - x0, fy = sy - y0;
    for (int c = 0; c < 3; ++c) {
      auto sample = [&](int px, int py) { return input[(std::size_t(py) * w + px) * 3 + c]; };
      const double top = sample(x0, y0) * (1 - fx) + sample(x0 + 1, y0) * fx;
      const double bottom = sample(x0, y0 + 1) * (1 - fx) + sample(x0 + 1, y0 + 1) * fx;
      out[(std::size_t(y) * w + x) * 3 + c] = uint8_t(std::lround(top * (1 - fy) + bottom * fy));
    }
  }
  return out;
}
Session focus(const std::vector<std::string>& files, const char* options, Progress* p = nullptr,
              const volatile int32_t* flag = nullptr, std::string* report = nullptr) {
  std::vector<const char*> paths;
  for (const auto& f : files) paths.push_back(f.c_str());
  char* json = nullptr;
  auto* result = dapple_session_open_merged(paths.data(), int32_t(paths.size()), "focus", options,
                                          p ? progress : nullptr, p, flag, &json);
  if (json) { if (report) *report = json; dapple_free_string(json); }
  return Session(result, dapple_session_close);
}
struct Pixels {
  int w = 0, h = 0;
  std::vector<uint8_t> rgba;
};
Pixels render(DappleSession* session) {
  DappleImage image{};
  const int status = dappleTestFrame(session, Neutral, nullptr, 0, &image);
  require(status == DAPPLE_OK && image.rgba && image.width > 0 && image.height > 0, "render failed: " + error());
  Pixels out{image.width, image.height, {}};
  out.rgba.assign(image.rgba, image.rgba + std::size_t(image.width) * image.height * 4);
  dapple_free_image(&image);
  for (std::size_t i = 3; i < out.rgba.size(); i += 4) require(out.rgba[i] == 255, "non-opaque/invalid rendered pixel");
  return out;
}
Pixels renderedFile(const fs::path& path) {
  Session session(dapple_session_open(path.string().c_str(), DAPPLE_QUALITY_FULL, 0), dapple_session_close);
  require(bool(session), "open fixture failed: " + error());
  return render(session.get());
}
double luminance(const Pixels& p, int x, int y) {
  const auto i = (std::size_t(y) * p.w + x) * 4;
  return .2126 * p.rgba[i] + .7152 * p.rgba[i + 1] + .0722 * p.rgba[i + 2];
}
double detail(const Pixels& p, int x0, int x1) {
  double sum = 0;
  int n = 0;
  for (int y = 24; y < p.h - 24; ++y) for (int x = x0; x < x1; ++x) {
    sum += std::abs(luminance(p, x, y) - luminance(p, x + 1, y));
    sum += std::abs(luminance(p, x, y) - luminance(p, x, y + 1));
    n += 2;
  }
  return sum / std::max(1, n);
}
double mae(const Pixels& a, const Pixels& b) {
  require(a.w == b.w && a.h == b.h, "canvas changed");
  double sum = 0;
  for (std::size_t i = 0; i < a.rgba.size(); ++i) if (i % 4 != 3) sum += std::abs(int(a.rgba[i]) - int(b.rgba[i]));
  return sum / double(a.w * a.h * 3);
}
void failure(Session& session, const char* context) {
  require(!session, std::string(context) + " unexpectedly succeeded");
  require(!error().empty(), std::string(context) + " gave no error");
}
}  // namespace

int main(int argc, char** argv) {
  if (argc != 2) { std::fprintf(stderr, "usage: %s SCRATCH_OUTPUT_DIRECTORY\n", argv[0]); return 2; }
  if (!dapple_merge_available()) {
    std::printf("SKIP focus: this build has no OpenCV\n");
    return 77;
  }
  const fs::path dir(argv[1]);
  fs::create_directories(dir);
  const auto sharp = checker(W, H), soft = blurred(sharp, W, H);
  auto a = sharp, b = sharp;
  for (int y = 0; y < H; ++y) for (int x = 0; x < W; ++x) for (int c = 0; c < 3; ++c) {
    const auto i = (std::size_t(y) * W + x) * 3 + c;
    if (x >= W / 2) a[i] = soft[i];
    else b[i] = soft[i];
  }
  const auto pa = dir / "focus-left.png", pb = dir / "focus-right.png", ps = dir / "focus-sharp-reference.png";
  const auto pu = dir / "focus-uniform.png", pi = dir / "focus-identical.png", pm = dir / "focus-mismatched.png";
  png(pa, a, W, H); png(pb, b, W, H); png(ps, sharp, W, H);
  png(pu, std::vector<uint8_t>(std::size_t(W) * H * 3, 128), W, H);
  png(pi, a, W, H); png(pm, checker(W - 16, H), W - 16, H);
  const std::vector<std::string> files{pa.string(), pb.string()};
  constexpr const char* Tripod = "{\"align\":false,\"base\":0,\"quality\":\"full\",\"longEdge\":0}";
  int passed = 0, failed = 0;
  auto run = [&](const char* name, const std::function<void()>& test) {
    try { test(); ++passed; std::printf("PASS focus.%s\n", name); }
    catch (const std::exception& e) { ++failed; std::fprintf(stderr, "FAIL focus.%s: %s\n", name, e.what()); }
    std::fflush(stdout); std::fflush(stderr);
  };
  run("complementary_focus_recovers_both_planes", [&] {
    Progress p;
    std::string report;
    auto merged = focus(files, Tripod, &p, nullptr, &report);
    require(bool(merged), "focus merge failed: " + error());
    const auto out = render(merged.get()), left = renderedFile(pa), right = renderedFile(pb), reference = renderedFile(ps);
    require(out.w == W && out.h == H, "focus must preserve the complete base canvas");
    for (int half = 0; half < 2; ++half) {
      const int x0 = half == 0 ? 24 : W / 2 + 24, x1 = half == 0 ? W / 2 - 24 : W - 24;
      const double recovered = detail(out, x0, x1), target = detail(reference, x0, x1);
      const double defocused = detail(half == 0 ? right : left, x0, x1);
      std::printf("METRIC focus.plane%d recovered=%.4f sharp=%.4f blurred=%.4f\n", half, recovered, target, defocused);
      require(recovered > defocused * 1.8, "focus plane did not recover detail over its blurred input");
      require(recovered >= target * .78, "result is not close to sharp source (an average/HDR blend is insufficient)");
    }
    require(p.valid && p.calls > 0 && p.last >= .999f, "progress must be monotonic, finite and finish at one");
    for (const char* stage : {"load", "merge", "blend", "done"}) require(p.stages.count(stage) != 0, std::string("missing progress stage ") + stage);
    require(report.find("\"focus\"") != std::string::npos, "report must identify focus, not HDR/panorama");
  });
  run("uniform_alignment_is_identity_without_dark_seams", [&] {
    auto merged = focus({pu.string(), pu.string()}, "{\"align\":true,\"base\":0}");
    require(bool(merged), "uniform focus merge failed: " + error());
    require(mae(render(merged.get()), renderedFile(pu)) <= 1.0, "uniform field changed brightness or gained seams");
  });
  run("identical_detail_preserves_base", [&] {
    auto merged = focus({pa.string(), pi.string()}, "{\"align\":true,\"base\":0}");
    require(bool(merged), "identical focus merge failed: " + error());
    require(mae(render(merged.get()), renderedFile(pa)) <= 1.0, "identical frames must not raise noise or alter pixels");
  });
  run("preview_size_is_explicit_and_preserves_aspect", [&] {
    auto merged = focus(files, "{\"align\":false,\"base\":0,\"quality\":\"preview\",\"longEdge\":192}");
    require(bool(merged), "preview focus merge failed: " + error());
    const auto out = render(merged.get());
    require(out.w == 192 && out.h == 128, "preview cap changed aspect or ignored longEdge");
  });
  run("invalid_inputs_dimensions_base_and_missing_files_fail", [&] {
    auto none = focus({}, Tripod); failure(none, "zero inputs");
    auto one = focus({pa.string()}, Tripod); failure(one, "one input");
    auto different = focus({pa.string(), pm.string()}, Tripod); failure(different, "different dimensions");
    auto missing = focus({pa.string(), (dir / "does-not-exist.png").string()}, Tripod); failure(missing, "missing file");
    auto badBase = focus(files, "{\"base\":99,\"align\":false}"); failure(badBase, "invalid base");
  });
  run("cancel_flag_is_respected", [&] {
    volatile int32_t cancel = 1;
    auto merged = focus(files, Tripod, nullptr, &cancel);
    failure(merged, "cancel flag");
    require(error().find("cancel") != std::string::npos, "cancel flag must report cancellation: " + error());
  });
  run("progress_callback_can_cancel", [&] {
    Progress p; p.cancel = true;
    auto merged = focus(files, Tripod, &p);
    failure(merged, "callback cancellation");
    require(p.calls > 0 && error().find("cancel") != std::string::npos, "callback cancellation not honored: " + error());
  });
  run("linear_dng_round_trip_reopens_and_renders", [&] {
    auto merged = focus(files, Tripod);
    require(bool(merged), "focus merge failed: " + error());
    const auto dng = dir / "focus-complementary-result.dng";
    require(dapple_session_save_linear(merged.get(), dng.string().c_str(), "dng") == DAPPLE_OK, "DNG save failed: " + error());
    require(fs::exists(dng) && fs::file_size(dng) > 1024, "DNG is missing or empty");
    const auto out = renderedFile(dng);
    require(out.w == W && out.h == H, "DNG reopened with a different canvas");
    require(detail(out, 24, W / 2 - 24) > 1 && detail(out, W / 2 + 24, W - 24) > 1, "DNG lost either recovered focus plane");
  });
  run("real_affine_alignment_handles_translation_and_focus_breathing", [&] {
    const auto target = nonperiodic(W, H), defocused = blurred(target, W, H);
    auto first = target, second = target;
    for (int y = 0; y < H; ++y) for (int x = 0; x < W; ++x) for (int c = 0; c < 3; ++c) {
      const auto index = (std::size_t(y) * W + x) * 3 + c;
      if (x >= W / 2) first[index] = defocused[index]; else second[index] = defocused[index];
    }
    const auto p0 = dir / "focus-affine-base.png", p1 = dir / "focus-affine-breathing.png", pt = dir / "focus-affine-reference.png";
    png(p0, first, W, H); png(p1, breathing(second, W, H), W, H); png(pt, target, W, H);
    std::string report;
    auto merged = focus({p0.string(), p1.string()}, "{\"base\":0,\"align\":true}", nullptr, nullptr, &report);
    require(bool(merged), "real affine focus alignment failed: " + error());
    require(report.find("\"aligned\":true") != std::string::npos, "fixture did not exercise a real non-identity affine warp");
    const auto out = render(merged.get()), reference = renderedFile(pt), base = renderedFile(p0);
    require(out.w == W && out.h == H, "affine merge cropped the base canvas");
    const double recovered = detail(out, W / 2 + 24, W - 24), sharpDetail = detail(reference, W / 2 + 24, W - 24);
    const double blurredDetail = detail(base, W / 2 + 24, W - 24);
    std::printf("METRIC focus.affine recovered=%.4f sharp=%.4f blurred=%.4f\n", recovered, sharpDetail, blurredDetail);
    require(recovered > blurredDetail * 1.8 && recovered >= sharpDetail * .70, "aligned frame did not recover its focus plane");
    for (int y = 16; y < H - 16; ++y)
      require(luminance(out, W - 1, y) >= luminance(base, W - 1, y) - 20, "invalid warp edge gained a dark halo instead of base fill");
  });
  run("low_contrast_focus_is_not_overridden_by_base_weight_floor", [&] {
    auto target = sharp;
    for (auto& value : target) value = value > 100 ? 120 : 112;
    const auto defocused = blurred(target, W, H);
    auto first = target, second = target;
    for (int y = 0; y < H; ++y) for (int x = 0; x < W; ++x) for (int c = 0; c < 3; ++c) {
      const auto index = (std::size_t(y) * W + x) * 3 + c;
      if (x >= W / 2) first[index] = defocused[index]; else second[index] = defocused[index];
    }
    const auto p0 = dir / "focus-low-base.png", p1 = dir / "focus-low-other.png", pt = dir / "focus-low-reference.png";
    png(p0, first, W, H); png(p1, second, W, H); png(pt, target, W, H);
    auto merged = focus({p0.string(), p1.string()}, Tripod);
    require(bool(merged), "low contrast focus merge failed: " + error());
    const auto out = render(merged.get()), reference = renderedFile(pt), base = renderedFile(p0);
    const double recovered = detail(out, W / 2 + 24, W - 24), sharpDetail = detail(reference, W / 2 + 24, W - 24);
    const double blurredDetail = detail(base, W / 2 + 24, W - 24);
    std::printf("METRIC focus.lowcontrast recovered=%.4f sharp=%.4f blurred=%.4f\n", recovered, sharpDetail, blurredDetail);
    require(recovered > blurredDetail * 1.8 && recovered >= sharpDetail * .78, "base floor dominated a low contrast sharp plane");
  });
  run("alignment_failure_explains_tripod_recovery", [&] {
    auto merged = focus({pa.string(), pu.string()}, "{\"base\":0,\"align\":true}");
    failure(merged, "unregisterable structure/flat pair");
    require(error().find("align") != std::string::npos && error().find("tripod") != std::string::npos,
      "alignment failure did not explain recovery: " + error());
  });
  run("cancellation_between_load_and_blend_preserves_cancel_semantics", [&] {
    for (const float at : {.2f, .87f}) {
      Progress p; p.cancelAfter = at;
      auto merged = focus(files, Tripod, &p);
      failure(merged, "mid-stage callback cancellation");
      require(error() == "cancelled" && p.last >= at, "mid-stage callback cancellation lost its identity: " + error());
    }
    volatile int32_t flag = 0;
    Progress p; p.flag = &flag; p.flagAfter = .2f;
    auto merged = focus(files, Tripod, &p, &flag);
    failure(merged, "mid-stage flag cancellation");
    require(flag == 1 && error() == "cancelled", "mid-stage cancel flag was ignored: " + error());
  });
  std::printf("FOCUS_CAPI RESULT passed=%d failed=%d output=%s\n", passed, failed, dir.string().c_str());
  return failed ? 1 : 0;
}
