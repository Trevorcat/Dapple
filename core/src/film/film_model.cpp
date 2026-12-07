// Double-precision film model: filming exposure (raw LUT), density curves + DIR couplers, enlarger,
// paper, scan and output gamut compression, plus the bake of all parameter-only work into the float
// tables used by the run kernels. This file is also the test oracle ("direct evaluation").
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "dapple/illuminant.h"
#include "film_internal.h"
#include "src/support/parallel.h"

namespace dapple::film::detail {

namespace {

// Paper-to-screen mapping at film_black 0 (docs/engine/pipeline-architecture.md, film exposure): the black is a scanned negative's, not the
// paper's true Dmax. A toe lifts every channel by kToeLift (relative luminance, about 4 / 255 code) fading out over kToeWidth, monotone, so the
// deepest shadows keep separation and land above display black; a highlight shoulder rolls off the luminance above kShoulderKnee.
constexpr double kFilmToeLift = 0.004, kFilmToeWidth = 0.02, kFilmShoulderKnee = 0.25, kFilmShoulderStrength = 1.0;
constexpr double kLog2_10 = 3.32192809488736234787;

// Lab scanner (Frontier / Noritsu like) for a colour negative with no print. Narrow-band RGB channels, a flat lamp, and the scanner's default
// tone curve: a gentle S around mid-grey (log contrast kScanContrast) with a long soft shoulder (white asymptote kScanWhite, sharpness kScanShoulderK).
constexpr double kScanMidGrey = 0.184;
constexpr double kScanContrast = 1.12, kScanWhite = 1.0, kScanShoulderK = 1.5;
constexpr double kScanFitEv = 1.0;     // slope fit window around the grey, stops
constexpr double kScanRampEv = 10.0;   // grey ramp for the neutral balance: +-stops, quarter-stop steps

inline double scanTone(double x) {
  if (x < 0) return -scanTone(-x);
  if (x <= 0) return 0;
  const double p = kScanMidGrey * std::pow(x / kScanMidGrey, kScanContrast);
  return p / std::pow(1.0 + std::pow(p / kScanWhite, kScanShoulderK), 1.0 / kScanShoulderK);
}
// The scanner's tone on luminance, RGB ratios kept (Y of the scanner RGB with the weights of scanChartGoal), then a hue preserving gamut step: where
// the largest channel would pass kScanGamutKnee the colour is blended toward the grey of the same luminance (smooth knee, asymptote
// kScanGamutWhite), so nothing is clipped with a hue twist and the per channel shoulder no longer desaturates the bright colours.
// The asymptote is above the display white on purpose: the 33^3 table interpolates in film density, where the largest channel grows exponentially, and
// a knee only 0.2 wide (asymptote 1.0) has a curvature the table cannot follow (baked vs direct 0.106 dE2000 on portra_400 + none); the width of 0.45
// keeps it at 0.09. What is left above 1 is brought in by the CAM16 output compression that follows (hue preserving as well).
constexpr double kScanGamutKnee = 0.8, kScanGamutWhite = 1.25;
inline void scanToneRgb(double r[3]) {
  const double y = 0.2126 * r[0] + 0.7152 * r[1] + 0.0722 * r[2];
  if (!(y > 1e-9)) {  // black / negative luminance: the odd per channel curve (all channels are tiny there)
    for (int c = 0; c < 3; ++c) r[c] = scanTone(r[c]);
    return;
  }
  const double yt = scanTone(y), s = yt / y;
  for (int c = 0; c < 3; ++c) r[c] *= s;
  const double m = std::max(r[0], std::max(r[1], r[2]));
  if (m <= kScanGamutKnee || m - yt < 1e-9) return;
  const double t = kScanGamutKnee, l = kScanGamutWhite, n = (m - t) / (l - t);
  const double mt = std::max(t + (l - t) * n / std::sqrt(1.0 + n * n), yt + 1e-6);  // knee(m, t, l, 2), never below the grey
  const double k = std::min((mt - yt) / (m - yt), 1.0);
  for (int c = 0; c < 3; ++c) r[c] = yt + (r[c] - yt) * k;
}
inline double pow10neg(double d) { return std::exp2(-d * kLog2_10); }
inline double nan0(float v) { return std::isnan(v) ? 0.0 : double(v); }

// Mitchell-Netravali B = C = 1/3 weights for taps ia-1 .. ia+2.
inline double mitK0(double t) { return ((7.0 * t - 12.0) * t * t + 16.0 / 3.0) / 6.0; }  // |t| < 1
inline double mitK1(double t) { return (((-7.0 / 3.0 * t + 12.0) * t - 20.0) * t + 32.0 / 3.0) / 6.0; }  // 1<=|t|<2
inline void mitchell(double f, double w[4]) {
  w[0] = mitK1(f + 1.0);
  w[1] = mitK0(f);
  w[2] = mitK0(1.0 - f);
  w[3] = mitK1(2.0 - f);
}

double knee(double x, double t, double l, double p) {
  if (x <= t) return x;
  const double s = l - t, n = (x - t) / s;
  return t + s * n / std::pow(1.0 + std::pow(n, p), 1.0 / p);
}


// ---- scanner rendering ("scanner profile"): the look of a lab scan on top of the neutral scan -------------------------------------------------------
// Popular film scans come from Fuji Frontier / Noritsu minilabs, whose rendering is part of the look: lifted blacks, a rolled-off top, cool shadows and warm
// highlights, olive greens, golden (Frontier) or pinker (Noritsu) skin, cyan-leaning skies, no neon. scannerRender() takes the linear RGB that scanToneRgb
// delivers (the neutral, correct scan) and applies it in four smooth steps; "neutral" skips the whole function (bit-exact with the plain scan). Every term is
// C1 (no thresholds), so the 33^3 table bakes it without banding and with the same baked-vs-direct accuracy as the plain scan.
//  1. highlight roll-off on the luminance, RGB ratios kept (hue preserving)
//  2. black lift: a grey veil that fades out over the shadows (a lab scan's black is not display black)
//  3. in Oklab: hue sectors (greens, skin, skies: hue rotation + chroma scale, ramped from 0 at neutral like scanCorrect), then split toning on L, then a
//     soft global chroma knee
constexpr double kScannerChromaRamp = 0.04;  // c0 of the sector ramp w = c^2 / (c^2 + c0^2), c = C / L (as scanCorrect: greys stay exactly grey, pastels move little)
constexpr double kScannerShadowIn0 = 0.15, kScannerShadowIn1 = 0.30;   // Oklab L where the shadow tint fades in (the lifted black L ~ 0.16 stays neutral, full by L* ~19)
constexpr double kScannerShadowOut0 = 0.42, kScannerShadowOut1 = 0.62;  // ... and out again (L* 20..35 full, mid grey (L 0.57) nearly untinted)
constexpr double kScannerHighIn0 = 0.62, kScannerHighIn1 = 0.85;        // Oklab L where the highlight tint fades in (L* 50 untinted, full by L* ~80)
constexpr double kScannerTintChroma = 0.02;       // tint strength falls as 1 / (1 + (C / this)^2): neutrals take it fully, saturated colours (skin) hardly
constexpr double kScannerChromaKnee = 0.19;       // global soft chroma knee: Oklab chroma above this is rolled off ...
constexpr double kScannerChromaWhite = 0.25;      // ... toward this asymptote (an sRGB primary is ~0.26..0.32): no neon after the pads push saturation
constexpr double kScannerHueDeg2Rad = 3.14159265358979323846 / 180.0;
struct ScannerSector {
  double hueDeg;    // centre, Oklab hue angle (red 29, yellow 110, green 142, cyan 195, blue 264)
  double kappa;     // concentration of the von Mises weight exp(kappa (cos(h - h0) - 1)): 10 is about +-22 degrees to half weight
  double dhDeg;     // hue rotation at the centre (positive = rising hue angle: red -> yellow -> green -> cyan)
  double lnChroma;  // ln of the chroma scale at the centre
};
struct ScannerProfile {
  double liftY, liftWidth;      // black lift: linear grey added at black, fading as exp(-Y / liftWidth)
  double hiKnee, hiWhite;       // highlight roll-off on the luminance: knee start and asymptote (the scan's white 1.0 lands at ~0.9; the display shoulder follows)
  double shadowA, shadowB;      // shadow tint (Oklab a, b offsets at full weight)
  double highA, highB;          // highlight tint
  ScannerSector greens, skin, sky;
};
// Frontier: black L* ~7, cool shadows (b* -3), warm highlights (b* +4.5), greens 8 deg toward olive and x0.85, skin 3 deg toward golden with a chroma pull-in
// (the warm highlights raise skin chroma, the sector takes it back), skies 4 deg toward cyan. Noritsu: black L* ~5, neutral shadows, pink-warm highlights, half
// the greens, skin 2.5 deg toward pink.
constexpr ScannerProfile kScannerProfiles[2] = {
    {0.0046, 0.030, 0.62, 0.95, -0.0025, -0.0085, 0.0000, 0.0115, {135.0, 10.0, -13.0, -0.19}, {58.0, 10.0, 5.8, -0.05}, {250.0, 8.0, -5.0, -0.06}},
    {0.0019, 0.025, 0.66, 0.96, 0.0, 0.0, 0.0040, 0.0050, {135.0, 10.0, -6.0, -0.08}, {58.0, 10.0, -4.2, -0.03}, {240.0, 10.0, 0.0, -0.04}}};
inline double smootherStep(double e0, double e1, double x) {
  const double t = std::clamp((x - e0) / (e1 - e0), 0.0, 1.0);
  return t * t * t * (t * (t * 6.0 - 15.0) + 10.0);
}
void scannerRender(int id, double r[3]) {
  const ScannerProfile& sp = kScannerProfiles[id];
  double y = 0.2126 * r[0] + 0.7152 * r[1] + 0.0722 * r[2];
  if (y > sp.hiKnee) {  // 1. roll-off, colour ratios kept
    const double s = knee(y, sp.hiKnee, sp.hiWhite, 2.0) / y;
    for (int c = 0; c < 3; ++c) r[c] *= s;
    y *= s;
  }
  const double lift = sp.liftY * std::exp(-std::max(y, 0.0) / sp.liftWidth);  // 2. black lift
  for (int c = 0; c < 3; ++c) r[c] += lift;
  const double l = std::cbrt(0.4122214708 * r[0] + 0.5363325363 * r[1] + 0.0514459929 * r[2]);  // 3. Oklab
  const double m = std::cbrt(0.2119034982 * r[0] + 0.6806995451 * r[1] + 0.1073969566 * r[2]);
  const double s = std::cbrt(0.0883024619 * r[0] + 0.2817188376 * r[1] + 0.6299787005 * r[2]);
  const double L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s;
  double a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s;
  double b = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s;
  double C = std::hypot(a, b);
  if (!(L > 1e-5)) return;
  if (C > 0) {  // hue sectors
    const double h = std::atan2(b, a), c = C / L, w = c * c / (c * c + kScannerChromaRamp * kScannerChromaRamp);
    double dh = 0, lk = 0;
    for (const ScannerSector* q : {&sp.greens, &sp.skin, &sp.sky}) {
      const double wq = std::exp(q->kappa * (std::cos(h - q->hueDeg * kScannerHueDeg2Rad) - 1.0));
      dh += wq * q->dhDeg;
      lk += wq * q->lnChroma;
    }
    const double hn = h + w * dh * kScannerHueDeg2Rad, Cn = C * std::exp(w * lk);
    a = Cn * std::cos(hn);
    b = Cn * std::sin(hn);
  }
  {  // split toning on lightness (the deepest black fades to neutral), weaker the more saturated the colour
    const double ws = smootherStep(kScannerShadowIn0, kScannerShadowIn1, L) * (1.0 - smootherStep(kScannerShadowOut0, kScannerShadowOut1, L));
    const double wh = smootherStep(kScannerHighIn0, kScannerHighIn1, L);
    const double fade = 1.0 / (1.0 + (C / kScannerTintChroma) * (C / kScannerTintChroma));
    a += fade * (ws * sp.shadowA + wh * sp.highA);
    b += fade * (ws * sp.shadowB + wh * sp.highB);
  }
  C = std::hypot(a, b);  // global chroma knee
  if (C > kScannerChromaKnee) {
    const double k = knee(C, kScannerChromaKnee, kScannerChromaWhite, 2.0) / C;
    a *= k;
    b *= k;
  }
  const double l3 = std::pow(L + 0.3963377774 * a + 0.2158037573 * b, 3), m3 = std::pow(L - 0.1055613458 * a - 0.0638541728 * b, 3),
               s3 = std::pow(L - 0.0894841775 * a - 1.2914855480 * b, 3);
  r[0] = 4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3;
  r[1] = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3;
  r[2] = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3;
}

// Spectral locus polygon (monochromatic stimuli 380..700 nm) for the input gamut compression.
struct Locus {
  double x[66], y[66];
  int n = 0;
  Locus() {
    for (int i = 0; i <= 64; ++i) {  // 380 .. 700
      const double s = cmf(0)[i] + cmf(1)[i] + cmf(2)[i];
      x[i] = cmf(0)[i] / s;
      y[i] = cmf(1)[i] / s;
    }
    x[65] = x[0];
    y[65] = y[0];
    n = 65;
  }
  // Distance from w along unit direction u to the polygon.
  double distance(double wx, double wy, double ux, double uy) const {
    double best = 1e30;
    for (int k = 0; k < n; ++k) {
      const double ex = x[k + 1] - x[k], ey = y[k + 1] - y[k];
      const double det = ux * (-ey) - uy * (-ex);
      if (std::fabs(det) < 1e-18) continue;
      const double rx = x[k] - wx, ry = y[k] - wy;
      const double t = (rx * (-ey) - ry * (-ex)) / det;
      const double s = (ux * ry - uy * rx) / det;
      if (t > 1e-9 && s >= 0 && s <= 1 && t < best) best = t;
    }
    return best;
  }
};

}  // namespace

// ---- raw LUT ---------------------------------------------------------------------------------------------


std::shared_ptr<RawLut> bakeRawLut(const FilmStock& film, const UpsampleTable& up, const RawLutParams& rp,
                                   const Spec& iRef, double wx, double wy, const Mat3& mIn) {
  auto lut = std::make_shared<RawLut>();
  const int n = up.n;
  lut->n = n;
  lut->node.assign(std::size_t(n) * n * 4, 0.f);

  // Sensitivities S(l,m), optionally through the camera UV / IR band-pass filters.
  Spec S[3], Sf[3];
  for (int m = 0; m < 3; ++m)
    for (int l = 0; l < kN; ++l) S[m][l] = Sf[m][l] = std::exp2(nan0(film.logSensitivity[l * 3 + m]) * kLog2_10);
  if (rp.uv[0] > 0 || rp.ir[0] > 0) {
    const double au = std::clamp(rp.uv[0], 0.0, 1.0), ai = std::clamp(rp.ir[0], 0.0, 1.0);
    Spec F;
    for (int l = 0; l < kN; ++l) {
      const double wl = wavelength(l);
      F[l] = (1 - au + au * (0.5 + 0.5 * std::erf((wl - rp.uv[1]) / rp.uv[2]))) *
             (1 - ai + ai * (0.5 + 0.5 * std::erf((wl - rp.ir[1]) / (-rp.ir[2]))));
    }
    for (int m = 0; m < 3; ++m) {
      double num = 0, den = 0;
      for (int l = 0; l < kN; ++l) {
        num += S[m][l] * F[l] * iRef[l];
        den += S[m][l] * iRef[l];
      }
      for (int l = 0; l < kN; ++l) Sf[m][l] = S[m][l] * F[l] / (num / den);
    }
  }

  // Own white balance: the reference table is built so that a neutral 18.4 % grey integrates to
  // exposure 1.0 in all three layers with the window disabled; our table differs, so we balance it here
  // (per film, per layer) against our own white spectrum.
  // The grey is evaluated through exactly the run-time lookup (Mitchell kernel over the 16 nodes around the
  // film white), so the balance holds for what the kernels actually sample.
  const Vec3 wxyz = mul(mIn, Vec3{0.184, 0.184, 0.184});
  const double bGrey = wxyz[0] + wxyz[1] + wxyz[2];
  double fm[3];
  {
    double tc0, tc1;
    xyToTc(wx, wy, tc0, tc1);
    const double a = tc0 * (n - 1), c = tc1 * (n - 1);
    const int ia = std::min(int(a), n - 2), ic = std::min(int(c), n - 2);
    double wa[4], wc[4];
    mitchell(a - ia, wa);
    mitchell(c - ic, wc);
    auto refl = [n](int k) { return k < 0 ? -k : (k >= n ? 2 * (n - 1) - k : k); };
    double rw[3] = {0, 0, 0};
    for (int dj = 0; dj < 4; ++dj)
      for (int di = 0; di < 4; ++di) {
        const float* cf = &up.coef[(std::size_t(refl(ic - 1 + dj)) * n + refl(ia - 1 + di)) * 4];
        const double co[3] = {cf[0], cf[1], cf[2]};
        Spec s;
        spectrumFromCoeffs(co, s);
        for (int l = 0; l < kN; ++l)
          for (int m = 0; m < 3; ++m) rw[m] += wa[di] * wc[dj] * double(cf[3]) * s[l] * S[m][l];
      }
    for (int m = 0; m < 3; ++m) fm[m] = 1.0 / (bGrey * rw[m]);
  }

  // Window (erf band-pass) normalised so an I_ref-shaped spectrum keeps its exposure.
  Spec SW[3];
  for (int m = 0; m < 3; ++m) {
    Spec w;
    w.fill(1.0);
    if (rp.window && film.windowParams.size() == 4) {
      const double cu = film.windowParams[0], su = film.windowParams[1], ci = film.windowParams[2],
                   si = film.windowParams[3];
      double num = 0, den = 0;
      for (int l = 0; l < kN; ++l) {
        const double wl = wavelength(l);
        w[l] = 0.5 * (1 + std::erf((wl - cu) / (su * std::sqrt(2.0)))) * 0.5 * (1 - std::erf((wl - ci) / (si * std::sqrt(2.0))));
        num += Sf[m][l] * iRef[l] * w[l];
        den += Sf[m][l] * iRef[l];
      }
      for (int l = 0; l < kN; ++l) w[l] /= num / den;
    }
    for (int l = 0; l < kN; ++l) SW[m][l] = Sf[m][l] * w[l] * fm[m];
  }

  // Raw exposure per unit X+Y+Z at every tc node.
  std::vector<float> R(std::size_t(n) * n * 4, 0.f);
  parallelFor(
      n,
      [&](int j) {
        Spec s;
        for (int i = 0; i < n; ++i) {
          const float* c = &up.coef[(std::size_t(j) * n + i) * 4];
          const double a[3] = {c[0], c[1], c[2]};
          spectrumFromCoeffs(a, s);
          double r[3] = {0, 0, 0};
          for (int l = 0; l < kN; ++l)
            for (int m = 0; m < 3; ++m) r[m] += s[l] * SW[m][l];
          float* o = &R[(std::size_t(j) * n + i) * 4];
          for (int m = 0; m < 3; ++m) o[m] = float(r[m] * c[3]);
        }
      },
      4);

  // Optional polynomial adaptation surface.
  if (rp.surface && film.surfaceParams.size() == 45) {
    double tx, ty;
    xyToTc(wx, wy, tx, ty);
    parallelFor(
        n,
        [&](int j) {
          for (int i = 0; i < n; ++i) {
            const double X = double(i) / (n - 1) - tx, Y = double(j) / (n - 1) - ty;
            const double mono[14] = {X, Y, X * X, Y * Y, X * Y, X * X * X, Y * Y * Y, X * X * Y, X * Y * Y,
                                     X * X * X * X, Y * Y * Y * Y, X * X * X * Y, X * X * Y * Y, X * Y * Y * Y};
            float* o = &R[(std::size_t(j) * n + i) * 4];
            for (int m = 0; m < 3; ++m) {
              double P = 0;
              for (int k = 0; k < 14; ++k) P += double(film.surfaceParams[m * 15 + 1 + k]) * mono[k];
              o[m] = float(o[m] * std::exp2(P / std::sqrt(1.0 + 0.25 * P * P)));
            }
          }
        },
        4);
  }

  // Input gamut compression ("xy" algorithm): remap every node toward the film white.
  if (rp.gamut) {
    static const Locus locus;
    parallelFor(
        n,
        [&](int j) {
          for (int i = 0; i < n; ++i) {
            double x, y;
            tcToXy(double(i) / (n - 1), double(j) / (n - 1), x, y);
            double dx = x - wx, dy = y - wy;
            const double d = std::hypot(dx, dy);
            double px = x, py = y;
            if (d >= 1e-9) {
              const double ux = dx / d, uy = dy / d;
              const double B = locus.distance(wx, wy, ux, uy);
              const double dn = d / std::max(B, 1e-12);
              const double dk = knee(dn, rp.knee[0], rp.knee[1], rp.knee[2]);
              px = wx + ux * dk * B;
              py = wy + uy * dk * B;
            }
            double t0, t1;
            xyToTc(px, py, t0, t1);
            const double fi = t0 * (n - 1), fj = t1 * (n - 1);
            const int i0 = std::min(int(fi), n - 2), j0 = std::min(int(fj), n - 2);
            const double ai = fi - i0, aj = fj - j0;
            float* o = &lut->node[(std::size_t(j) * n + i) * 4];
            for (int m = 0; m < 3; ++m) {
              auto at = [&](int ii, int jj) { return double(R[(std::size_t(jj) * n + ii) * 4 + m]); };
              o[m] = float((at(i0, j0) * (1 - ai) + at(i0 + 1, j0) * ai) * (1 - aj) +
                           (at(i0, j0 + 1) * (1 - ai) + at(i0 + 1, j0 + 1) * ai) * aj);
            }
          }
        },
        4);
  } else {
    lut->node = R;
  }
  return lut;
}

// ---- lab scanner profile (colour negative with no print) -------------------------------------------------

ScanSetup& scanSetup() {
  // bands 660 / 545 / 470 nm (sigma 30) on the D50 lamp; shared matrix = CIEDE2000 fit (memory-colour weight 4, ridge 10) on the mean inverted training patches of the 11
  // still colour negatives, tone curve included (docs 18.x)
  static ScanSetup s{{660.0, 545.0, 470.0}, 30.0, "D50", true, false, 4.0, 10.0,
                     {0.997986, -0.019568, 0.021582, 0.024607, 1.000893, -0.025500, 0.064163, 0.000053, 0.935784},
                     {{-2.5538, 3.8986, 3.5315, -0.3217, -4.6136, -2.8707, 2.2926, 1.7716, 0.5498}, {0.01650, -0.03590, -0.01130, 0.02711, 0.02187, -0.00593, -0.03139, -0.00813, 0.01502}, 0.05}};
  return s;
}

void scanSaturate(double s, double r[3]) {
  const double l = std::cbrt(0.4122214708 * r[0] + 0.5363325363 * r[1] + 0.0514459929 * r[2]);
  const double m = std::cbrt(0.2119034982 * r[0] + 0.6806995451 * r[1] + 0.1073969566 * r[2]);
  const double sc = std::cbrt(0.0883024619 * r[0] + 0.2817188376 * r[1] + 0.6299787005 * r[2]);
  const double L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * sc;
  const double a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * sc;
  const double b = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * sc;
  const double C = std::hypot(a, b);
  if (!(L > 1e-5) || !(C > 0)) return;
  const double c0 = scanSetup().corr.c0, c = C / L, w = c * c / (c * c + c0 * c0);
  const double k = std::exp(w * s * std::log(1.4));  // C' = C * 1.4^s at full weight; the weight ramps in from neutral (greys exact)
  const double an = a * k, bn = b * k;
  const double l3 = std::pow(L + 0.3963377774 * an + 0.2158037573 * bn, 3), m3 = std::pow(L - 0.1055613458 * an - 0.0638541728 * bn, 3),
               s3 = std::pow(L - 0.0894841775 * an - 1.2914855480 * bn, 3);
  r[0] = 4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3;
  r[1] = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3;
  r[2] = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3;
}

void scanCorrect(const ScanCorr& cr, double r[3]) {
  constexpr double d2r = 3.14159265358979323846 / 180.0;
  const double l = std::cbrt(0.4122214708 * r[0] + 0.5363325363 * r[1] + 0.0514459929 * r[2]);
  const double m = std::cbrt(0.2119034982 * r[0] + 0.6806995451 * r[1] + 0.1073969566 * r[2]);
  const double s = std::cbrt(0.0883024619 * r[0] + 0.2817188376 * r[1] + 0.6299787005 * r[2]);
  const double L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s;
  const double a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s;
  const double b = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s;
  const double C = std::hypot(a, b);
  if (!(L > 1e-5) || !(C > 0)) return;
  const double c = C / L, w = c * c / (c * c + cr.c0 * cr.c0);
  const double h = std::atan2(b, a);
  double dh = cr.dh[0], lk = cr.lk[0];
  for (int n = 1; n <= kScanHarm; ++n) {
    const double cn = std::cos(n * h), sn = std::sin(n * h);
    dh += cr.dh[2 * n - 1] * cn + cr.dh[2 * n] * sn;
    lk += cr.lk[2 * n - 1] * cn + cr.lk[2 * n] * sn;
  }
  const double hn = h + w * dh * d2r, Cn = C * std::exp(w * lk);
  const double an = Cn * std::cos(hn), bn = Cn * std::sin(hn);
  const double l3 = std::pow(L + 0.3963377774 * an + 0.2158037573 * bn, 3), m3 = std::pow(L - 0.1055613458 * an - 0.0638541728 * bn, 3),
               s3 = std::pow(L - 0.0894841775 * an - 1.2914855480 * bn, 3);
  r[0] = 4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3;
  r[1] = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3;
  r[2] = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3;
}

namespace {
const unsigned char kChartSrgb[kScanChartN][3] = {
    {115, 82, 68},  {194, 150, 130}, {98, 122, 157}, {87, 108, 67},  {133, 128, 177}, {103, 189, 170}, {214, 126, 44}, {80, 91, 166},
    {193, 90, 99},  {94, 60, 108},   {157, 188, 64}, {224, 163, 46}, {56, 61, 150},   {70, 148, 73},   {175, 54, 60},  {231, 199, 31},
    {187, 86, 149}, {8, 133, 161},   {243, 243, 242}, {200, 200, 200}, {160, 160, 160}, {122, 122, 121}, {85, 85, 85},  {52, 52, 52}};
}  // namespace

// What the scanner should deliver for a training patch: the patch with the scanner's tone curve applied to its luminance (colour kept). The
// profile is fitted with the per-channel tone curve behind it, so the curve's saturation gain is part of what the matrix compensates.
Vec3 scanChartGoal(int i) {
  Vec3 c = scanChartTarget(i);
  const double y = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
  const double s = y > 1e-9 ? scanTone(y) / y : 1.0;
  for (double& v : c) v *= s;
  return c;
}

Vec3 scanProfiled(const Mat3& m, const ScanCorr& cr, const Vec3& inv) {
  Vec3 r = mul(m, inv);
  scanCorrect(cr, r.data());
  scanToneRgb(r.data());
  return r;
}

Vec3 scanChartTarget(int i) {
  if (i >= 60) {  // cyan-blue (Lab hue 170..290 deg in 9 steps) at L* 50 / 70 / 85, chroma 22 and 35 / 30 / 26 (pulled in where sRGB cannot hold it)
    const int j = i - 60, li = j / 18, hi = (j % 18) / 2, ci = j % 2;
    const double hue = (170.0 + 15.0 * hi) * 3.14159265358979323846 / 180.0, L = li == 0 ? 50.0 : li == 1 ? 70.0 : 85.0;
    double C = ci == 0 ? 22.0 : li == 0 ? 35.0 : li == 1 ? 30.0 : 26.0;
    const Vec3 wh = mul(srgbToXyz(), Vec3{1, 1, 1});
    auto finv = [](double t) { return t > 6.0 / 29.0 ? t * t * t : 3.0 * 36.0 / 841.0 * (t - 4.0 / 29.0); };
    for (;; C *= 0.97) {
      const double fy = (L + 16.0) / 116.0, fx = fy + C * std::cos(hue) / 500.0, fz = fy - C * std::sin(hue) / 200.0;
      const Vec3 rgb = mul(xyzToSrgb(), Vec3{wh[0] * finv(fx), wh[1] * finv(fy), wh[2] * finv(fz)});
      if ((rgb[0] >= 0 && rgb[1] >= 0 && rgb[2] >= 0) || C < 5.0) return {std::max(rgb[0], 0.0), std::max(rgb[1], 0.0), std::max(rgb[2], 0.0)};
    }
  }
  const int k = i < 24 ? i : i < 42 ? i - 24 : i - 42;
  Vec3 c{srgbEotf(kChartSrgb[k][0] / 255.0), srgbEotf(kChartSrgb[k][1] / 255.0), srgbEotf(kChartSrgb[k][2] / 255.0)};
  const double y = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
  if (i >= 42) for (double& v : c) v = 0.5 * (v + 0.9);  // light tint (sky, pastel)
  else if (i >= 24) for (double& v : c) v = 0.5 * (v + y);  // half saturation at the same luminance
  return c;
}

Vec3 scanLabOfRgb(const Vec3& rgb) {
  static const Vec3 wh = mul(srgbToXyz(), Vec3{1, 1, 1});
  const Vec3 xyz = mul(srgbToXyz(), rgb);
  auto f = [](double t) { return t > 216.0 / 24389.0 ? std::cbrt(t) : (24389.0 / 27.0 * t + 16.0) / 116.0; };
  const double fx = f(xyz[0] / wh[0]), fy = f(xyz[1] / wh[1]), fz = f(xyz[2] / wh[2]);
  return {116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz)};
}

