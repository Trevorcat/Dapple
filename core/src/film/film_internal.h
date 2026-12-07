#pragma once
// Internal pieces of the spectral film engine (not part of the public API; see dapple/film.h).
// Everything here is double precision "reference math". The per-pixel run path lives in
// film_kernels_impl.inc and only ever sees the float tables produced by film_model.cpp.

#include <atomic>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <memory>
#include <new>
#include <string>
#include <vector>

#if defined(_WIN32)
#include <malloc.h>
#endif

#include "dapple/film.h"

namespace dapple::film::detail {

constexpr int kN = 81;           // spectral samples, 380..780 nm step 5
constexpr double kWl0 = 380.0;   // nm
constexpr double kWlStep = 5.0;  // nm
constexpr double kPi = 3.14159265358979323846;

using Vec3 = std::array<double, 3>;
using Mat3 = std::array<double, 9>;  // row-major
using Spec = std::array<double, kN>;

inline double wavelength(int i) { return kWl0 + kWlStep * i; }

Mat3 mul(const Mat3& a, const Mat3& b);
Vec3 mul(const Mat3& a, const Vec3& v);
Mat3 inverse(const Mat3& m);
Mat3 diag(const Vec3& d);

// --- standard colorimetry ----------------------------------------------------------------------
const Spec& cmf(int channel);  // CIE 1931 2-degree observer x,y,z bar on the 81-sample grid
// Illuminant by label ("D50","D55","D65","K75P","T","TH-KG3","TH-KG3-L","BBnnnn"), mean-normalised
// to 1. Returns false for unknown labels.
bool illuminant(const std::string& label, Spec& out);
Spec kg3Transmittance();
Vec3 xyzOfWhite(double x, double y);                      // Y = 1
Vec3 illuminantXyz(const Spec& e);                        // sum(E cmf)/sum(E ybar), Y = 1
void xyOfXyz(const Vec3& xyz, double& x, double& y);
Mat3 adaptationMatrix(const Mat3& cone, double xs, double ys, double xd, double yd);
const Mat3& cat16();
const Mat3& cat02();
const Mat3& prophotoToXyz();   // library-rounded matrix, native white D50
const Mat3& srgbToXyz();
const Mat3& xyzToSrgb();
constexpr double kD50x = 0.3457, kD50y = 0.3585;   // ProPhoto native white
constexpr double kD65x = 0.3127, kD65y = 0.3290;   // sRGB native white

// Pure-filter model of the dichroic colour head (Kodak CC units), per-wavelength transmittance of
// the C, M and Y filters in the pass band model "F/2 + 1/2".
void dichroicBase(Spec& fc, Spec& fm, Spec& fy);

double srgbOetf(double v);
double srgbEotf(double v);

// --- spectral upsampling (chromaticity -> smooth emission spectrum) ---------------------------------
struct SpectrumCoeffs {
  double a[3];
  double norm;  // 1 / sum(s * (xbar+ybar+zbar))
};
void spectrumFromCoeffs(const double a[3], Spec& s);  // unnormalised sigmoid spectrum in (0,1)
inline void tcToXy(double tc0, double tc1, double& x, double& y) {
  const double r = std::sqrt(std::max(tc0, 0.0));
  x = 1.0 - r;
  y = tc1 * r;
}
inline void xyToTc(double x, double y, double& tc0, double& tc1) {
  const double d = 1.0 - x;
  tc0 = std::min(std::max(d * d, 0.0), 1.0);
  tc1 = std::min(std::max(y / std::max(d, 1e-10), 0.0), 1.0);
}
// Fits the whole table (single thread, ~1 s for n = 192). Deterministic.
UpsampleTable generateUpsampleTable(int n);

// --- output gamut compression (CAM16-UCS), double precision ---------------------------------------
struct Cam16 {
  Cam16();  // viewing conditions of sRGB output (adapting white D65, L_A 64, Y_b 20, average surround)
  void forward(const Vec3& xyz, double& J, double& a, double& b) const;  // xyz in 0..1 (Y=1 white)
  Vec3 inverse(double Jp, double ap, double bp) const;
  double Fl, nbb, ncb, z, n, c, nc, D, Aw;
  Vec3 rgbw, drgb;
};
CmaxTable buildCmaxTable();  // 64 x 720, parallel
// Gamut-compresses a linear sRGB triple (default algorithm "cam16ucs" of the spec, section 4.5.3).
Vec3 compressOutput(const Cam16& cam, const CmaxTable& tab, const Vec3& rgb);

// --- film model ---------------------------------------------------------------------------------
// Float run tables: plain flat arrays laid out like textures so the same stages can be ported 1:1 to
// Vulkan/Metal (see docs/film/architecture.md). Built by FilmModel::bake().
template <class T, std::size_t Align = 64>
struct AlignedAlloc {
  using value_type = T;
  AlignedAlloc() = default;
  template <class U>
  AlignedAlloc(const AlignedAlloc<U, Align>&) {}
  template <class U>
  struct rebind {
    using other = AlignedAlloc<U, Align>;
  };
  T* allocate(std::size_t n) {
    const std::size_t bytes = (n * sizeof(T) + Align - 1) / Align * Align;
#if defined(_WIN32)
    void* p = _aligned_malloc(bytes, Align);
#else
    void* p = nullptr;
    if (posix_memalign(&p, Align, bytes) != 0) p = nullptr;
#endif
    if (!p) throw std::bad_alloc();
    return static_cast<T*>(p);
  }
  void deallocate(T* p, std::size_t) {
#if defined(_WIN32)
    _aligned_free(p);
#else
    std::free(p);
#endif
  }
  template <class U>
  bool operator==(const AlignedAlloc<U, Align>&) const { return true; }
  template <class U>
  bool operator!=(const AlignedAlloc<U, Align>&) const { return false; }
};
using AVec = std::vector<float, AlignedAlloc<float>>;

// Parameter digest of FilmSimulator::setParams (stock specifics, preview mode, debug switches), exposed for the engine.
void digestParams(FilmParams& p, const FilmStock& film);

// Generation counter bumped by film::trimMemory(): per-thread scratch buffers notice it on their next use.
inline std::atomic<unsigned>& scratchGeneration() {
  static std::atomic<unsigned> g{0};
  return g;
}

// Per-thread scratch buffer: 64 B aligned, grows on demand, and shrinks back (instead of pinning the high-water mark
// for the process lifetime) when a request is 4x smaller than a large buffer, or after trimMemory().
struct Scratch {
  AVec v;
  unsigned gen = 0;
  float* get(std::size_t n) {
    const unsigned g = scratchGeneration().load(std::memory_order_relaxed);
    const bool shrink = gen != g || (v.size() > (std::size_t(1) << 22) && v.size() > 4 * n);
    if (shrink || v.size() < n) {
      AVec fresh(n);
      v.swap(fresh);
      gen = g;
    }
    return v.data();
  }
};

struct FilmTables {
  // input stage
  float mIn[12] = {};  // columns of the 3x3 (linear ProPhoto -> XYZ in the film's balance white) as float4
  int rawN = 0;        // raw LUT nodes per axis (192)
  AVec raw;  // (rawN+2)^2 float4, reflect-padded by 1 node; index [(j+1)*(rawN+2) + (i+1)]
  // density curves
  int curveN = 256;
  float curveX0 = -3.f, curveInvDx = 255.f / 7.f;
  float gamma[4] = {1, 1, 1, 1};
  AVec dn;  // [3][curveN] float2 (value, slope to next node)
  AVec d0;  // same layout, pre-coupler curves
  float dirQ[12] = {};    // q = Q d + q0 : column k (contribution of d_k) as float4
  float dirQ0[4] = {};
  // print + scan, whole chain baked: film density -> encoded display sRGB
  int lutN = 0;
  float dmin[4] = {}, dscale[4] = {};  // grid coordinate = (d - dmin) * dscale * (lutN-1)
  AVec lut;              // lutN^3 float4, index ((iy*N + im)*N + ic): C fastest, then M, then Y
  AVec srgbDecode;       // 4097 entries: encoded -> linear (helper for scan-stage hooks)
  float glareRgb[4] = {1, 1, 1, 0};  // linear display RGB of the viewing white (Y = 1); [3] = mean glare baked into the LUT (fraction of white)
  // Split print path (only baked when the enlarger diffusion filter is active): film density -> log10 paper exposure (3-D LUT, same grid
  // as `lut`), paper density curves (1-D), paper density -> display sRGB (3-D LUT over [dminS, dmaxS]).
  bool split = false;
  AVec lut1;
  int paperN = 0;
  float paperX0 = 0, paperInvDx = 0;
  AVec paperCurve;  // [3][paperN] float2 (value, slope to next node)
  float dminS[4] = {}, dscaleS[4] = {};
  AVec lut3;
};

struct BakeTimings {
  double rawLutMs = 0, curvesMs = 0, neutralMs = 0, lutMs = 0, totalMs = 0;
};

// Raw-exposure LUT per film: R[tc0 index i][tc1 index j] = per-unit-brightness exposure of the three layers.
struct RawLut {
  int n = 0;
  std::vector<float> node;  // n*n*4 (R,G,B,0); index (j*n + i)*4
};
struct RawLutParams {
  bool window = true, surface = false, gamut = true;
  double knee[3] = {0.0, 1.0, 6.0};
  double uv[3] = {0, 410, 8}, ir[3] = {0, 675, 15};
};
// wx, wy: chromaticity of the film's reference illuminant; mIn: ProPhoto -> XYZ(film white) matrix.
std::shared_ptr<RawLut> bakeRawLut(const FilmStock& film, const UpsampleTable& up, const RawLutParams& rp,
                                   const Spec& iRef, double wx, double wy, const Mat3& mIn);

// Lab scanner of a colour negative with no print (film_model.cpp, docs/engine/pipeline-architecture.md section 18.x). The setup holds the
// shipped constants; tests may change it to compare candidates (not thread safe, single threaded test code only).
// Hue-sectored correction of the scanner profile: in Oklab of the matrix output (linear sRGB primaries) the hue is rotated by dh(h) degrees and the
// chroma scaled by exp(lk(h)); both are periodic Fourier series (harmonics 0..4: a0, a1, b1, ... a4, b4) of the Oklab hue h, ramped in by
// w = c^2 / (c^2 + c0^2) with c = chroma / lightness (exposure independent; greys stay exactly grey), lightness unchanged.
constexpr int kScanHarm = 4, kScanCorrN = 2 * kScanHarm + 1;  // harmonics 1..4: cos / sin pairs after the mean
struct ScanCorr {
  double dh[kScanCorrN];  // degrees
  double lk[kScanCorrN];  // ln of the chroma scale
  double c0;
};
struct ScanSetup {
  double centreNm[3];
  double sigmaNm;
  const char* lamp;
  bool de2000;    // the profile fit minimises CIEDE2000 (else CIE76)
  bool perStock;  // fit the 3x3 on each stock's own chart (the first version) instead of the shared lab profile
  double memoryWeight;  // weight of the skin / sky / foliage patches (and their pastel mixes) in the profile fit
  double ridge;         // penalty on the off-diagonal entries of the profile (keeps the unmixing gentle, in colour-difference units per unit squared)
  Mat3 shared;    // the shared lab profile: one matrix for every colour negative
  ScanCorr corr;  // ... and its hue-sectored correction (after the matrix)
};
ScanSetup& scanSetup();
constexpr int kScannerNeutral = 2;  // scannerProfileId of "neutral": no scanner rendering
constexpr int kScanChartN = 114;  // 24 ColorChecker patches + 18 chromatic ones at half saturation + the same 18 as light tints (skies, pastel colours of real photos) + 54 cyan-blue (Lab hues 170..290 deg, 3 lightnesses, 2 chromas)
Vec3 scanChartTarget(int i);                        // linear sRGB of training patch i (0..23 the chart, 24..41 chart patch i-24 mixed 50 % with its own grey, 42..59 chart patch i-42 mixed 50 % with light grey, 60..113 cyan-blue)
Vec3 scanChartGoal(int i);                          // what the scanner should deliver: the patch with the scanner tone curve on its luminance
Vec3 scanProfiled(const Mat3& m, const ScanCorr& cr, const Vec3& inv);  // tone(correct(m * inv)): scanner output (linear) for inverted values inv
void scanSaturate(double s, double r[3]);  // the scanner's saturation setting: Oklab chroma x 1.4^s, ramped in from neutral like scanCorrect (s == 0: untouched)
void scanCorrect(const ScanCorr& cr, double r[3]);  // the hue-sectored correction on linear scanner RGB (Oklab hue / chroma, lightness kept, grey exact)
Vec3 scanLabOfRgb(const Vec3& linRgb);              // CIELAB (D65 white) of a linear sRGB colour
double scanDeltaE76(const Vec3& a, const Vec3& b);  // Lab, Lab
double scanDeltaE2000(const Vec3& a, const Vec3& b);
// Matrix with row sums 1 that maps the inverted chart values onto the chart (least squares start, pattern search on the colour difference).
// With corr != nullptr the hue-sectored correction is fitted jointly with the matrix (starting from *corr). mStart != nullptr holds the matrix at *mStart and fits the correction only; nFit limits the fit to the first nFit training patches.
Mat3 fitScanProfile(const Vec3 inv[kScanChartN], bool de2000, double* meanDe = nullptr, ScanCorr* corr = nullptr, const Mat3* mStart = nullptr, int nFit = kScanChartN);

// Double precision model. Owns everything derived from (stocks, non-spatial params).
class FilmModel {
 public:
  FilmModel(const FilmStock& film, const FilmStock* paper, const FilmParams& digested, const UpsampleTable& up,
            const CmaxTable& cmax, std::shared_ptr<const RawLut> raw);
  bool ok() const { return err_.empty(); }
  const std::string& error() const { return err_; }
  const FilmParams& effective() const { return p_; }  // with neutral filters resolved

