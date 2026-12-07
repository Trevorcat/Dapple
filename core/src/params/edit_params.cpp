#include "dapple/edit_params.h"

#include <cmath>
#include <cstdio>
#include <sstream>

#include "dapple/look.h"
#include "edit_params_fields.h"

namespace dapple {

namespace {

std::string num(double v) {
  char buf[40];
  std::snprintf(buf, sizeof buf, "%.9g", v);
  return buf;
}

std::string escape(const std::string& s) {
  std::string out;
  for (char c : s) {
    if (c == '"' || c == '\\') {
      out += '\\';
      out += c;
    } else if (static_cast<unsigned char>(c) < 0x20) {
      char buf[8];
      std::snprintf(buf, sizeof buf, "\\u%04x", static_cast<unsigned>(static_cast<unsigned char>(c)));
      out += buf;
    } else {
      out += c;
    }
  }
  return out;
}

void writeCurve(std::ostringstream& o, const char* key, const std::vector<CurvePoint>& c) {
  o << ",\n  \"" << key << "\": [";
  for (std::size_t i = 0; i < c.size(); ++i) o << (i ? ", " : "") << "[" << num(c[i].first) << ", " << num(c[i].second) << "]";
  o << "]";
}

bool validCrop(const std::string& c) {
  return c == "orig" || c == "1:1" || c == "4:5" || c == "3:4" || c == "16:9" || c == "9:16";
}

}  // namespace

void EditParams::clamp() {
  for (const ParamField& f : paramFields()) {
    float& v = f.ref(*this);
    if (!std::isfinite(v)) v = f.def;
    v = std::fmin(std::fmax(v, f.lo), f.hi);
  }
  auto fix = [](float& v, float lo, float hi, float def) {
    if (!std::isfinite(v)) v = def;
    v = std::fmin(std::fmax(v, lo), hi);
  };
  fix(parametricShadowSplit, 0.f, 100.f, 25.f);
  fix(parametricMidtoneSplit, 0.f, 100.f, 50.f);
  fix(parametricHighlightSplit, 0.f, 100.f, 75.f);
  fix(paletteX, 0.04f, 0.96f, 0.5f);
  fix(paletteY, 0.04f, 0.96f, 0.5f);
  if (!validCrop(crop)) crop = "orig";
  if (lookIndex(look) < 0) look = "std";
  if (filmStock.size() > 64 || filmStock == "none") filmStock.clear();
  if (filmPaper.size() > 64) filmPaper.clear();
  if (filmScanner != "frontier" && filmScanner != "noritsu" && filmScanner != "neutral") filmScanner.clear();
  rotate = ((rotate % 360) + 360) % 360;
  rotate = (rotate + 45) / 90 * 90 % 360;
  clampLocal(local);
  clampReshape(reshape);
}

EditParams& EditParams::operator+=(const EditParams& d) {
  static const EditParams def;
  for (const ParamField& f : paramFields()) {
    float& v = f.ref(*this);
    const float dv = f.ref(d);
    if (f.additive) {
      v += dv - f.def;
    } else if (dv != f.def) {
      v = dv;
    }
  }
  if (!d.toneTarget.empty()) toneTarget = d.toneTarget;
  if (!d.toneCurve.empty()) toneCurve = d.toneCurve;
  if (!d.toneCurveRed.empty()) toneCurveRed = d.toneCurveRed;
  if (!d.toneCurveGreen.empty()) toneCurveGreen = d.toneCurveGreen;
  if (!d.toneCurveBlue.empty()) toneCurveBlue = d.toneCurveBlue;
  if (!d.lutPath.empty()) {
    lutPath = d.lutPath;
    lutAmount = d.lutAmount;
  }
  if (d.crop != def.crop) crop = d.crop;
  rotate = (rotate + d.rotate) % 360;
  flip = flip != d.flip;
  if (d.look != def.look) look = d.look;
  if (!d.filmStock.empty()) filmStock = d.filmStock;
  if (!d.filmPaper.empty()) filmPaper = d.filmPaper;
  if (!d.filmScanner.empty()) filmScanner = d.filmScanner;
  if (d.hasPalette) {
    hasPalette = true;
    paletteX = d.paletteX;
    paletteY = d.paletteY;
  }
  if (!d.local.empty()) {  // both sets apply: the delta's adjustments follow this edit's own
    local.insert(local.end(), d.local.begin(), d.local.end());
    clampLocal(local);
  }
  if (!d.reshape.empty()) reshape = d.reshape;  // a reshaping is per photo: the delta's wins
  return *this;
}


namespace {

std::string writeJson(const EditParams& p, bool diffOnly) {
  static const EditParams def;
  std::ostringstream o;
  o << "{";
  bool first = true;
  auto sep = [&] {
    o << (first ? "\n  " : ",\n  ");
    first = false;
  };
  for (const ParamField& f : paramFields()) {
    const float v = f.ref(p);
    if (diffOnly && v == f.def) continue;
    sep();
    o << "\"" << f.key << "\": " << num(double(v) * double(f.scale));
  }
  if (!diffOnly || p.crop != def.crop) { sep(); o << "\"crop\": \"" << escape(p.crop) << "\""; }
  if (!diffOnly || p.rotate != def.rotate) { sep(); o << "\"rot\": " << p.rotate; }
  if (!diffOnly || p.flip != def.flip) { sep(); o << "\"flip\": " << (p.flip ? "true" : "false"); }
  if (!diffOnly || p.look != def.look) { sep(); o << "\"look\": \"" << escape(p.look) << "\""; }
  if (!diffOnly || !p.filmStock.empty()) { sep(); o << "\"film\": \"" << escape(p.filmStock) << "\""; }
  if (!diffOnly || !p.filmPaper.empty()) { sep(); o << "\"film_paper\": \"" << escape(p.filmPaper) << "\""; }
  if (!diffOnly || !p.filmScanner.empty()) { sep(); o << "\"film_scanner\": \"" << escape(p.filmScanner) << "\""; }
  if (p.hasPalette) { sep(); o << "\"palette\": {\"x\": " << num(p.paletteX) << ", \"y\": " << num(p.paletteY) << "}"; }
  if (!diffOnly || !p.toneTarget.empty()) { sep(); o << "\"toneTarget\": \"" << escape(p.toneTarget) << "\""; }
  if (!diffOnly || !p.lutPath.empty()) { sep(); o << "\"lut\": \"" << escape(p.lutPath) << "\""; }
  if (!diffOnly || p.parametricShadowSplit != 25.f || p.parametricMidtoneSplit != 50.f ||
      p.parametricHighlightSplit != 75.f) {
    sep();
    o << "\"cv_splits\": [" << num(p.parametricShadowSplit) << ", " << num(p.parametricMidtoneSplit) << ", "
      << num(p.parametricHighlightSplit) << "]";
  }
  std::ostringstream curves;
  if (!diffOnly || !p.toneCurve.empty()) writeCurve(curves, "toneCurve", p.toneCurve);
  if (!diffOnly || !p.toneCurveRed.empty()) writeCurve(curves, "toneCurveRed", p.toneCurveRed);
  if (!diffOnly || !p.toneCurveGreen.empty()) writeCurve(curves, "toneCurveGreen", p.toneCurveGreen);
  if (!diffOnly || !p.toneCurveBlue.empty()) writeCurve(curves, "toneCurveBlue", p.toneCurveBlue);
  std::string cs = curves.str();
  if (first && !cs.empty()) cs.erase(0, 1);  // leading comma
  o << cs;
  if (!p.local.empty()) {
    o << ((first && cs.empty()) ? "\n  " : ",\n  ");
    o << "\"local\": " << localToJson(p.local);
  }
  if (!p.reshape.empty()) {
    o << ((first && cs.empty() && p.local.empty()) ? "\n  " : ",\n  ");
    o << "\"reshape\": " << reshapeToJson(p.reshape);
  }
  o << "\n}\n";
  return o.str();
}

}  // namespace

std::string toJson(const EditParams& p) {
  EditParams c = p;
  c.clamp();
  return writeJson(c, false);
}

std::string toJsonDiff(const EditParams& p) {
  EditParams c = p;
  c.clamp();
  return writeJson(c, true);
}

}  // namespace dapple