double scanDeltaE76(const Vec3& a, const Vec3& b) {
  return std::sqrt((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]) + (a[2] - b[2]) * (a[2] - b[2]));
}

double scanDeltaE2000(const Vec3& l1, const Vec3& l2) {
  constexpr double pi = 3.14159265358979323846, r2d = 180.0 / pi;
  const double C1 = std::hypot(l1[1], l1[2]), C2 = std::hypot(l2[1], l2[2]);
  const double Cb = 0.5 * (C1 + C2), Cb7 = std::pow(Cb, 7.0);
  const double G = 0.5 * (1.0 - std::sqrt(Cb7 / (Cb7 + std::pow(25.0, 7.0))));
  const double a1 = (1 + G) * l1[1], a2 = (1 + G) * l2[1];
  const double c1 = std::hypot(a1, l1[2]), c2 = std::hypot(a2, l2[2]);
  auto hue = [&](double b, double a) {
    if (a == 0 && b == 0) return 0.0;
    double h = std::atan2(b, a) * r2d;
    return h < 0 ? h + 360.0 : h;
  };
  const double h1 = hue(l1[2], a1), h2 = hue(l2[2], a2);
  const double dL = l2[0] - l1[0], dC = c2 - c1;
  double dh = 0;
  if (c1 * c2 != 0) {
    dh = h2 - h1;
    if (dh > 180) dh -= 360;
    else if (dh < -180) dh += 360;
  }
  const double dH = 2 * std::sqrt(c1 * c2) * std::sin(dh * 0.5 / r2d);
  const double Lb = 0.5 * (l1[0] + l2[0]), cb = 0.5 * (c1 + c2);
  double hb = h1 + h2;
  if (c1 * c2 != 0) {
    if (std::fabs(h1 - h2) > 180) hb += hb < 360 ? 360 : -360;
    hb *= 0.5;
  }
  const double T = 1 - 0.17 * std::cos((hb - 30) / r2d) + 0.24 * std::cos(2 * hb / r2d) + 0.32 * std::cos((3 * hb + 6) / r2d) -
                   0.20 * std::cos((4 * hb - 63) / r2d);
  const double dth = 30 * std::exp(-((hb - 275) / 25) * ((hb - 275) / 25));
  const double cb7 = std::pow(cb, 7.0);
  const double Rc = 2 * std::sqrt(cb7 / (cb7 + std::pow(25.0, 7.0)));
  const double Sl = 1 + 0.015 * (Lb - 50) * (Lb - 50) / std::sqrt(20 + (Lb - 50) * (Lb - 50));
  const double Sc = 1 + 0.045 * cb, Sh = 1 + 0.015 * cb * T;
  const double Rt = -std::sin(2 * dth / r2d) * Rc;
  const double x = dL / Sl, y = dC / Sc, z = dH / Sh;
  return std::sqrt(x * x + y * y + z * z + Rt * y * z);
}