  // ---- reference ("direct") evaluation, used as the test oracle ----
  Vec3 exposure(const Vec3& rgbProPhoto) const;                       // linear film exposure, EV applied
  Vec3 exposureScaled(const Vec3& rgbProPhoto, double scale, const Mat3* m = nullptr) const;
  Vec3 logExposure(const Vec3& e) const;                              // log10(max(e,0)+1e-10)
  Vec3 develop(const Vec3& x) const;                                  // density with DIR (uniform field)
  Vec3 developPlain(const Vec3& x) const;                             // density without DIR
  Vec3 printScan(const Vec3& d, Vec3* linRgb = nullptr) const;        // density -> encoded display sRGB
  Vec3 printExposure(const Vec3& d) const;  // linear paper exposure (before the enlarger diffusion filter and log10)
  Vec3 scanOut(const Vec3& paperDensity) const;  // paper density -> encoded display sRGB
  Vec3 render(const Vec3& rgbProPhoto) const;                         // whole chain, double precision
  Vec3 midGreyDensity() const { return dMidDir_; }
  double printGain() const { return g_; }
  Vec3 paperDensityOf(const Vec3& logE) const { return paperDensity(logE); }

  FilmTables bake(BakeTimings* t = nullptr) const;
  // The three parts of bake() (engine film table nodes bake and cache them separately). bakeInput: mIn + padded raw LUT;
  // bakeCurves: density / pre-coupler curves + DIR matrix (identical for a model built without paper); bakePrintScan:
  // 33^3 print + scan LUT, glare white, sRGB decode (and the split-path tables).
  void bakeInput(FilmTables& t) const;
  void bakeCurves(FilmTables& t) const;
  void bakePrintScan(FilmTables& t, int lutN = 0) const;  // lutN > 0: nodes per axis instead of settings.lutResolution (coarse tables while a slider moves)
  // Changes the enlarger filtration shifts (warmth / tint) without re-running the neutral solve.
  void rebalance(double mShift, double yShift);
  // Print exposure multiplier (paper exposure; for a scanned / projected film: 1 / pe is the lamp gain). Takes effect on the
  // next bake*(); the match solver (film_match.h) drives it as 2^-printEv.
  void setPrintExposure(double pe) { pe_ = pe; }
  // Paper black mix (scanner.blackMix) for the next bake*(); rebuilds the paper-to-screen mapping.
  // Film white balance: the scene illuminant (CIE xy, 0 = none) and the CAT16 degree of adaptation of the image path's input matrix (mInImg_)
  // for the next bakeInput(); D = 1 (or no illuminant) is exactly the film's own balance.
  void setInputAdaptation(double sx, double sy, double degree) {
    p_.camera.sceneWhiteX = sx;
    p_.camera.sceneWhiteY = sy;
    p_.camera.adaptationDegree = degree;
    buildInputMatrix();
  }
  // The scanner's saturation setting (FilmParams::scannerSat) for the next bake*(): a run-time knob of the scan table, no rebuild.
  void setScanSat(double s) { scanSat_ = s; }
  void setBlackMix(double mix) {
    p_.scanner.blackMix = mix;
    buildBlackWhite();
  }

