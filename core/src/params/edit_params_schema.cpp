// Shared native field registry and schema. Kept dependency-free so host Flutter contract
// checks compile the same implementation as the full engine.
#include "dapple/edit_params.h"

#include <cstdio>
#include <sstream>

#include "edit_params_fields.h"

namespace dapple {

namespace {
std::string num(double v) {
  char buf[40];
  std::snprintf(buf, sizeof buf, "%.9g", v);
  return buf;
}
}  // namespace

const char* hslBandName(int band) {
  static const char* kNames[] = {"red", "orange", "yellow", "green", "aqua", "blue", "purple", "magenta"};
  return band >= 0 && band < kHslBandCount ? kNames[band] : "?";
}

const std::vector<ParamField>& paramFields() {
  static const std::vector<ParamField> table = [] {
    std::vector<ParamField> t;
    static const EditParams d;  // defaults, and the base for offsets
    auto add = [&]<typename T>(std::string key, T&& member, float lo, float hi, const char* group, float scale = 1.f,
                               bool additive = true) {
      // Reject implicit conversions / temporaries: their address is not inside `d` and would
      // register a byte offset into an unrelated stack slot.
      static_assert(std::is_same_v<std::remove_cvref_t<T>, float>,
                    "EditParams param registration accepts float members only");
      static_assert(std::is_lvalue_reference_v<T&&>,
                    "EditParams param registration needs an lvalue member, not a temporary");
      t.push_back({std::move(key),
                   std::size_t(reinterpret_cast<const char*>(&member) - reinterpret_cast<const char*>(&d)), member, lo,
                   hi, scale, group, additive});
    };
    add("exposure", d.exposure, -5.f, 5.f, "light", 20.f);
    add("contrast", d.contrast, -100.f, 100.f, "light");
    add("hdr", d.hdr, 0.f, 100.f, "light");
    add("highlights", d.highlights, -100.f, 100.f, "light");
    add("shadows", d.shadows, -100.f, 100.f, "light");
    add("whites", d.whites, -100.f, 100.f, "light");
    add("blacks", d.blacks, -100.f, 100.f, "light");
    add("temp", d.temperature, -100.f, 100.f, "color");
    add("tint", d.tint, -100.f, 100.f, "color");
    add("vibrance", d.vibrance, -100.f, 100.f, "color");
    add("saturation", d.saturation, -100.f, 100.f, "color");
    for (int i = 0; i < kHslBandCount; ++i) {
      const std::string b = std::string("hsl_") + hslBandName(i) + "_";
      add(b + "h", d.hsl[i].hue, -100.f, 100.f, "color");
      add(b + "s", d.hsl[i].saturation, -100.f, 100.f, "color");
      add(b + "l", d.hsl[i].luminance, -100.f, 100.f, "color");
    }
    add("cv_rgb_H", d.parametricHighlights, -100.f, 100.f, "curves");
    add("cv_rgb_L", d.parametricLights, -100.f, 100.f, "curves");
    add("cv_rgb_D", d.parametricDarks, -100.f, 100.f, "curves");
    add("cv_rgb_S", d.parametricShadows, -100.f, 100.f, "curves");
    static const char* kCh[3] = {"r", "g", "b"};
    // channelParametric[ch] = {shadows, darks, lights, highlights}
    static const char* kZone[4] = {"S", "D", "L", "H"};
    for (int c = 0; c < 3; ++c)
      for (int z = 3; z >= 0; --z)
        add(std::string("cv_") + kCh[c] + "_" + kZone[z], d.channelParametric[c][z], -100.f, 100.f, "curves");
    add("clarity", d.clarity, -100.f, 100.f, "effects");
    add("texture", d.texture, -100.f, 100.f, "effects");
    add("dehaze", d.dehaze, -100.f, 100.f, "effects");
    add("vignette", d.vignette, -100.f, 100.f, "effects");
    add("grain", d.grain, 0.f, 100.f, "effects");
    add("sharpen", d.sharpen, 0.f, 150.f, "detail");
    add("sharpRadius", d.sharpRadius, 5.f, 30.f, "detail", 1.f, false);
    add("nrLuma", d.nrLuma, 0.f, 100.f, "detail");
    add("nrColor", d.nrColor, 0.f, 100.f, "detail");
    auto grade = [&](const char* zone, const ToneZoneGrade& g) {
      const std::string b = std::string("gr_") + zone + "_";
      add(b + "h", g.hue, 0.f, 360.f, "grading", 1.f, false);
      add(b + "s", g.saturation, 0.f, 100.f, "grading");
      add(b + "l", g.luminance, -100.f, 100.f, "grading");
    };
    grade("shadows", d.gradeShadows);
    grade("mid", d.gradeMidtones);
    grade("highlights", d.gradeHighlights);
    grade("global", d.gradeGlobal);
    add("gr_blend", d.gradeBlend, 0.f, 100.f, "grading", 1.f, false);
    add("gr_balance", d.gradeBalance, -100.f, 100.f, "grading");
    add("straighten", d.straighten, -45.f, 45.f, "crop");
    add("lookStrength", d.lookStrength, 0.f, 100.f, "look", 1.f, false);
    add("toneStrength", d.toneStrength, 0.f, 100.f, "tone");
    add("lutAmount", d.lutAmount, 0.f, 100.f, "lut", 1.f, false);
    add("film_strength", d.filmStrength, 0.f, 100.f, "film", 1.f, false);
    add("film_exp", d.filmExposure, -3.f, 3.f, "film", 20.f);
    add("film_warmth", d.filmWarmth, -100.f, 100.f, "film");
    add("film_tint", d.filmTint, -100.f, 100.f, "film");
    add("film_scan_sat", d.filmScanSat, -1.f, 1.f, "film", 1.f);
    add("film_grain", d.filmGrain, 0.f, 200.f, "film", 1.f, false);
    add("film_halation", d.filmHalation, 0.f, 200.f, "film", 1.f, false);
    add("film_shoot", d.filmShoot, -1.f, 1.f, "film", 1.f);
    add("film_print", d.filmPrint, -1.f, 1.f, "film", 1.f);
    add("film_black", d.filmBlack, -1.f, 1.f, "film", 1.f);
    add("film_latitude", d.filmLatitude, -1.f, 1.f, "film", 1.f);
    add("film_wb", d.filmWb, -1.f, 1.f, "film", 1.f);
    add("film_skin", d.filmSkin, 0.f, 1.f, "film", 1.f, false);
    return t;
  }();
  return table;
}

std::string paramsSchemaJson() {
  std::ostringstream o;
  o << "{\"sliders\":[";
  bool first = true;
  for (const ParamField& f : paramFields()) {
    o << (first ? "" : ",") << "{\"key\":\"" << f.key << "\",\"min\":" << num(double(f.lo) * f.scale)
      << ",\"max\":" << num(double(f.hi) * f.scale) << ",\"default\":" << num(double(f.def) * f.scale)
      << ",\"group\":\"" << f.group << "\"}";
    first = false;
  }
  o << "],\"crop\":{\"values\":[\"orig\",\"1:1\",\"4:5\",\"3:4\",\"16:9\",\"9:16\"],\"default\":\"orig\"},"
       "\"rot\":{\"values\":[0,90,180,270],\"default\":0},\"flip\":{\"default\":false},"
       "\"palette\":{\"min\":0.04,\"max\":0.96},\"look\":{\"default\":\"std\"},"
       "\"film\":{\"default\":\"\"},\"film_paper\":{\"default\":\"\"},\"film_scanner\":{\"default\":\"\",\"values\":[\"frontier\",\"noritsu\",\"neutral\"]}}";
  return o.str();
}

}  // namespace dapple