Mat3 fitScanProfile(const Vec3 inv[kScanChartN], bool de2000, double* meanDe, ScanCorr* corr, const Mat3* mStart, int nFit) {
  Vec3 tgt[kScanChartN], tl[kScanChartN];
  double wt[kScanChartN], wsum = 0;  // (the first nFit patches only) memory colours (skin, sky, foliage) and the neutrals count more than the saturated patches; the cyan-blue ones weigh like the sky
  for (int i = 0; i < nFit; ++i) {
    const int k = i >= 60 ? 2 : i < 24 ? i : i < 42 ? i - 24 : i - 42;
    wt[i] = i >= 60 ? ((i - 60) % 2 ? 0.25 : 0.75) * scanSetup().memoryWeight : k < 4 ? scanSetup().memoryWeight : k >= 18 ? 1.5 : 1.0;
    if (i >= 60 && ((i - 60) % 18) / 2 < 2) wt[i] *= 3.0;  // the green-cyan end (Lab hue 170 / 185 deg) anchors the start of the correction: no hue regression there
    wsum += wt[i];
  }
  for (int i = 0; i < nFit; ++i) {
    tgt[i] = scanChartTarget(i);
    tl[i] = scanLabOfRgb(scanChartGoal(i));
  }
  const ScanCorr zero{{0, 0, 0, 0, 0, 0, 0, 0, 0}, {0, 0, 0, 0, 0, 0, 0, 0, 0}, scanSetup().corr.c0};
  // smoothness of the correction curves: the harmonics are penalised by n^2 (dh in degrees, lk in ln units), in colour-difference units
  constexpr double kRegDh = 0.0003, kRegLk = 0.3, kAnchor = 0.0015;
  auto meanErr = [&](const Mat3& m, const ScanCorr& cr) {
    double sum = 0;
    for (int i = 0; i < nFit; ++i) {
      const Vec3 a = scanLabOfRgb(scanProfiled(m, cr, inv[i]));
      sum += wt[i] * (de2000 ? scanDeltaE2000(a, tl[i]) : scanDeltaE76(a, tl[i]));
    }
    double off = 0, reg = kRegDh * cr.dh[0] * cr.dh[0] + kRegLk * cr.lk[0] * cr.lk[0];
    for (int n = 1; n <= kScanHarm; ++n)
      for (int q = 2 * n - 1; q <= 2 * n; ++q) reg += n * n * (kRegDh * cr.dh[q] * cr.dh[q] + kRegLk * cr.lk[q] * cr.lk[q]);
    // outside the cyan-blue sector (Oklab hue 200..300 deg) the shared matrix is already right: a weak prior keeps the correction out of the rest of the
    // circle, so a steep Fourier edge does not leak into the greens / cyans / reds that the ring and real photos hold
    for (int q = 0; q < 36; ++q) {
      const double hd = 10.0 * q;
      if (hd >= 200.0 && hd <= 300.0) continue;
      const double h = hd * 3.14159265358979323846 / 180.0;
      double dh = cr.dh[0], lk = cr.lk[0];
      for (int n = 1; n <= kScanHarm; ++n) {
        dh += cr.dh[2 * n - 1] * std::cos(n * h) + cr.dh[2 * n] * std::sin(n * h);
        lk += cr.lk[2 * n - 1] * std::cos(n * h) + cr.lk[2 * n] * std::sin(n * h);
      }
      reg += kAnchor * (dh * dh + 2500.0 * lk * lk);
    }
    for (int j = 0; j < 3; ++j)
      for (int e = 0; e < 3; ++e)
        if (e != j) off += m[j * 3 + e] * m[j * 3 + e];
    return sum / wsum + scanSetup().ridge * off + reg;
  };
  auto meanErrM = [&](const Mat3& m) { return meanErr(m, zero); };
  Mat3 M{1, 0, 0, 0, 1, 0, 0, 0, 1};
  for (int j = 0; j < 3; ++j) {  // start: per row least squares of the relative error, row j = (a, b, 1 - a - b)
    double A00 = 0, A01 = 0, A11 = 0, B0 = 0, B1 = 0;
    for (int i = 0; i < kScanChartN; ++i) {
      const double w = wt[i] / ((tgt[i][j] + 0.02) * (tgt[i][j] + 0.02));
      const double u = inv[i][0] - inv[i][2], v = inv[i][1] - inv[i][2], r = tgt[i][j] - inv[i][2];
      A00 += w * u * u;
      A01 += w * u * v;
      A11 += w * v * v;
      B0 += w * u * r;
      B1 += w * v * r;
    }
    const double det = A00 * A11 - A01 * A01;
    double a = j == 0, b = j == 1;
    if (std::fabs(det) > 1e-12) {
      a = (B0 * A11 - B1 * A01) / det;
      b = (A00 * B1 - A01 * B0) / det;
    }
    M[j * 3] = a;
    M[j * 3 + 1] = b;
    M[j * 3 + 2] = 1.0 - a - b;
  }
  double best = meanErrM(M);
  for (double step = 0.1; step > 1e-4; step *= 0.5)  // refine the six free entries on the colour difference itself (pattern search)
    for (int it = 0; it < 60; ++it) {
      bool moved = false;
      for (int k = 0; k < 6; ++k)
        for (int sg = -1; sg <= 1; sg += 2) {
          Mat3 t = M;
          const int j = k / 2, e = k % 2;
          t[j * 3 + e] += sg * step;
          t[j * 3 + 2] = 1.0 - t[j * 3] - t[j * 3 + 1];
          const double de = meanErrM(t);
          if (de < best - 1e-9) {
            best = de;
            M = t;
            moved = true;
          }
        }
      if (!moved) break;
    }
  if (corr) {  // joint refinement of matrix (6 free entries) and correction curves (14 Fourier coefficients), same pattern search
    const bool fixedM = mStart != nullptr;  // matrix given: only the correction is fitted
    if (mStart) M = *mStart;
    ScanCorr C = *corr;
    double cur = meanErr(M, C);
    constexpr int kP = 6 + 2 * kScanCorrN;
    double scale[kP];
    for (int p = 0; p < kP; ++p) scale[p] = p < 6 ? 0.02 : p < 6 + kScanCorrN ? 3.0 : 0.05;
    auto apply = [&](Mat3& m, ScanCorr& c, int p, double d) {
      if (p < 6) {
        const int j = p / 2, e = p % 2;
        m[j * 3 + e] += d;
        m[j * 3 + 2] = 1.0 - m[j * 3] - m[j * 3 + 1];
      } else if (p < 6 + kScanCorrN) c.dh[p - 6] += d;
      else c.lk[p - 6 - kScanCorrN] += d;
    };
    auto inRange = [](const ScanCorr& c) {
      for (int k = 0; k < kScanCorrN; ++k)
        if (std::fabs(c.dh[k]) > 30.0 || std::fabs(c.lk[k]) > 0.8) return false;
      return true;
    };
    unsigned rng = 12345u;  // deterministic random directions help where the axis search stalls on the valley of the joint problem
    auto gauss = [&]() {
      double u = 0;
      for (int k = 0; k < 6; ++k) {
        rng = rng * 1664525u + 1013904223u;
        u += (rng >> 8) / double(1 << 24);
      }
      return u - 3.0;
    };
    for (double f = 1.0; f > 1.0 / 2048.0; f *= 0.5)
      for (int it = 0; it < 200; ++it) {
        bool moved = false;
        for (int p = fixedM ? 6 : 0; p < kP; ++p)
          for (int sg = -1; sg <= 1; sg += 2) {
            Mat3 t = M;
            ScanCorr c = C;
            apply(t, c, p, sg * f * scale[p]);
            if (!inRange(c)) continue;
            const double e = meanErr(t, c);
            if (e < cur - 1e-9) {
              cur = e;
              M = t;
              C = c;
              moved = true;
            }
          }
        for (int r = 0; r < 400; ++r) {
          Mat3 t = M;
          ScanCorr c = C;
          for (int p = fixedM ? 6 : 0; p < kP; ++p) apply(t, c, p, 0.5 * gauss() * f * scale[p]);
          if (!inRange(c)) continue;
          const double e = meanErr(t, c);
          if (e < cur - 1e-9) {
            cur = e;
            M = t;
            C = c;
            moved = true;
          }
        }
        if (!moved) break;
      }
    *corr = C;
    best = cur;
  }
  if (meanDe) *meanDe = best;
  return M;
}