 private:
  void init();
  Vec3 paperRaw(const Vec3& d, const Spec& ef) const;
  Vec3 scanXyz(const Vec3& dp) const;
  Vec3 paperDensity(const Vec3& logE) const;
  Vec3 printScanLinear(const Vec3& d, bool glare) const;
  Vec3 scanLinear(const Vec3& dp, bool glare) const;
  void solveNeutral();
  void buildCurves();
  void buildEnlarger(double cNeutral, double mCC, double yCC);

  const FilmStock& film_;
  const FilmStock* paper_;
  FilmParams p_;
  std::string err_;
  const CmaxTable* cmax_;
  Cam16 cam_;

  // filming
  Mat3 mIn_{};
  Mat3 mInImg_{};  // the image path's input matrix: mIn_, or with the scene illuminant partly adapted (camera.sceneWhite / adaptationDegree)
  double wx_ = 0, wy_ = 0;
  Spec iRef_{};
  std::shared_ptr<const RawLut> raw_;
  std::vector<double> dn_[3], d0_[3];
  double lex0_ = -3, dlex_ = 7.0 / 255.0;
  int nCurve_ = 256;
  Mat3 dirM_{};
  Vec3 dMax_{};
  Mat3 dirQ_{};
  Vec3 dirQ0_{};
  Vec3 gam_{1, 1, 1};
  bool dirActive_ = false;
  // print / scan media
  bool scanFilm_ = false;
  std::array<bool, kN> filmValid_{}, paperValid_{};
  Spec filmDye_[3]{}, filmBase_{}, paperDye_[3]{}, paperBase_{}, paperS_[3]{};
  Spec eEnl_{}, eView_{}, ef_{};
  Vec3 xyzIll_{};
  double normView_ = 1;
  Mat3 xyzToRgb_{};  // CAT02(view white -> D65) then XYZ->sRGB
  double g_ = 1, pe_ = 1;
  // scanner black / white correction (print path, spec 02 s3.10)
  bool bwOn_ = false;
  bool postOn_ = false;  // paper-to-screen mapping after the gamut compression (scanner.paperReference)
  double postM_ = 1, postQ_ = 0;
  double slideWhiteY_ = 0;  // positive stock scanned directly: luminance of the clear film (Dmin), the scan white reference
  double postKnee_ = 1, postShoulderM_ = 0, postToeL_ = 0, postToeS_ = 1;  // highlight shoulder of the paper-to-screen mapping
  void applyPost(Vec3& rgb) const;
  double bwM_ = 1, bwQ_ = 0, bwExposure_ = 1;
  std::vector<double> paperTab_[3];
  void buildBlackWhite();
  void buildPostMap();
  Vec3 rawPre_{};
  std::vector<double> paperAxis_, paperCurve_[3];
  void buildInputMatrix();
  Vec3 dMidDir_{};
  Vec3 dMinFilm_{}, dMaxFilm_{};
  Vec3 dMinScan_{}, dMaxScan_{};