// ---- FilmModel -------------------------------------------------------------------------------------------

namespace {
double lookupTab(const std::vector<double>& tab, double lex0, double dlex, double xs) {
  const int n = int(tab.size());
  double f = (xs - lex0) / dlex;
  if (!(f > 0)) return tab[0];
  if (f >= n - 1) return tab[n - 1];
  const int i = int(f);
  return tab[i] + (f - i) * (tab[i + 1] - tab[i]);
}
// np.interp semantics with clamped ends; xp must be non-decreasing.
double interp1(double x, const std::vector<double>& xp, const std::vector<double>& fp) {
  const int n = int(xp.size());
  if (x <= xp[0]) return fp[0];
  if (x >= xp[n - 1]) return fp[n - 1];
  int lo = 0, hi = n - 1;
  while (hi - lo > 1) {
    const int mid = (lo + hi) / 2;
    (xp[mid] <= x ? lo : hi) = mid;
  }
  const double dx = xp[hi] - xp[lo];
  return dx > 0 ? fp[lo] + (x - xp[lo]) / dx * (fp[hi] - fp[lo]) : fp[hi];
}
}  // namespace

FilmModel::FilmModel(const FilmStock& film, const FilmStock* paper, const FilmParams& p, const UpsampleTable& up,
                     const CmaxTable& cmax, std::shared_ptr<const RawLut> raw)
    : film_(film), paper_(paper), p_(p), cmax_(&cmax), raw_(std::move(raw)) {
  (void)up;
  init();
}

// The image path's input matrix. The image is white balanced (scene white = ProPhoto D50): put the scene illuminant back, then adapt it to the
// film's reference white with CAT16 degree D (cone gain D * Wd / Ws + 1 - D). D = 1 (or no scene illuminant) is exactly mIn_.
void FilmModel::buildInputMatrix() {
  mInImg_ = mIn_;
  double sx = p_.camera.sceneWhiteX, sy = p_.camera.sceneWhiteY;
  const double D = std::clamp(p_.camera.adaptationDegree, 0.0, 1.0);
  if (!(sx > 0 && sy > 0 && D < 1.0)) return;
  // Only the light's colour temperature is ambience: its offset from the locus (the green of fluorescent / LED light, a magenta cast) is
  // what a photographer takes out with a CC filter, so the film sees the locus light of the same CCT (the white balance already removed
  // the full offset from the image; putting back the locus point leaves the warm / cool character for film_wb and no green or magenta).
  cctToXy(std::clamp(xyToCct(sx, sy), 2000.0, 12000.0), sx, sy);
  // Tungsten-balanced stock (reference CCT < 4000 K) in daylight: the Wratten 85 conversion filter (+131 mired) on the camera. The scene light the
  // film sees is the scene light through the filter, shifted along the locus by 131 mired with weight w (0 below 3800 K, 1 above 4800 K,
  // smoothstep in mired); film_wb then keeps its meaning relative to the filtered light.
  if (xyToCct(wx_, wy_) < 4000.0) {
    const double m = 1e6 / std::max(xyToCct(sx, sy), 1000.0);
    const double u = std::clamp((1e6 / 3800.0 - m) / (1e6 / 3800.0 - 1e6 / 4800.0), 0.0, 1.0);
    const double w = u * u * (3.0 - 2.0 * u);
    if (w > 0) {
      double x0, y0, x1, y1;
      cctToXy(1e6 / m, x0, y0);
      cctToXy(1e6 / (m + 131.0 * w), x1, y1);
      sx += x1 - x0, sy += y1 - y0;
    }
  }
  const Mat3 toScene = adaptationMatrix(cat16(), kD50x, kD50y, sx, sy);
  const Vec3 rs = mul(cat16(), xyzOfWhite(sx, sy)), rd = mul(cat16(), xyzOfWhite(wx_, wy_));
  const Mat3 toFilm = mul(inverse(cat16()), mul(diag({D * rd[0] / rs[0] + 1 - D, D * rd[1] / rs[1] + 1 - D, D * rd[2] / rs[2] + 1 - D}), cat16()));
  mInImg_ = mul(toFilm, mul(toScene, prophotoToXyz()));
}

void FilmModel::init() {
  scanFilm_ = p_.io.scanFilm || !paper_;
  if (!illuminant(film_.referenceIlluminant, iRef_)) {
    err_ = "unknown reference illuminant " + film_.referenceIlluminant;
    return;
  }
  xyOfXyz(illuminantXyz(iRef_), wx_, wy_);
  mIn_ = mul(adaptationMatrix(cat16(), kD50x, kD50y, wx_, wy_), prophotoToXyz());
  buildInputMatrix();
  pe_ = p_.enlarger.printExposure;
  gam_ = {p_.filmRender.densityCurveGamma * p_.filmRender.densityCurveGammaRgb[0],
          p_.filmRender.densityCurveGamma * p_.filmRender.densityCurveGammaRgb[1],
          p_.filmRender.densityCurveGamma * p_.filmRender.densityCurveGammaRgb[2]};
  buildCurves();
  if (!err_.empty()) return;

  // spectral media
  auto fillMedium = [&](const FilmStock& s, std::array<bool, kN>& valid, Spec dye[3], Spec& base) {
    for (int l = 0; l < kN; ++l) {
      bool v = !std::isnan(s.baseDensity[l]);
      for (int m = 0; m < 3; ++m) v = v && !std::isnan(s.channelDensity[l * 3 + m]);
      valid[l] = v;
      for (int m = 0; m < 3; ++m) dye[m][l] = v ? double(s.channelDensity[l * 3 + m]) : 0.0;
      base[l] = v ? double(s.baseDensity[l]) : 0.0;
    }
  };
  fillMedium(film_, filmValid_, filmDye_, filmBase_);
  const FilmStock& scanned = scanFilm_ ? film_ : *paper_;
  if (!scanFilm_) {
    fillMedium(*paper_, paperValid_, paperDye_, paperBase_);
    for (int m = 0; m < 3; ++m)
      for (int l = 0; l < kN; ++l) paperS_[m][l] = std::exp2(nan0(paper_->logSensitivity[l * 3 + m]) * kLog2_10);
  } else {
    paperValid_ = filmValid_;
    for (int m = 0; m < 3; ++m) paperDye_[m] = filmDye_[m];
    paperBase_ = filmBase_;
  }
  if (!illuminant(scanned.viewingIlluminant, eView_)) {
    err_ = "unknown viewing illuminant " + scanned.viewingIlluminant;
    return;
  }
  if (!illuminant(p_.enlarger.illuminant, eEnl_)) {
    err_ = "unknown enlarger illuminant " + p_.enlarger.illuminant;
    return;
  }
  xyzIll_ = illuminantXyz(eView_);
  normView_ = 0;
  for (int l = 0; l < kN; ++l) normView_ += eView_[l] * cmf(1)[l];
  {
    double xi, yi;
    xyOfXyz(xyzIll_, xi, yi);
    xyzToRgb_ = mul(xyzToSrgb(), adaptationMatrix(cat02(), xi, yi, kD65x, kD65y));
  }
  // film density limits (spec 02 s3.1)
  for (int m = 0; m < 3; ++m) {
    double mx = -1e30;
    for (int k = 0; k < nCurve_; ++k) mx = std::max(mx, double(film_.densityCurves[k * 3 + m]));
    dMaxFilm_[m] = mx;
    dMinFilm_[m] = -p_.filmRender.grain.densityMin[m];
  }
  if (!scanFilm_) {
    // paper curves from the fitted CDF model (optionally with the gamma morph)
    if (paper_->modelCenters.size() != 9 || paper_->modelSigmas.size() != 9 || paper_->modelAmplitudes.size() != 9) {
      err_ = "paper profile has no density_curves_model";
      return;
    }
    const auto& morph = p_.printRender.densityCurvesMorph;
    const int pn = int(paper_->logExposure.size());
    paperAxis_.assign(paper_->logExposure.begin(), paper_->logExposure.end());
    for (int c = 0; c < 3; ++c) {
      double lowest = 1e30;
      int fastIdx = 0;
      for (int i = 0; i < 3; ++i)
        if (paper_->modelCenters[c * 3 + i] < lowest) {
          lowest = paper_->modelCenters[c * 3 + i];
          fastIdx = i;
        }
      const double gch[3] = {morph.gammaFactorRed, morph.gammaFactorGreen, morph.gammaFactorBlue};
      paperCurve_[c].assign(pn, 0.0);
      for (int i = 0; i < 3; ++i) {
        double mu = paper_->modelCenters[c * 3 + i], sg = paper_->modelSigmas[c * 3 + i];
        const double A = paper_->modelAmplitudes[c * 3 + i];
        if (morph.active) {
          const double g = morph.gammaFactor * gch[c] * (i == fastIdx ? morph.gammaFactorFast : morph.gammaFactorSlow);
          sg = std::max(sg / g, 0.05);
          mu = mu / g;
        }
        for (int k = 0; k < pn; ++k) {
          const double z = (paperAxis_[k] - mu) / sg;
          paperCurve_[c][k] += A * 0.5 * std::erfc(-z / std::sqrt(2.0));
        }
      }
    }
  }
  dMinScan_ = dMinFilm_;
  dMaxScan_ = dMaxFilm_;
  if (!scanFilm_) {
    for (int m = 0; m < 3; ++m) {
      double mn = 1e30, mx = -1e30;
      for (int k = 0; k < int(paperAxis_.size()); ++k) {
        mn = std::min(mn, double(paper_->densityCurves[k * 3 + m]));
        mx = std::max(mx, double(paper_->densityCurves[k * 3 + m]));
      }
      dMinScan_[m] = mn;
      dMaxScan_[m] = mx;
    }
  }

  // mid-grey film density with DIR at EV 0 (neutral solver, mid-grey normaliser)
  {
    const Vec3 x = logExposure(exposureScaled(Vec3{0.184, 0.184, 0.184}, 1.0));
    dMidDir_ = develop(x);
  }
  negScan_ = scanFilm_ && !film_.positive();
  scannerId_ = negScan_ ? scannerProfileId(p_.scannerProfile) : kScannerNeutral;
  scanSat_ = p_.scannerSat;
  if (negScan_) buildNegScan();
  if (!scanFilm_) {
    if (p_.settings.neutralPrintFilters) solveNeutral();
    buildEnlarger(p_.enlarger.cFilterNeutral, p_.enlarger.mFilterNeutral + p_.enlarger.mFilterShift,
                  p_.enlarger.yFilterNeutral + p_.enlarger.yFilterShift);
    buildBlackWhite();
  } else {
    if (film_.positive()) {  // the slide scan's white reference: the clear film (lowest densities of the curves)
      const int fn = int(film_.logExposure.size());
      Vec3 dl;
      for (int c = 0; c < 3; ++c) {
        double lo = 1e30;
        for (int k = 0; k < fn; ++k) lo = std::min(lo, double(nan0(film_.densityCurves[k * 3 + c])));
        dl[c] = lo;
      }
      slideWhiteY_ = scanXyz(dl)[1];
    }
    buildBlackWhite();  // a film with no print: only the paper-to-screen mapping (scanner.paperReference) applies
  }
}

void FilmModel::buildCurves() {
  // Uniform log-exposure axis expected (all shipped profiles).
  nCurve_ = int(film_.logExposure.size());
  lex0_ = film_.logExposure[0];
  dlex_ = (double(film_.logExposure[nCurve_ - 1]) - lex0_) / (nCurve_ - 1);
  for (int k = 1; k < nCurve_; ++k)
    if (std::fabs(double(film_.logExposure[k]) - (lex0_ + k * dlex_)) > 1e-3) {
      err_ = "film profile log_exposure axis is not uniform";
      return;
    }
  for (int m = 0; m < 3; ++m) {
    dn_[m].assign(nCurve_, 0.0);
    double mn = 1e30;
    for (int k = 0; k < nCurve_; ++k)
      if (!std::isnan(film_.densityCurves[k * 3 + m])) mn = std::min(mn, double(film_.densityCurves[k * 3 + m]));
    for (int k = 0; k < nCurve_; ++k) dn_[m][k] = nan0(film_.densityCurves[k * 3 + m]) - mn;
    double mx = -1e30;
    for (double v : dn_[m]) mx = std::max(mx, v);
    dMax_[m] = mx;
  }
  const auto& dc = p_.filmRender.dirCouplers;
  dirActive_ = dc.active;
  Mat3 M{};
  M[0] = dc.gammaSamelayerRgb[0] * dc.inhibitionSamelayer;
  M[4] = dc.gammaSamelayerRgb[1] * dc.inhibitionSamelayer;
  M[8] = dc.gammaSamelayerRgb[2] * dc.inhibitionSamelayer;
  M[1] = dc.gammaInterlayerRToGb[0] * dc.inhibitionInterlayer;
  M[2] = dc.gammaInterlayerRToGb[1] * dc.inhibitionInterlayer;
  M[3] = dc.gammaInterlayerGToRb[0] * dc.inhibitionInterlayer;
  M[5] = dc.gammaInterlayerGToRb[1] * dc.inhibitionInterlayer;
  M[6] = dc.gammaInterlayerBToRg[0] * dc.inhibitionInterlayer;
  M[7] = dc.gammaInterlayerBToRg[1] * dc.inhibitionInterlayer;
  for (double& v : M) v *= dc.amount;
  dirM_ = M;
  if (!dirActive_) dirM_.fill(0.0);
  // pre-coupler curves so that the coupler model applied to a grey ramp reproduces Dn
  const bool pos = film_.positive();
  std::vector<double> axis(nCurve_);
  for (int k = 0; k < nCurve_; ++k) axis[k] = lex0_ + k * dlex_;
  for (int m = 0; m < 3; ++m) {
    if (!dirActive_) {
      d0_[m] = dn_[m];
      continue;
    }
    std::vector<double> x0(nCurve_), fp(nCurve_);
    for (int k = 0; k < nCurve_; ++k) {
      double c = 0;
      for (int kk = 0; kk < 3; ++kk) {
        const double T = pos ? dMax_[kk] - dn_[kk][k] : dn_[kk][k];
        c += T * dirM_[kk * 3 + m];
      }
      x0[k] = axis[k] - c;
      if (k > 0 && x0[k] < x0[k - 1] + 1e-9) x0[k] = x0[k - 1] + 1e-9;  // monotonicity guard
      fp[k] = pos ? -dn_[m][k] : dn_[m][k];
    }
    d0_[m].resize(nCurve_);
    for (int k = 0; k < nCurve_; ++k) {
      const double v = interp1(axis[k], x0, fp);
      d0_[m][k] = pos ? -v : v;
    }
  }
  // inhibitor: q_m = sum_k T_k M[k][m], T = d (negative) or Dmax - d (positive)
  const double sgn = pos ? -1.0 : 1.0;
  for (int m = 0; m < 3; ++m) {
    dirQ0_[m] = 0;
    for (int k = 0; k < 3; ++k) {
      dirQ_[m * 3 + k] = sgn * dirM_[k * 3 + m];
      if (pos) dirQ0_[m] += dirM_[k * 3 + m] * dMax_[k];
    }
  }
}

Vec3 FilmModel::exposureScaled(const Vec3& rgb, double scale, const Mat3* mm) const {
  const Vec3 xyz = mul(mm ? *mm : mIn_, rgb);
  const double b = xyz[0] + xyz[1] + xyz[2];
  const double bb = std::max(b, 1e-10);
  double tc0, tc1;
  xyToTc(xyz[0] / bb, xyz[1] / bb, tc0, tc1);
  const int n = raw_->n;
  const double a = tc0 * (n - 1), c = tc1 * (n - 1);
  int ia, ic;
  double fa, fc;
  if (a >= n - 1) { ia = n - 2; fa = 1.0; } else { ia = int(a); fa = a - ia; }
  if (c >= n - 1) { ic = n - 2; fc = 1.0; } else { ic = int(c); fc = c - ic; }
  double wa[4], wc[4];
  mitchell(fa, wa);
  mitchell(fc, wc);
  auto refl = [n](int k) { return k < 0 ? -k : (k >= n ? 2 * (n - 1) - k : k); };
  Vec3 r{0, 0, 0};
  double ws = 0;
  for (int dj = 0; dj < 4; ++dj) {
    const int jj = refl(ic - 1 + dj);
    for (int di = 0; di < 4; ++di) {
      const int ii = refl(ia - 1 + di);
      const double w = wa[di] * wc[dj];
      ws += w;
      const float* o = &raw_->node[(std::size_t(jj) * n + ii) * 4];
      for (int m = 0; m < 3; ++m) r[m] += w * o[m];
    }
  }
  const double s = scale * b / ws;
  return {r[0] * s, r[1] * s, r[2] * s};
}

Vec3 FilmModel::exposure(const Vec3& rgb) const {
  return exposureScaled(rgb, std::exp2(p_.camera.exposureCompensationEv), &mInImg_);
}

Vec3 FilmModel::logExposure(const Vec3& e) const {
  return {std::log10(std::max(e[0], 0.0) + 1e-10), std::log10(std::max(e[1], 0.0) + 1e-10),
          std::log10(std::max(e[2], 0.0) + 1e-10)};
}

Vec3 FilmModel::developPlain(const Vec3& x) const {
  Vec3 d;
  for (int m = 0; m < 3; ++m) d[m] = lookupTab(dn_[m], lex0_, dlex_, gam_[m] * x[m]);
  return d;
}

Vec3 FilmModel::develop(const Vec3& x) const {
  const Vec3 d = developPlain(x);
  if (!dirActive_) return d;
  Vec3 q;
  for (int m = 0; m < 3; ++m) q[m] = dirQ0_[m] + dirQ_[m * 3] * d[0] + dirQ_[m * 3 + 1] * d[1] + dirQ_[m * 3 + 2] * d[2];
  Vec3 out;
  for (int m = 0; m < 3; ++m) out[m] = lookupTab(d0_[m], lex0_, dlex_, gam_[m] * (x[m] - q[m]));
  return out;
}

// ---- print + scan ---------------------------------------------------------------------------------------

Vec3 FilmModel::paperRaw(const Vec3& d, const Spec& ef) const {
  Vec3 r{0, 0, 0};
  for (int l = 0; l < kN; ++l) {
    if (!filmValid_[l]) continue;
    const double D = filmBase_[l] + filmDye_[0][l] * d[0] + filmDye_[1][l] * d[1] + filmDye_[2][l] * d[2];
    const double L = ef[l] * pow10neg(D);
    r[0] += L * paperS_[0][l];
    r[1] += L * paperS_[1][l];
    r[2] += L * paperS_[2][l];
  }
  return r;
}