  // Lab scanner for a colour negative with no print (docs/engine/pipeline-architecture.md section 18): narrow-band channel densities of the
  // developed film are inverted per channel (base / slope calibrated on the stock's own grey ramp), neutral-balanced along the ramp,
  // profiled to sRGB with one 3x3 matrix (row sums 1) and passed through the scanner's default tone curve.
  bool negScan_ = false;
  double scanSat_ = 0.0;      // scanner saturation setting, -1..1 (scanSaturate); 0 = skipped
  int scannerId_ = 2;        // lab rendering after the neutral scan (scannerProfileId; 2 = none)
  Spec scanSens_[3]{};        // scanner lamp * channel sensitivity
  double scanNorm_[3]{};      // the lamp through clear air
  Vec3 scanBase_{}, scanGamma_{}, scanGrey_{};  // clear-film density, mid-scale slope (density per log10 exposure), 18 % grey density
  std::vector<double> scanCorrX_[3], scanCorrD_[3];  // grey-ramp balance: ln(inverted value) -> ln correction
  Mat3 scanM_{};
  ScanCorr scanCorr_{};
  Vec3 scanInv_[kScanChartN]{};
  double scanFitDe_ = 0;
  void buildNegScan();
  Vec3 scanDensity(const Vec3& dp) const;
  Vec3 scanInvert(const Vec3& dp) const;
  Vec3 negScanRgb(const Vec3& dp, double gain) const;

 public:
  bool negativeScan() const { return negScan_; }
  Vec3 scanSlope() const { return scanGamma_; }
  Vec3 scanBaseDensity() const { return scanBase_; }
  double scanFitDeltaE() const { return scanFitDe_; }
  const Vec3* scanChartInverted() const { return scanInv_; }  // the chart through exposure, develop, scan, inversion (before the profile)
  Mat3 scanProfile() const { return scanM_; }
  ScanCorr scanCorrection() const { return scanCorr_; }
};

}  // namespace dapple::film::detail