Vec3 FilmModel::paperDensity(const Vec3& logE) const {
  Vec3 d;
  const int n = int(paperAxis_.size());
  const double x0 = paperAxis_[0], dx = (paperAxis_[n - 1] - x0) / (n - 1);
  for (int c = 0; c < 3; ++c) d[c] = lookupTab(paperCurve_[c], x0, dx, logE[c]);
  return d;
}

Vec3 FilmModel::scanXyz(const Vec3& dp) const {
  Vec3 xyz{0, 0, 0};
  for (int l = 0; l < kN; ++l) {
    if (!paperValid_[l]) continue;
    const double D = paperBase_[l] + paperDye_[0][l] * dp[0] + paperDye_[1][l] * dp[1] + paperDye_[2][l] * dp[2];
    const double L = eView_[l] * pow10neg(D);
    xyz[0] += L * cmf(0)[l];
    xyz[1] += L * cmf(1)[l];
    xyz[2] += L * cmf(2)[l];
  }
  for (double& v : xyz) v = v / normView_ + 1e-10;
  return xyz;
}

Vec3 FilmModel::printExposure(const Vec3& d) const {
  const Vec3 R = paperRaw(d, ef_);
  Vec3 e;
  for (int c = 0; c < 3; ++c) e[c] = (g_ * R[c] + rawPre_[c]) * pe_ * bwExposure_;
  return e;
}

Vec3 FilmModel::printScanLinear(const Vec3& d, bool glare) const {
  Vec3 dp = d;
  if (!scanFilm_) {
    const Vec3 e = printExposure(d);
    Vec3 logE;
    for (int c = 0; c < 3; ++c) logE[c] = std::log10(std::max(e[c], 0.0) + 1e-10);
    dp = paperDensity(logE);
  }
  return scanLinear(dp, glare);
}

// Paper-to-screen mapping of the display light: the affine white / black map, then the highlight shoulder on the luminance (the colour
// of every pixel keeps its ratio).
void FilmModel::applyPost(Vec3& rgb) const {
  if (!postOn_) return;
  for (double& v : rgb) {
    v = std::max(v * postM_ + postQ_, 0.0);
    if (postToeL_ > 0) v += postToeL_ * std::exp(-v / postToeS_);  // toe: a channel at zero stays above display black, monotone
  }
  if (postShoulderM_ <= 0) return;
  const double y = 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
  if (y <= postKnee_ || y >= 1.0) return;  // above display white (glare, overshoot) the extension stays as it is
  const double t = std::min((y - postKnee_) / (1.0 - postKnee_), 1.0);
  const double yo = postKnee_ + (1.0 - postKnee_) * (t - postShoulderM_ * t * t * (1.0 - t));
  const double s = yo / y;
  for (double& v : rgb) v *= s;
}

Vec3 FilmModel::scanOut(const Vec3& dp) const {
  Vec3 rgb = scanLinear(dp, true);
  if (p_.io.outputGamutCompress) rgb = compressOutput(cam_, *cmax_, rgb);
  applyPost(rgb);
  return {srgbOetf(rgb[0]), srgbOetf(rgb[1]), srgbOetf(rgb[2])};
}

Vec3 FilmModel::scanLinear(const Vec3& dp, bool glare) const {
  if (negScan_) {  // the lamp gain is the scan exposure
    Vec3 r = negScanRgb(dp, pe_ != 1.0 ? 1.0 / pe_ : 1.0);
    if (scanSat_ != 0.0) scanSaturate(scanSat_, r.data());  // the lab's saturation setting, for every scanner id
    if (scannerId_ != kScannerNeutral) scannerRender(scannerId_, r.data());  // the lab rendering; the black / white reference of the post map stays the neutral scan's
    return r;
  }
  Vec3 xyz = scanXyz(dp);
  if (scanFilm_ && pe_ != 1.0) {
    if (film_.positive() && slideWhiteY_ > 0) {
      // A developed slide cannot gain exposure: the scan's white is the clear film (Dmin), black stays black, and the print / scan EV is a
      // brightness curve on the normalised transmittance t = Y / Y(Dmin): t' = expm1(-g t) / expm1(-g) with g = 1.5 (2^|EV| - 1) sign(EV)
      // (EV = -log2 pe). It is anchored at 0 and 1, monotone, C1 (linear continuation above 1), the identity at g = 0, and a gain of
      // 2^EV-ish in the shadows and midtones, so the slide's contrast stays; only the highlights roll into the clear-film white. The colour ratio
      // of every pixel is kept.
      const double g = pe_ < 1.0 ? 1.5 * (1.0 / pe_ - 1.0) : 1.5 * (1.0 - pe_);
      const double t = xyz[1] / slideWhiteY_;
      double tc;
      if (std::fabs(g) < 1e-6) tc = t;
      else if (t > 1.0) tc = 1.0 + g / std::expm1(g) * (t - 1.0);
      else if (g > 0) tc = -std::expm1(-g * t) / -std::expm1(-g);
      else tc = std::exp(g * (1.0 - t)) * (-std::expm1(g * t)) / (-std::expm1(g));  // a = -g > 0: expm1(a t) / expm1(a), stable for large a
      const double s = t > 1e-9 ? tc / t : (std::fabs(g) < 1e-6 ? 1.0 : (g > 0 ? g / -std::expm1(-g) : -g * std::exp(g) / -std::expm1(g)));
      for (double& v : xyz) v *= s;
    } else {  // negative with no print: the exposure multiplier is the scan / projection lamp (1 / pe)
      for (double& v : xyz) v /= pe_;
    }
  }
  if (bwOn_) {
    const double Y = xyz[1];
    const double Yp = std::clamp(bwM_ * Y + bwQ_, 0.0, 1.0);
    for (double& v : xyz) v *= Yp / (Y + 1e-10);
  }
  const auto& gl = p_.printRender.glare;
  if (glare && !scanFilm_ && gl.active && gl.percent > 0 && !p_.debug.deactivateStochasticEffects)
    for (int c = 0; c < 3; ++c) xyz[c] += gl.percent / 100.0 * xyzIll_[c];
  return mul(xyzToRgb_, xyz);
}

// ---- lab scanner for a negative with no print ------------------------------------------------------------

// Channel density -log10(T_c) of the developed film (base + dyes) in the scanner's narrow bands, T_c normalised by the lamp through clear air.
Vec3 FilmModel::scanDensity(const Vec3& dp) const {
  double t[3] = {0, 0, 0};
  for (int l = 0; l < kN; ++l) {
    if (!paperValid_[l]) continue;
    const double T = pow10neg(paperBase_[l] + paperDye_[0][l] * dp[0] + paperDye_[1][l] * dp[1] + paperDye_[2][l] * dp[2]);
    for (int c = 0; c < 3; ++c) t[c] += scanSens_[c][l] * T;
  }
  Vec3 d;
  for (int c = 0; c < 3; ++c) d[c] = -std::log10(std::max(t[c] / scanNorm_[c], 1e-12));
  return d;
}

// Per channel inversion log E_c = (density_c - base_c) / gamma_c, referred to the 18 % grey (equal for the three channels there), then the
// grey-ramp balance (the neutral ramp stays neutral through toe and shoulder); positive linear value, 0.184 = mid-grey.
Vec3 FilmModel::scanInvert(const Vec3& dp) const {
  const Vec3 d = scanDensity(dp);
  Vec3 x;
  for (int c = 0; c < 3; ++c) {
    double ln = std::log(kScanMidGrey) + (d[c] - scanGrey_[c]) / scanGamma_[c] * 2.302585092994046;
    const auto& X = scanCorrX_[c];
    const auto& D = scanCorrD_[c];
    if (!X.empty()) {
      if (ln <= X.front()) ln += D.front();
      else if (ln >= X.back()) ln += D.back();
      else {
        const int hi = int(std::upper_bound(X.begin(), X.end(), ln) - X.begin());
        const double f = (ln - X[hi - 1]) / std::max(X[hi] - X[hi - 1], 1e-12);
        ln += D[hi - 1] + f * (D[hi] - D[hi - 1]);
      }
    }
    x[c] = std::exp(ln);
  }
  return x;
}

Vec3 FilmModel::negScanRgb(const Vec3& dp, double gain) const {
  Vec3 x = scanInvert(dp);
  for (double& v : x) v *= gain;
  Vec3 r = mul(scanM_, x);
  scanCorrect(scanCorr_, r.data());
  scanToneRgb(r.data());
  return r;
}

void FilmModel::buildNegScan() {
  Spec lamp;
  const ScanSetup& su = scanSetup();
  if (std::string(su.lamp) == "E") lamp.fill(1.0);  // flat (LED) lamp
  else if (!illuminant(su.lamp, lamp)) {
    negScan_ = false;
    return;
  }
  for (int c = 0; c < 3; ++c) {
    scanNorm_[c] = 0;
    for (int l = 0; l < kN; ++l) {
      const double z = (wavelength(l) - su.centreNm[c]) / su.sigmaNm;
      scanSens_[c][l] = lamp[l] * std::exp(-0.5 * z * z);
      if (paperValid_[l]) scanNorm_[c] += scanSens_[c][l];
    }
    if (!(scanNorm_[c] > 0)) {
      negScan_ = false;
      return;
    }
  }
  // the model's own neutral exposure (sRGB grey adapted to the film white), develop chain, no spatial effects
  const Mat3 mD65 = mul(adaptationMatrix(cat16(), kD65x, kD65y, wx_, wy_), srgbToXyz());
  auto dpAt = [&](double ev) {
    const double v = kScanMidGrey * std::exp2(ev);
    return develop(logExposure(exposureScaled(Vec3{v, v, v}, 1.0, &mD65)));
  };
  auto greyAt = [&](double ev) { return scanDensity(dpAt(ev)); };
  scanBase_ = scanDensity({0, 0, 0});  // the clear film: the lowest-density end
  scanGrey_ = greyAt(0.0);
  {  // mid-scale slope: least squares over +-kScanFitEv around the grey
    double sx = 0, sxx = 0, n = 0;
    Vec3 sy{0, 0, 0}, sxy{0, 0, 0};
    for (double ev = -kScanFitEv; ev <= kScanFitEv + 1e-9; ev += 0.25) {
      const double x = ev * 0.30102999566398120;
      const Vec3 d = greyAt(ev);
      sx += x;
      sxx += x * x;
      n += 1;
      for (int c = 0; c < 3; ++c) {
        sy[c] += d[c];
        sxy[c] += x * d[c];
      }
    }
    for (int c = 0; c < 3; ++c) scanGamma_[c] = std::max((n * sxy[c] - sx * sy[c]) / (n * sxx - sx * sx), 0.05);
  }
  scanM_ = {1, 0, 0, 0, 1, 0, 0, 0, 1};
  scanCorr_ = ScanCorr{{0, 0, 0, 0, 0, 0, 0, 0, 0}, {0, 0, 0, 0, 0, 0, 0, 0, 0}, 1.0};
  for (int c = 0; c < 3; ++c) scanCorrX_[c].clear(), scanCorrD_[c].clear();
  {  // neutral balance along the grey ramp: each channel's inverted value is moved onto the geometric mean of the three
    const int nr = int(std::lround(2 * kScanRampEv / 0.25)) + 1;
    std::vector<double> X[3], G(nr);
    for (int i = 0; i < nr; ++i) {
      const Vec3 x = scanInvert(dpAt(-kScanRampEv + 0.25 * i));
      double lg = 0;
      for (int c = 0; c < 3; ++c) {
        X[c].push_back(std::log(std::max(x[c], 1e-12)));
        lg += X[c].back();
      }
      G[i] = lg / 3.0;
    }
    for (int c = 0; c < 3; ++c)
      for (int i = 0; i < nr; ++i) {
        double xv = X[c][i];
        if (i > 0 && xv < scanCorrX_[c].back() + 1e-9) xv = scanCorrX_[c].back() + 1e-9;  // strictly increasing (flat toe / shoulder)
        scanCorrX_[c].push_back(xv);
        scanCorrD_[c].push_back(G[i] - X[c][i]);
      }
  }
  // Lab profile: the ColorChecker patches through exposure -> develop -> scan -> inversion. A lab profiles its scanner once and every colour
  // negative goes through the same matrix (the stocks keep their own dye / sensitivity character, the per-stock part is only the neutral
  // calibration above); setup.perStock fits each stock on its own chart instead (comparison only).
  Vec3 tgt[kScanChartN];
  for (int i = 0; i < kScanChartN; ++i) {
    tgt[i] = scanChartTarget(i);
    scanInv_[i] = scanInvert(develop(logExposure(exposureScaled(tgt[i], 1.0, &mD65))));
  }
  const Vec3* inv = scanInv_;
  if (su.perStock) scanM_ = fitScanProfile(scanInv_, su.de2000, &scanFitDe_);  // matrix only (comparison)
  else {
    scanM_ = su.shared;
    scanCorr_ = su.corr;
    double sum = 0;
    for (int i = 0; i < kScanChartN; ++i)
      sum += scanDeltaE76(scanLabOfRgb(scanProfiled(scanM_, scanCorr_, inv[i])), scanLabOfRgb(scanChartGoal(i)));
    scanFitDe_ = sum / kScanChartN;
  }
  if (const char* dbg = std::getenv("DAPPLE_FILM_SCAN_DEBUG"); dbg && dbg[0] == '2')
    for (int i = 0; i < 24; ++i) {
      const Vec3 o = mul(scanM_, inv[i]);
      std::fprintf(stderr, "  patch %2d tgt %.3f %.3f %.3f inv %.3f %.3f %.3f out %.3f %.3f %.3f\n", i, tgt[i][0], tgt[i][1], tgt[i][2], inv[i][0], inv[i][1], inv[i][2], o[0], o[1], o[2]);
    }
  if (std::getenv("DAPPLE_FILM_SCAN_DEBUG"))
    std::fprintf(stderr, "negscan %s: base %.3f %.3f %.3f gamma %.3f %.3f %.3f grey %.3f %.3f %.3f fit dE76 %.2f M [%.3f %.3f %.3f; %.3f %.3f %.3f; %.3f %.3f %.3f]\n",
                 film_.referenceIlluminant.c_str(), scanBase_[0], scanBase_[1], scanBase_[2], scanGamma_[0], scanGamma_[1], scanGamma_[2], scanGrey_[0],
                 scanGrey_[1], scanGrey_[2], scanFitDe_, scanM_[0], scanM_[1], scanM_[2], scanM_[3], scanM_[4], scanM_[5], scanM_[6], scanM_[7], scanM_[8]);
}

Vec3 FilmModel::printScan(const Vec3& d, Vec3* linRgb) const {
  Vec3 rgb = printScanLinear(d, true);
  if (linRgb) *linRgb = rgb;
  if (p_.io.outputGamutCompress) rgb = compressOutput(cam_, *cmax_, rgb);
  applyPost(rgb);
  return {srgbOetf(rgb[0]), srgbOetf(rgb[1]), srgbOetf(rgb[2])};
}

Vec3 FilmModel::render(const Vec3& rgb) const { return printScan(develop(logExposure(exposure(rgb)))); }

void FilmModel::buildEnlarger(double cc, double mm, double yy) {
  Spec fc, fm, fy;
  dichroicBase(fc, fm, fy);
  auto filtered = [&](double c, double m, double y) {
    const double tc = std::pow(10.0, -c / 100.0), tm = std::pow(10.0, -m / 100.0), ty = std::pow(10.0, -y / 100.0);
    Spec e;
    for (int l = 0; l < kN; ++l)
      e[l] = eEnl_[l] * (1 - (1 - fc[l]) * (1 - tc)) * (1 - (1 - fm[l]) * (1 - tm)) * (1 - (1 - fy[l]) * (1 - ty));
    return e;
  };
  ef_ = filtered(cc, mm, yy);
  // exposure normaliser g (spec 02 s3.5): mid grey through the film (sRGB input, no spatial effects)
  auto geomeanGain = [&](double evScale) {
    const Mat3 m = mul(adaptationMatrix(cat16(), kD65x, kD65y, wx_, wy_), srgbToXyz());
    const Vec3 x = logExposure(exposureScaled(Vec3{0.184, 0.184, 0.184}, evScale, &m));
    // raw (not min-subtracted) curves, no DIR
    Vec3 d;
    for (int c = 0; c < 3; ++c) {
      std::vector<double> raw(nCurve_);
      for (int k = 0; k < nCurve_; ++k) raw[k] = nan0(film_.densityCurves[k * 3 + c]);
      d[c] = lookupTab(raw, lex0_, dlex_, gam_[c] * x[c]);
    }
    const Vec3 R = paperRaw(d, ef_);
    double lg = 0;
    for (int c = 0; c < 3; ++c) lg += std::log(std::max(R[c], 1e-10));
    return 1.0 / std::exp(lg / 3.0);
  };
  const bool comp = p_.enlarger.printExposureCompensation, norm = p_.enlarger.normalizePrintExposure;
  const double ev = std::exp2(p_.camera.exposureCompensationEv);
  if (comp && norm) g_ = geomeanGain(ev);
  else if (comp && !norm) g_ = geomeanGain(ev) / geomeanGain(1.0);
  else if (!comp && norm) g_ = geomeanGain(1.0);
  else g_ = 1.0;
  // preflash
  rawPre_ = {0, 0, 0};
  if (p_.enlarger.preflashExposure > 0) {
    const Spec epf = filtered(p_.enlarger.cFilterNeutral, p_.enlarger.mFilterNeutral + p_.enlarger.preflashMFilterShift,
                              p_.enlarger.yFilterNeutral + p_.enlarger.preflashYFilterShift);
    for (int l = 0; l < kN; ++l) {
      if (!filmValid_[l]) continue;
      const double L = epf[l] * pow10neg(filmBase_[l]);
      for (int c = 0; c < 3; ++c) rawPre_[c] += L * paperS_[c][l];
    }
    for (double& v : rawPre_) v *= p_.enlarger.preflashExposure;
  }
}

// Paper-to-screen mapping after the output gamut compression (stage C, docs/engine/pipeline-architecture.md section 18): the
// displayed paper white (unexposed paper, Dmin; for a film with no print the clear film) maps to scanner.whiteLevel and the
// displayed black (Dmax) to scanner.blackLevel, a linear map of the display light that keeps the colour of every pixel
// (relative colorimetric with black point compensation; the paper base tint survives as far as the gamut compression keeps it).
void FilmModel::buildPostMap() {
  postShoulderM_ = 0;
  postToeL_ = 0;
  const auto& sc = p_.scanner;
  Vec3 dLo, dHi;
  if (negScan_) {  // the clear film is the scanner's black, the densest film its white (the inversion's maximum)
    dLo = {0, 0, 0};
    dHi = dMax_;
  } else if (scanFilm_) {  // the reachable clear film (the lowest density of the curves) and the densest film
    const int fn = int(film_.logExposure.size());
    for (int c = 0; c < 3; ++c) {
      double lo = 1e30, hi = -1e30;
      for (int k = 0; k < fn; ++k) {
        const double v = nan0(film_.densityCurves[k * 3 + c]);
        lo = std::min(lo, v);
        hi = std::max(hi, v);
      }
      dLo[c] = lo;
      dHi[c] = hi;
    }
    const double y0 = scanXyz(dLo)[1], y1 = scanXyz(dHi)[1];
    if (y0 < y1) std::swap(dLo, dHi);  // lowest density = brightest
  } else {
    // print path
    const int pn = int(paperAxis_.size());
    for (int c = 0; c < 3; ++c) {
      double lo = 1e30, hi = -1e30;
      for (int k = 0; k < pn; ++k) {
        const double v = nan0(paper_->densityCurves[k * 3 + c]);
        lo = std::min(lo, v);
        hi = std::max(hi, v);
      }
      dLo[c] = lo;
      dHi[c] = hi;
    }
  }
  auto shown = [&](const Vec3& dp) {
    Vec3 rgb = negScan_ ? negScanRgb(dp, 1.0) : mul(xyzToRgb_, scanXyz(dp));
    if (p_.io.outputGamutCompress) rgb = compressOutput(cam_, *cmax_, rgb);
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
  };
  const double Yw = negScan_ ? shown(dHi) : shown(dLo), Yb = negScan_ ? shown(dLo) : shown(dHi);
  const double lw = sc.whiteCorrection ? srgbEotf(sc.whiteLevel) : Yw;
  // black: 0 = the paper's true relative luminance plus the scanned-negative toe (applyPost), +1 = display black (v4), -1 = a matte lifted black
  const double mix = std::clamp(sc.blackCorrection ? 1.0 : sc.blackMix, -1.0, 1.0);
  postOn_ = Yw > Yb + 1e-6;
  if (!postOn_) {
    postM_ = Yw > 1e-6 ? lw / Yw : 1.0;
    postQ_ = 0.0;
    postOn_ = Yw > 1e-6;
    return;
  }
  const double ybTrue = Yb * lw / Yw;
  const double ybT = mix >= 0 ? ybTrue + (srgbEotf(sc.blackLevel) - ybTrue) * mix : ybTrue + (0.02 - ybTrue) * (-mix);
  postToeL_ = kFilmToeLift * (1.0 - std::fabs(mix));  // -1 is the matte 0.02 as it was, +1 display black
  postToeS_ = kFilmToeWidth;
  postKnee_ = kFilmShoulderKnee;
  postShoulderM_ = kFilmShoulderStrength;
  postM_ = (lw - ybT) / (Yw - Yb);
  postQ_ = ybT - postM_ * Yb;
}

// Scanner black / white correction (spec 02 s3.10), print path only: a linear rescale of the print luminance so that
// the print's black and white reference map to the requested levels, plus the matching paper exposure factor that
// keeps mid-grey where it was.
void FilmModel::buildBlackWhite() {
  postOn_ = false;
  postM_ = 1;
  postQ_ = 0;
  bwOn_ = false;
  bwM_ = 1;
  bwQ_ = 0;
  bwExposure_ = 1;
  const auto& sc = p_.scanner;
  if (!sc.blackCorrection && !sc.whiteCorrection) return;
  if (sc.paperReference) {
    buildPostMap();
    return;
  }
  if (scanFilm_) return;
  const int pn = int(paperAxis_.size());
  for (int c = 0; c < 3; ++c) {
    paperTab_[c].assign(pn, 0.0);
    for (int k = 0; k < pn; ++k) paperTab_[c][k] = nan0(paper_->densityCurves[k * 3 + c]);
  }
  const double x0 = paperAxis_[0], dx = (paperAxis_[pn - 1] - x0) / (pn - 1);
  auto lumaAt = [&](const Vec3& dFilm) {
    const Vec3 R = paperRaw(dFilm, ef_);
    Vec3 dp;
    for (int c = 0; c < 3; ++c) {
      const double e = g_ * R[c] + rawPre_[c];
      dp[c] = lookupTab(paperTab_[c], x0, dx, std::log10(std::max(e, 0.0) + 1e-10));
    }
    return scanXyz(dp)[1];
  };
  const double Yb = lumaAt(dMinFilm_), Yw = lumaAt(dMaxFilm_);
  const double Lb = srgbEotf(sc.blackLevel), Lw = srgbEotf(sc.whiteLevel);
  const double lb = sc.blackCorrection ? Lb : Yb, lw = sc.whiteCorrection ? Lw : Yw;
  bwM_ = (lw - lb) / (Yw - Yb + 1e-10);
  bwQ_ = lb - bwM_ * Yb;
  // exposure side: shift the mid-grey on the channel-mean tabulated paper curve
  std::vector<double> cav(pn), axis(pn);
  for (int k = 0; k < pn; ++k) {
    cav[k] = (paperTab_[0][k] + paperTab_[1][k] + paperTab_[2][k]) / 3.0;
    axis[k] = paperAxis_[k];
    if (k > 0 && cav[k] < cav[k - 1]) cav[k] = cav[k - 1];
  }
  double base = 0;
  int nb = 0;
  for (int l = 0; l < kN; ++l)
    if (!std::isnan(paper_->baseDensity[l])) {
      base += paper_->baseDensity[l];
      ++nb;
    }
  base = nb ? base / nb : 0.0;
  const double dMid = -std::log10(0.184);
  const double YmidP = (0.184 - bwQ_) / bwM_;
  if (YmidP > 0 && std::isfinite(YmidP)) {
    const double dMidP = -std::log10(YmidP);
    const double la = interp1(dMid - base, cav, axis), lbb = interp1(dMidP - base, cav, axis);
    bwExposure_ = std::pow(10.0, lbb - la);
  }
  bwOn_ = true;
}

// Solves the enlarger magenta / yellow filtration for a neutral 18.4 % grey print (Newton on the full
// chain; cyan stays 0), replacing the reference's shipped database.
void FilmModel::solveNeutral() {
  const Vec3 dGrey = dMidDir_;
  auto resid = [&](double m, double y, double r[2]) {
    buildEnlarger(0.0, m, y);
    // grey must be evaluated at EV 0 without preflash/glare: use a neutral copy of the settings
    const double ge = g_;
    (void)ge;
    const Vec3 lin = printScanLinear(dGrey, false);
    const double a = std::max(lin[0], 1e-6), b = std::max(lin[1], 1e-6), c = std::max(lin[2], 1e-6);
    r[0] = std::log(a / b);
    r[1] = std::log(c / b);
  };
  const double evSave = p_.camera.exposureCompensationEv, peSave = pe_, pfSave = p_.enlarger.preflashExposure;
  p_.camera.exposureCompensationEv = 0;
  pe_ = 1.0;
  p_.enlarger.preflashExposure = 0;
  double m = 55, y = 55;
  for (int it = 0; it < 40; ++it) {
    double r0[2], r1[2], r2[2];
    resid(m, y, r0);
    if (std::hypot(r0[0], r0[1]) < 1e-9) break;
    const double h = 0.05;
    resid(m + h, y, r1);
    resid(m, y + h, r2);
    const double a = (r1[0] - r0[0]) / h, b = (r2[0] - r0[0]) / h, c = (r1[1] - r0[1]) / h, d = (r2[1] - r0[1]) / h;
    const double det = a * d - b * c;
    if (std::fabs(det) < 1e-14) break;
    double dm = -(d * r0[0] - b * r0[1]) / det, dy = -(-c * r0[0] + a * r0[1]) / det;
    const double lim = 30.0;
    dm = std::clamp(dm, -lim, lim);
    dy = std::clamp(dy, -lim, lim);
    m += dm;
    y += dy;
    if (std::fabs(dm) < 1e-7 && std::fabs(dy) < 1e-7) break;
  }
  p_.camera.exposureCompensationEv = evSave;
  pe_ = peSave;
  p_.enlarger.preflashExposure = pfSave;
  p_.enlarger.cFilterNeutral = 0;
  p_.enlarger.mFilterNeutral = m;
  p_.enlarger.yFilterNeutral = y;
}

// ---- bake ------------------------------------------------------------------------------------------------

FilmTables FilmModel::bake(BakeTimings* tm) const {
  using Clock = std::chrono::steady_clock;
  auto ms = [](Clock::time_point a, Clock::time_point b) { return std::chrono::duration<double, std::milli>(b - a).count(); };
  const auto t0 = Clock::now();
  FilmTables t;
  bakeInput(t);
  bakeCurves(t);
  const auto t1 = Clock::now();
  bakePrintScan(t);
  const auto t2 = Clock::now();
  if (tm) {
    tm->curvesMs = ms(t0, t1);
    tm->lutMs = ms(t1, t2);
    tm->totalMs = ms(t0, t2);
  }
  return t;
}

// Input stage tables: the 3x3 into the film's balance white and the reflect-padded raw-exposure LUT.
void FilmModel::bakeInput(FilmTables& t) const {
  for (int c = 0; c < 3; ++c) {
    t.mIn[c * 4 + 0] = float(mInImg_[0 * 3 + c]);
    t.mIn[c * 4 + 1] = float(mInImg_[1 * 3 + c]);
    t.mIn[c * 4 + 2] = float(mInImg_[2 * 3 + c]);
    t.mIn[c * 4 + 3] = 0.f;
  }
  const int n = raw_->n;
  t.rawN = n;
  const int pn = n + 2;
  t.raw.assign(std::size_t(pn) * pn * 4, 0.f);
  auto refl = [n](int k) { return k < 0 ? -k : (k >= n ? 2 * (n - 1) - k : k); };
  for (int j = -1; j <= n; ++j)
    for (int i = -1; i <= n; ++i)
      std::memcpy(&t.raw[(std::size_t(j + 1) * pn + (i + 1)) * 4], &raw_->node[(std::size_t(refl(j)) * n + refl(i)) * 4],
                  16);
}

// Density curves, pre-coupler curves and the DIR inhibitor matrix (depend on the film and the DIR parameters only).
void FilmModel::bakeCurves(FilmTables& t) const {
  t.curveN = nCurve_;
  t.curveX0 = float(lex0_);
  t.curveInvDx = float(1.0 / dlex_);
  for (int m = 0; m < 3; ++m) t.gamma[m] = float(gam_[m]);
  t.dn.assign(std::size_t(3) * nCurve_ * 2, 0.f);
  t.d0.assign(std::size_t(3) * nCurve_ * 2, 0.f);
  for (int m = 0; m < 3; ++m)
    for (int k = 0; k < nCurve_; ++k) {
      const int kn = std::min(k + 1, nCurve_ - 1);
      t.dn[(std::size_t(m) * nCurve_ + k) * 2] = float(dn_[m][k]);
      t.dn[(std::size_t(m) * nCurve_ + k) * 2 + 1] = float(dn_[m][kn] - dn_[m][k]);
      t.d0[(std::size_t(m) * nCurve_ + k) * 2] = float(d0_[m][k]);
      t.d0[(std::size_t(m) * nCurve_ + k) * 2 + 1] = float(d0_[m][kn] - d0_[m][k]);
    }
  for (int k = 0; k < 3; ++k) {  // column k of Q: contribution of d_k to (q_R, q_G, q_B)
    for (int m = 0; m < 3; ++m) t.dirQ[k * 4 + m] = float(dirQ_[m * 3 + k]);
    t.dirQ[k * 4 + 3] = 0.f;
  }
  for (int m = 0; m < 3; ++m) t.dirQ0[m] = float(dirQ0_[m]);
}

// film density -> display sRGB, whole print + scan chain (needs the paper; changes with the enlarger filtration)
void FilmModel::bakePrintScan(FilmTables& t, int lutN) const {
  // film density -> display sRGB, whole print + scan chain
  const int N = lutN > 0 ? lutN : p_.settings.lutResolution;
  t.lutN = N;
  for (int c = 0; c < 3; ++c) {
    t.dmin[c] = float(dMinFilm_[c]);
    t.dscale[c] = float(1.0 / (dMaxFilm_[c] - dMinFilm_[c]));
  }
  t.lut.assign(std::size_t(N) * N * N * 4, 0.f);
  parallelFor(
      N * N,
      [&](int row) {
        const int k = row / N, j = row % N;
        for (int i = 0; i < N; ++i) {
          const Vec3 d{dMinFilm_[0] + (dMaxFilm_[0] - dMinFilm_[0]) * i / (N - 1),
                       dMinFilm_[1] + (dMaxFilm_[1] - dMinFilm_[1]) * j / (N - 1),
                       dMinFilm_[2] + (dMaxFilm_[2] - dMinFilm_[2]) * k / (N - 1)};
          const Vec3 o = printScan(d);
          float* dst = &t.lut[((std::size_t(k) * N + j) * N + i) * 4];
          dst[0] = float(o[0]);
          dst[1] = float(o[1]);
          dst[2] = float(o[2]);
        }
      },
      4);
  {
    const Vec3 wr = mul(xyzToRgb_, xyzIll_);
    for (int c = 0; c < 3; ++c) t.glareRgb[c] = float(wr[c]);
    const auto& gl = p_.printRender.glare;
    t.glareRgb[3] = (!scanFilm_ && gl.active && gl.percent > 0 && !p_.debug.deactivateStochasticEffects) ? float(gl.percent / 100.0) : 0.f;
  }
  // split print path for the enlarger diffusion filter (spec 03 s6.1): blur acts on the linear paper exposure
  if (!scanFilm_ && p_.enlarger.diffusionFilter.active) {
    t.split = true;
    t.lut1.assign(std::size_t(N) * N * N * 4, 0.f);
    parallelFor(
        N * N,
        [&](int row) {
          const int k = row / N, j = row % N;
          for (int i = 0; i < N; ++i) {
            const Vec3 d{dMinFilm_[0] + (dMaxFilm_[0] - dMinFilm_[0]) * i / (N - 1),
                         dMinFilm_[1] + (dMaxFilm_[1] - dMinFilm_[1]) * j / (N - 1),
                         dMinFilm_[2] + (dMaxFilm_[2] - dMinFilm_[2]) * k / (N - 1)};
            const Vec3 e = printExposure(d);
            float* dst = &t.lut1[((std::size_t(k) * N + j) * N + i) * 4];
            for (int c = 0; c < 3; ++c) dst[c] = float(std::log10(std::max(e[c], 0.0) + 1e-10));
          }
        },
        4);
    const int pn = int(paperAxis_.size());
    t.paperN = pn;
    t.paperX0 = float(paperAxis_[0]);
    t.paperInvDx = float((pn - 1) / (paperAxis_[pn - 1] - paperAxis_[0]));
    t.paperCurve.assign(std::size_t(3) * pn * 2, 0.f);
    Vec3 lo{1e30, 1e30, 1e30}, hi{-1e30, -1e30, -1e30};
    for (int c = 0; c < 3; ++c)
      for (int k = 0; k < pn; ++k) {
        const int kn = std::min(k + 1, pn - 1);
        t.paperCurve[(std::size_t(c) * pn + k) * 2] = float(paperCurve_[c][k]);
        t.paperCurve[(std::size_t(c) * pn + k) * 2 + 1] = float(paperCurve_[c][kn] - paperCurve_[c][k]);
        lo[c] = std::min(lo[c], paperCurve_[c][k]);
        hi[c] = std::max(hi[c], paperCurve_[c][k]);
      }
    for (int c = 0; c < 3; ++c) {
      t.dminS[c] = float(lo[c]);
      t.dscaleS[c] = float(1.0 / std::max(hi[c] - lo[c], 1e-6));
    }
    t.lut3.assign(std::size_t(N) * N * N * 4, 0.f);
    parallelFor(
        N * N,
        [&](int row) {
          const int k = row / N, j = row % N;
          for (int i = 0; i < N; ++i) {
            const Vec3 dp{lo[0] + (hi[0] - lo[0]) * i / (N - 1), lo[1] + (hi[1] - lo[1]) * j / (N - 1),
                          lo[2] + (hi[2] - lo[2]) * k / (N - 1)};
            const Vec3 o = scanOut(dp);
            float* dst = &t.lut3[((std::size_t(k) * N + j) * N + i) * 4];
            for (int c = 0; c < 3; ++c) dst[c] = float(o[c]);
          }
        },
        4);
  }
  t.srgbDecode.resize(4097);
  for (int i = 0; i <= 4096; ++i) t.srgbDecode[i] = float(srgbEotf(double(i) / 4096.0));
}

// Re-balances the print for new enlarger filtration shifts without rebuilding the film side. The neutral filtration
// solved at construction does not depend on the shifts, so the result equals a model constructed with these shifts.
void FilmModel::rebalance(double mShift, double yShift) {
  if (scanFilm_) return;
  p_.enlarger.mFilterShift = mShift;
  p_.enlarger.yFilterShift = yShift;
  buildEnlarger(p_.enlarger.cFilterNeutral, p_.enlarger.mFilterNeutral + p_.enlarger.mFilterShift,
                p_.enlarger.yFilterNeutral + p_.enlarger.yFilterShift);
  buildBlackWhite();
}

}  // namespace dapple::film::detail
