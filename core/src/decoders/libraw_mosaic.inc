// decodeRawMosaic / finishMosaicRgb / fileContentKey (dapple/mosaic.h). Included at the end of libraw_decoder.cpp, inside namespace dapple, so
// it shares the helpers of that file (PathDatastream, readMetadata, the DNG opcode glue). The black / white / multiplier arithmetic mirrors
// LibRaw's adjust_bl, scale_colors and convert_to_rgb (output_color 4, use_camera_wb, highlight 0, no auto brightness) so that the Demosaic
// node's scaling reproduces what the RGB path feeds into LibRaw's own demosaic. Docs: pipeline-architecture.md section 32.

void fileContentKey(const std::filesystem::path& path, std::uint64_t out[2]) {
  std::uint64_t a = 1469598103934665603ull, b = 0x9E3779B97F4A7C15ull;
  auto feed = [&](const unsigned char* p, std::size_t n) {
    for (std::size_t i = 0; i < n; ++i) {
      a = (a ^ p[i]) * 1099511628211ull;
      b = (b + p[i] + 1) * 0xff51afd7ed558ccdull;
      b ^= b >> 29;
    }
  };
  std::error_code ec;
  const std::uint64_t sz = std::filesystem::file_size(path, ec);
  feed(reinterpret_cast<const unsigned char*>(&sz), sizeof sz);
  std::ifstream f(path, std::ios::binary);
  std::vector<unsigned char> buf(65536);
  if (f.read(reinterpret_cast<char*>(buf.data()), std::streamsize(buf.size())) || f.gcount() > 0) feed(buf.data(), std::size_t(f.gcount()));
  if (sz > 2 * buf.size()) {
    f.clear();
    f.seekg(std::streamoff(sz - buf.size()));
    if (f.read(reinterpret_cast<char*>(buf.data()), std::streamsize(buf.size())) || f.gcount() > 0) feed(buf.data(), std::size_t(f.gcount()));
  }
  out[0] = a;
  out[1] = b;
}

namespace {
// LibRaw::adjust_bl on the values the decoder left after unpack(): folds the repeat pattern and the common level, returns the common black
// (what scale_colors subtracts from `maximum`), the per-colour levels (which include it) and the reduced repeat pattern.
struct BlackNorm {
  int cb[4] = {0, 0, 0, 0};
  int black = 0, br = 0, bc = 0;
  std::vector<int> pat;
};
BlackNorm normalizeBlack(LibRaw& raw, bool bayerFilters) {
  const auto& C = raw.imgdata.color;
  BlackNorm n;
  n.black = int(C.black);
  for (int c = 0; c < 4; ++c) n.cb[c] = int(C.cblack[c]);
  n.br = int(C.cblack[4]), n.bc = int(C.cblack[5]);
  const bool hasPat = n.br > 0 && n.bc > 0 && n.br * n.bc <= int(LIBRAW_CBLACK_SIZE) - 6;
  if (!hasPat) n.br = n.bc = 0;
  for (int i = 0; i < n.br * n.bc; ++i) n.pat.push_back(int(C.cblack[6 + i]));
  if (bayerFilters && (n.br + 1) / 2 == 1 && (n.bc + 1) / 2 == 1) {
    int clrs[4], lastg = -1, gcnt = 0;
    for (int c = 0; c < 4; ++c) {
      clrs[c] = raw.COLOR(c / 2, c % 2);
      if (clrs[c] == 1) ++gcnt, lastg = c;
    }
    if (gcnt > 1 && lastg >= 0) clrs[lastg] = 3;
    for (int c = 0; c < 4; ++c) n.cb[clrs[c] & 3] += n.pat.empty() ? 0 : n.pat[std::size_t(c / 2 % n.br * n.bc + c % 2 % n.bc)];
    n.br = n.bc = 0;
    n.pat.clear();
  } else if (!bayerFilters && n.br == 1 && n.bc == 1) {  // Fuji RAF dng
    for (int c = 0; c < 4; ++c) n.cb[c] += n.pat[0];
    n.br = n.bc = 0;
    n.pat.clear();
  }
  int i = n.cb[3];
  for (int c = 0; c < 3; ++c) i = std::min(i, n.cb[c]);
  for (int c = 0; c < 4; ++c) n.cb[c] -= i;
  n.black += i;
  if (n.br && n.bc) {
    int m = n.pat[0];
    for (int v : n.pat) m = std::min(m, v);
    bool nonz = false;
    for (int& v : n.pat) nonz |= ((v -= m) != 0);
    n.black += m;
    if (!nonz) n.br = n.bc = 0, n.pat.clear();
  }
  for (int c = 0; c < 4; ++c) n.cb[c] += n.black;
  return n;
}

int lcmInt(int a, int b) { return a / gcdInt(a, b) * b; }

// LibRaw's OpenMP team (the ARW 2.3 rows of LibRaw patch 2, the Fuji compressed strips): one thread per cpu, each bound to its own cpu, the performance
// cores first (OMP_PLACES / OMP_PROC_BIND, read by libomp once, at the first OpenMP construct of the process; values the user set are kept). Unbound, the
// threads of a decompression that lasts a few tens of ms stay where the scheduler started them, often on the efficiency cores of a big.LITTLE phone:
// Redmi (4 + 4), 26 MP ARW 2.3 unpack 156 - 626 ms unbound, 68 - 70 ms bound; 26 MP Fuji compressed 1100 ms unbound, 640 ms bound. Linux / Android
// with performance and efficiency cores only (elsewhere nothing changes). True when the team is bound: the caller then runs LibRaw's unpack on a thread
// of its own, so that the binding of the team's primary thread never sticks to the caller's thread.
bool bindLibRawThreads() {
#if defined(DAPPLE_SYSPERF_LINUX) && !defined(__APPLE__)
  static const bool bound = [] {
    if (std::getenv("DAPPLE_LIBRAW_BIND") && std::strcmp(std::getenv("DAPPLE_LIBRAW_BIND"), "off") == 0) return false;
    const sys::Topology& t = sys::topology();
    if (!t.hetero()) return false;
    std::string places;
    for (const std::vector<int>* v : {&t.perf, &t.efficient})
      for (int c : *v) places += "{" + std::to_string(c) + "},";
    places.pop_back();
    ::setenv("OMP_PLACES", places.c_str(), 0);
    ::setenv("OMP_PROC_BIND", "close", 0);
    ::setenv("KMP_WARNINGS", "false", 0);  // a parked core (core control on a phone) is not a place: libomp would print a warning for it
    return true;
  }();
  return bound;
#else
  return false;
#endif
}
}  // namespace

Result<RawPreparationInfo> probeRawPreparation(const std::filesystem::path& path) {
  PathDatastream stream(path);if(!stream.valid())return fail("Cannot open "+pathToUtf8(path));
  auto raw=std::make_unique<LibRaw>();
  if(int rc=raw->open_datastream(&stream);rc!=LIBRAW_SUCCESS)return fail("LibRaw open failed: "+std::string(libraw_strerror(rc)));
  RawPreparationInfo info;const auto& id=raw->imgdata.idata;const auto& sizes=raw->imgdata.sizes;
  auto* internal=raw->get_internal_data_pointer();libraw_decoder_info_t decoder{};
  raw->get_decoder_info(&decoder);
  info.rawWidth=sizes.raw_width;info.rawHeight=sizes.raw_height;info.activeWidth=sizes.width;info.activeHeight=sizes.height;
  info.metadataBytes=internal->unpacker_data.meta_length;
  if(raw->is_floating_point()||id.colors!=3||!(id.filters==9||id.filters>1000)||
      (decoder.decoder_flags&(LIBRAW_DECODER_OWNALLOC|LIBRAW_DECODER_3CHANNEL|LIBRAW_DECODER_LEGACY_WITH_MARGINS|LIBRAW_DECODER_UNSUPPORTED_FORMAT|LIBRAW_DECODER_NOTSET))){
    info.reason="non-scalar, floating or decoder-owned unpack layout";return info;
  }
  if(internal->internal_output_params.fuji_width){info.reason="rotated unpack allocation layout";return info;}
  // Match LibRaw unpack.cpp's allocation extent, including hidden margins,
  // its eight extra rows and any larger declared row pitch. Never infer this
  // from the active sensor rectangle alone.
  info.rawWidth=std::max(int(sizes.raw_width),int(sizes.width)+int(sizes.left_margin));
  info.rawHeight=std::max(int(sizes.raw_height),int(sizes.height)+int(sizes.top_margin));
  if(info.rawWidth<=0||info.rawHeight<=0||info.rawWidth>65535||info.rawHeight>65535||info.activeWidth<=0||info.activeHeight<=0){info.reason="invalid unpack extent";return info;}
  info.rowBytes=std::max<std::uint64_t>(sizes.raw_pitch,std::uint64_t(info.rawWidth)*2);
  info.rawAllocationBytes=info.rowBytes*(std::uint64_t(info.rawHeight)+8);
  info.mosaicCopyBytes=std::uint64_t(info.activeWidth)*info.activeHeight*2;
  // Planning allowance: the raw allocation and final mosaic coexist; reserve
  // three additional raw-size work areas plus fixed decoder/tile workspace.
  // This is deliberately not the RGB/dcraw 30 B/active-pixel model. Actual
  // high-water measurements remain necessary for each unpack family.
  info.planningPeakBytes=info.rawAllocationBytes*4+info.mosaicCopyBytes+info.metadataBytes+(64ull<<20);
  info.scalar16=true;info.reason="scalar16 raw layout plus conservative planning workspace (requires measured peak validation)";return info;
}

// Reuse the codec's required pre-demosaic calibration before exposing scalar
// samples to the common Bayer/X-Trans node. This is a loader capability, not a
// manufacturer route; unsupported packed-image preparation retains LibRaw RGB.
class MosaicPreparedRaw final : public LibRaw {
 public:
  ~MosaicPreparedRaw() { releasePreparation(); }
  bool needsPackedImagePreparation() {
    // Loader members are intentionally hidden outside LIBRAW_LIBRARY_BUILD;
    // use its public decoder identity, not camera make/model routing.
    libraw_decoder_info_t decoder{};get_decoder_info(&decoder);
    return decoder.decoder_name&&std::strcmp(decoder.decoder_name,"canon_600_load_raw()")==0&&
           imgdata.sizes.width<imgdata.sizes.raw_width;
  }
  int prepareScalarSamples() {
    if (!is_phaseone_compressed() || (!imgdata.rawdata.raw_alloc &&
        !(imgdata.process_warnings&LIBRAW_WARN_RAWSPEED3_PROCESSED))) return LIBRAW_SUCCESS;
    raw2image_start();
    phase_one_allocate_tempbuffer();
    prepared_=true;
    if (!imgdata.rawdata.raw_image) return LIBRAW_UNSUFFICIENT_MEMORY;
    int status=phase_one_subtract_black(static_cast<ushort*>(imgdata.rawdata.raw_alloc),imgdata.rawdata.raw_image);
    if (status==0 && imgdata.params.use_p1_correction) status=phase_one_correct();
    return status;
  }
  void releasePreparation() noexcept {
    if (prepared_) { phase_one_free_tempbuffer(); prepared_=false; }
  }
 private:
  bool prepared_=false;
};

Result<MosaicImage> decodeRawMosaic(const std::filesystem::path& path, const DecodeOptions& options) {
  (void)options;
  const auto tOpen = std::chrono::steady_clock::now();
  PathDatastream stream(path);
  if (!stream.valid()) return fail("Cannot open " + pathToUtf8(path));
  auto raw = std::make_unique<MosaicPreparedRaw>();
  auto& params = raw->imgdata.params;
  params.output_color = 4;
  params.output_bps = 16;
  params.gamm[0] = params.gamm[1] = 1.0;
  params.no_auto_bright = 1;
  params.use_camera_wb = 1;
  params.adjust_maximum_thr = 0.f;
  params.highlight = 0;
  if (int rc = raw->open_datastream(&stream); rc != LIBRAW_SUCCESS) return fail("LibRaw open failed: " + std::string(libraw_strerror(rc)));
  MosaicImage m;
  fileContentKey(path, m.key);
  auto none = [&](const std::string& why) -> Result<MosaicImage> {
    m.cfa = CfaKind::None;
    m.reason = why;
    m.data.clear();
    return m;
  };
  const auto& id = raw->imgdata.idata;
  const auto& S = raw->imgdata.sizes;
  if (dng::isJxlDng(path)) return none("JPEG XL DNG (decoded by libjxl, no mosaic)");
  if (id.filters == 0) return none("no colour filter array (sRAW / monochrome / linear data): no demosaic needed");
  if (id.colors != 3) return none("four-colour sensor: LibRaw demosaic");
  const bool xtrans = id.filters == 9, bayer = id.filters > 1000;
  if (bayer) {
    // LibRaw's packed filter word describes eight rows, not merely the first
    // 2x2 cell. Do not silently reinterpret non-periodic scalar CFAs as Bayer.
    for (int y=0;y<8;++y) for (int x=0;x<2;++x)
      if ((raw->COLOR(y,x)&3)!=(raw->COLOR(y%2,x)&3))
        return none("non-periodic scalar CFA requires codec reconstruction");
    int count[3]={0,0,0};
    int colors[4];
    for (int y=0;y<2;++y) for (int x=0;x<2;++x) {
      const int encoded=raw->COLOR(y,x)&3;
      const int channel=encoded==3?1:encoded;
      colors[y*2+x]=channel;++count[channel];
    }
    if (count[0]!=1 || count[1]!=2 || count[2]!=1 ||
        !((colors[0]==1&&colors[3]==1)||(colors[1]==1&&colors[2]==1)))
      return none("scalar CFA is not a one-red two-diagonal-green one-blue Bayer cell");
  }
  if (raw->needsPackedImagePreparation())
    return none("codec calibration requires its packed-image preparation");
  if (!xtrans && !bayer) return none("unsupported filter layout");
  const bool timing = std::getenv("DAPPLE_DECODE_TIMING") != nullptr;
  const auto t0 = std::chrono::steady_clock::now();
#if defined(__APPLE__)
  dapple::sys::appleOmpInit();
#endif
  int unpackRc = LIBRAW_SUCCESS;
  if (bindLibRawThreads())
    std::thread([&] {  // (see bindLibRawThreads) every cpu: libomp takes the mask of the thread that starts it as the machine (a caller may be pinned)
      std::vector<int> all(std::size_t(sys::topology().total));
      for (int i = 0; i < int(all.size()); ++i) all[std::size_t(i)] = i;
      sys::setAffinity(all);
      unpackRc = raw->unpack();
    }).join();
  else unpackRc = raw->unpack();
  if (unpackRc != LIBRAW_SUCCESS) return fail("LibRaw unpack failed: " + std::string(libraw_strerror(unpackRc)));
  if (const int status=raw->prepareScalarSamples();status!=LIBRAW_SUCCESS)
    return fail("LibRaw scalar calibration failed: "+std::string(libraw_strerror(status)));
  const auto t1 = std::chrono::steady_clock::now();
  if (!raw->imgdata.rawdata.raw_image) return none("the format delivers 3 / 4-channel data, not a 16-bit mosaic");
  if (raw->imgdata.rawdata.ioparams.fuji_width) return none("Fuji rotated sensor layout: LibRaw demosaic");
  if (raw->imgdata.rawdata.ioparams.zero_is_bad) return none("zero pixels are dead pixels in this format (LibRaw removes them): LibRaw demosaic");
  if (raw->imgdata.rawdata.ioparams.raw_color) return none("raw colour output (no usable colour matrix): LibRaw path");
  double wxy[2] = {0, 0};
  m.meta = readMetadata(*raw, readDngWhiteXy(path, wxy) ? wxy : nullptr);
  const bool whiteXy = m.meta.illuminantSource == "dng-whitexy";
  // multipliers as scale_colors computes them for use_camera_wb (+ the DNG AsShotWhiteXY case of the RGB path)
  float pre[4] = {0, 0, 0, 0};
  const auto& C = raw->imgdata.color;
  BlackNorm bn = normalizeBlack(*raw, bayer);
  if (whiteXy) {  // the file's white point (the RGB path now honours it too: use_camera_wb is off for these files)
    for (int c = 0; c < 3; ++c) pre[c] = m.meta.asShotWb[c];
    pre[3] = m.meta.asShotWb[1];
  } else {
    if (!(C.cam_mul[0] > 0.00001f)) return none("no as-shot white balance in the file (LibRaw would estimate one from the picture)");
    unsigned sum[8] = {0, 0, 0, 0, 0, 0, 0, 0};
    for (int r = 0; r < 8; ++r)
      for (int c = 0; c < 8; ++c) {
        const int ch = raw->COLOR(r, c) & 3;
        const int v = int(C.white[r][c]) - bn.cb[ch];
        if (v > 0) sum[ch] += unsigned(v);
        sum[ch + 4]++;
      }
    if (sum[0] && sum[1] && sum[2] && sum[3])
      for (int c = 0; c < 4; ++c) pre[c] = float(sum[c + 4]) / float(sum[c]);
    else
      for (int c = 0; c < 4; ++c) pre[c] = C.cam_mul[c];
  }
  if (pre[1] == 0) pre[1] = 1;
  if (pre[3] == 0) pre[3] = pre[1];
  float dmin = pre[0];
  for (int c = 1; c < 4; ++c) dmin = std::min(dmin, pre[c]);
  if (!(dmin > 0.00001f)) return none("unusable white balance multipliers");
  for (int c = 0; c < 4; ++c) m.wb[c] = pre[c] / dmin;
  m.white = float(C.maximum);
  m.blackMin = float(bn.black);
  if (!(m.white - m.blackMin > 16.f)) return none("white level not above black level");
  // colour matrix: LibRaw convert_to_rgb, out_cam = prophoto_rgb * rgb_cam (D65 working space, as the RGB path)
  {
    static const double prophoto[3][3] = {{0.529317, 0.330092, 0.140588}, {0.098368, 0.873465, 0.028169}, {0.016879, 0.117663, 0.865457}};
    double rc = 0;
    for (int r = 0; r < 3; ++r)
      for (int c = 0; c < 3; ++c) rc += std::fabs(double(C.rgb_cam[r][c]));
    if (rc < 1e-6) return none("no camera colour matrix (LibRaw output = camera RGB)");
    for (int i = 0; i < 3; ++i)
      for (int j = 0; j < 3; ++j) {
        float v = 0.f;
        for (int k = 0; k < 3; ++k) v += float(prophoto[i][k] * C.rgb_cam[k][j]);
        m.camToWork[i * 3 + j] = v;
      }
  }
  // DNG opcode lists that act on the mosaic (as in decode(); OpcodeList3 and the crop are returned for after the demosaic)
  dng::ApplyReport corr;
  const int fileFlip = S.flip;
  if (id.dng_version != 0 && dngOpcodesEnabled()) {
    try {
      const dng::OpcodeList l1 = dngList(*raw, 0), l2 = dngList(*raw, 1), l3 = dngList(*raw, 2);
      for (const dng::OpcodeList* l : {&l1, &l2, &l3})
        if (!l->error.empty()) corr.skipped.push_back("malformed list (" + l->error + ")");
      auto view = [&] {
        dng::MosaicView v;
        v.px = raw->imgdata.rawdata.raw_image;
        v.pitch = std::size_t(S.raw_pitch) / sizeof(std::uint16_t);
        v.top = S.top_margin, v.left = S.left_margin, v.width = S.width, v.height = S.height;
        return v;
      };
      if (!l1.ops.empty()) {
        dng::MosaicView v = view();
        dng::applyMosaic(l1, v, corr);
      }
      if (!l2.ops.empty()) {
        dng::MosaicView v = view();
        fillBlackPattern(*raw, v);
        dng::applyMosaic(l2, v, corr);
      }
      const auto& o3 = raw->imgdata.color.dng_levels.rawopcodes[2];
      if (!l3.ops.empty() && o3.data && o3.len) m.opcodeList3.assign(static_cast<const std::uint8_t*>(o3.data), static_cast<const std::uint8_t*>(o3.data) + o3.len);
      int cx, cy, cw, ch;
      if (dngDefaultCrop(*raw, cx, cy, cw, ch)) m.hasCrop = true, m.cropX = cx, m.cropY = cy, m.cropW = cw, m.cropH = ch;
    } catch (...) {
      m.opcodeList3.clear();
      m.hasCrop = false;
      corr.skipped.push_back("exception");
    }
  }
  m.dngBaselineEv = id.dng_version != 0 && C.dng_levels.baseline_exposure > -50.f && C.dng_levels.baseline_exposure < 16.f
                        ? C.dng_levels.baseline_exposure + (std::isfinite(dngBaselineOffsetEv(path)) ? dngBaselineOffsetEv(path) : 0.f)
                        : std::numeric_limits<float>::quiet_NaN();  // as decode() computes it
  m.dngCorrections = corr.summary();
  m.fixedBadPixels = m.dngCorrections.find("FixBadPixels") != std::string::npos;
  // the mosaic itself
  m.width = S.width, m.height = S.height, m.flip = fileFlip;
  m.cfa = xtrans ? CfaKind::XTrans : CfaKind::Bayer;
  m.period = xtrans ? 6 : 2;
  for (int y = 0; y < m.period; ++y)
    for (int x = 0; x < m.period; ++x) m.cfaIdx[y * m.period + x] = std::uint8_t(raw->COLOR(y, x) & 3);
  if (bayer)  // adjacent samples of one colour: not a Bayer layout the node handles
    for (int y = 0; y < 2; ++y)
      for (int x = 0; x < 2; ++x)
        if (m.cfaIdx[y * 2 + x] == m.cfaIdx[((y + 1) & 1) * 2 + x] || m.cfaIdx[y * 2 + x] == m.cfaIdx[y * 2 + ((x + 1) & 1)]) return none("unusual Bayer layout");
  {
    const int br = bn.br ? bn.br : 1, bc = bn.bc ? bn.bc : 1;
    m.blackRows = lcmInt(m.period, br), m.blackCols = lcmInt(m.period, bc);
    if (m.blackRows * m.blackCols > 4096) return none("black level pattern too large");
    m.black.assign(std::size_t(m.blackRows) * m.blackCols, 0.f);
    for (int y = 0; y < m.blackRows; ++y)
      for (int x = 0; x < m.blackCols; ++x) {
        const int ch = m.cfaIdx[(y % m.period) * m.period + (x % m.period)];
        m.black[std::size_t(y) * m.blackCols + x] = float(bn.cb[ch] + (bn.br ? bn.pat[std::size_t((y % br) * bc + (x % bc))] : 0));
      }
  }
  const auto tc = std::chrono::steady_clock::now();
  m.data.resize(std::size_t(m.width) * m.height);
  const std::uint16_t* src = raw->imgdata.rawdata.raw_image;
  const std::size_t pitch = std::size_t(S.raw_pitch) / sizeof(std::uint16_t);
  const int copyH = std::min(int(S.height), int(S.raw_height) - int(S.top_margin)), copyW = std::min(int(S.width), int(S.raw_width) - int(S.left_margin));
  if (copyH != m.height || copyW != m.width) return none("raw buffer smaller than the active area");
  parallelRows(m.height, [&](int y) { std::memcpy(&m.data[std::size_t(y) * m.width], src + (std::size_t(y) + S.top_margin) * pitch + S.left_margin, std::size_t(m.width) * 2); });
  raw->releasePreparation();
  raw->recycle();
  {  // one-line stage log (field diagnostics): the decompress of the whole frame, once per photo and mosaic-cache entry
    const auto t2 = std::chrono::steady_clock::now();
    char ln[200];
    auto ms = [](std::chrono::steady_clock::time_point a, std::chrono::steady_clock::time_point b) { return std::chrono::duration<double, std::milli>(b - a).count(); };
    std::snprintf(ln, sizeof ln, "mosaic %s %dx%d open %.0f ms, unpack %.0f ms, metadata %.0f ms, copy %.0f ms", pathToUtf8(path.filename()).c_str(), m.width, m.height, ms(tOpen, t0),
                  ms(t0, t1), ms(t1, tc), ms(tc, t2));
#if defined(__ANDROID__)
    __android_log_write(ANDROID_LOG_INFO, "dapple_demosaic", ln);
#elif defined(__APPLE__)
    os_log(OS_LOG_DEFAULT, "dapple_demosaic: %{public}s", ln);
#endif
    if (timing) std::fprintf(stderr, "dapple_demosaic: %s\n", ln);
  }
  return m;
}

ImageF finishMosaicRgb(const MosaicImage& m, ImageF rgb, std::string* corrections) {
  dng::ApplyReport corr;
  if (!m.opcodeList3.empty()) {
    try {
      const dng::OpcodeList l3 = dng::parseOpcodeList(m.opcodeList3.data(), m.opcodeList3.size());
      dng::applyImage(l3, rgb, corr);
    } catch (...) {
      corr.skipped.push_back("exception in geometry");
    }
  }
  if (m.hasCrop) {
    try {
      rgb = dng::cropImage(rgb, m.cropX, m.cropY, m.cropW, m.cropH);
      corr.applied.push_back("DefaultCrop");
    } catch (...) {
      corr.skipped.push_back("exception in geometry");
    }
  }
  if (m.flip == 3 || m.flip == 5 || m.flip == 6) rgb = rotateFlip(rgb, m.flip);  // no copy for the upright case (480 MB at 40 MP)
  if (corrections) *corrections = corr.summary();
  return rgb;
}


// ---- the full decode and the region decode through the Demosaic node -----------------------------------------------------------------------------
namespace {
demosaic::MosaicCache& mosaicCache() {
  static demosaic::MosaicCache cache(std::size_t(700) << 20);
  return cache;
}

bool mosaicPathEnabled() {  // read every time (cheap): tests switch it
  const char* e = std::getenv("DAPPLE_DEMOSAIC");
  return !(e && (std::strcmp(e, "off") == 0 || std::strcmp(e, "0") == 0 || std::strcmp(e, "libraw") == 0));
}

// The exposure anchor of a file, computed once from the cropped, oriented half-size picture of its mosaic (binned, no interpolation, 0.2 - 0.4 s) and the
// same preview / reference logic as the RGB path; the full decode and every region of the file share it, so a detail region renders at the exposure of
// the proxy. Matches the RGB path's anchor (computed on the full picture) within 0.02 EV on the sample set (test `mosaic_anchor`).
std::mutex g_anchorMu;
std::map<std::pair<std::uint64_t, std::uint64_t>, ShotMetadata>& anchorStore() {
  static std::map<std::pair<std::uint64_t, std::uint64_t>, ShotMetadata> m;
  return m;
}

void copyAnchor(ShotMetadata& dst, const ShotMetadata& a) {
  dst.exposureAnchorTier = a.exposureAnchorTier;
  dst.exposureAnchorEv = a.exposureAnchorEv;
  dst.exposureAnchorConfidence = a.exposureAnchorConfidence;
  dst.exposureAnchorNote = a.exposureAnchorNote;
  dst.exposureAnchorSource = a.exposureAnchorSource;
  dst.exposureAnchorPreviewEv = a.exposureAnchorPreviewEv;
  dst.exposureAnchorStatsEv = a.exposureAnchorStatsEv;
  dst.exposureAnchorHasDng = a.exposureAnchorHasDng;
  dst.exposureAnchorDngEv = a.exposureAnchorDngEv;
}

// Block step of the anchor's binned picture (every 2nd block of a 4096+ px mosaic: the statistics need no more).
int anchorBinStep(const MosaicImage& m) {
  const char* fastEnv = std::getenv("DAPPLE_ANCHOR_FAST");
  return (fastEnv && std::strcmp(fastEnv, "off") == 0) || std::max(m.width, m.height) < 4096 ? 1 : 2;
}

// Whether attachMosaicAnchor will compute (not read from the cache) and therefore wants the binned picture.
bool anchorNeedsPicture(const MosaicImage& m, const std::filesystem::path& path, const DecodeOptions& options) {
  if (!options.computeExposureAnchor || !anchorEnabled()) return false;
  if (!options.referenceImage.empty()) return true;
  for (const char* ext : {".jpg", ".JPG", ".jpeg", ".JPEG"}) {
    std::filesystem::path sib = path;
    sib.replace_extension(ext);
    std::error_code ec;
    if (std::filesystem::is_regular_file(sib, ec)) return true;
  }
  std::lock_guard<std::mutex> lk(g_anchorMu);
  return anchorStore().count({m.key[0], m.key[1]}) == 0;
}

// `binned` (optional): binnedOriented(m, anchorBinStep(m)) when the caller made it already (the editor's open makes it with its preview).
void attachMosaicAnchor(ShotMetadata& meta, const MosaicImage& m, const std::filesystem::path& path, const DecodeOptions& options, std::future<Result<Image8>>* emb,
                        ImageF* binned = nullptr) {
  if (!options.computeExposureAnchor || !anchorEnabled()) return;
  // cached per file only when nothing outside the file can change the answer: no explicit reference image and no sibling camera JPEG (RAW+JPEG)
  bool cacheable = options.referenceImage.empty();
  for (const char* ext : {".jpg", ".JPG", ".jpeg", ".JPEG"}) {
    std::filesystem::path sib = path;
    sib.replace_extension(ext);
    std::error_code ec;
    if (std::filesystem::is_regular_file(sib, ec)) cacheable = false;
  }
  const std::pair<std::uint64_t, std::uint64_t> key{m.key[0], m.key[1]};
  if (cacheable) {
    std::lock_guard<std::mutex> lk(g_anchorMu);
    auto it = anchorStore().find(key);
    if (it != anchorStore().end()) {
      copyAnchor(meta, it->second);
      return;
    }
  }
  SourceImage tmp;
  tmp.meta = meta;
  const auto ta0 = std::chrono::steady_clock::now();
  const int bstep = anchorBinStep(m);
  if (m.opcodeList3.empty() && binned && !binned->empty()) {
    tmp.linear = std::move(*binned);
  } else if (m.opcodeList3.empty()) {
    tmp.linear = demosaic::binnedOriented(m, bstep);
  } else {  // the preview the anchor is compared with is geometry-corrected: warp the binned frame like finishMosaicRgb does the full one, then crop and orient
    ImageF h = demosaic::binnedHalf(m, bstep);
    try {
      dng::ApplyReport corr;
      dng::applyImage(dng::parseOpcodeList(m.opcodeList3.data(), m.opcodeList3.size()), h, corr);
    } catch (...) {
    }
    const int bs = m.cfa == CfaKind::XTrans ? 3 : 2, k = bs * bstep;
    if (m.hasCrop) {
      try {
        h = dng::cropImage(h, m.cropX / k, m.cropY / k, std::max(1, m.cropW / k), std::max(1, m.cropH / k));
      } catch (...) {
      }
    }
    tmp.linear = (m.flip == 3 || m.flip == 5 || m.flip == 6) ? rotateFlip(h, m.flip) : std::move(h);
  }  // statistics on a 192 px grid: every 2nd block (an odd step aliased with the CFA period on one sample)
  const auto ta1 = std::chrono::steady_clock::now();
  attachExposureAnchor(tmp, path, options, m.dngBaselineEv, emb);
  {
    char ln[160];
    std::snprintf(ln, sizeof ln, "anchor %s: binning %.0f ms, preview + statistics %.0f ms", pathToUtf8(path.filename()).c_str(), std::chrono::duration<double, std::milli>(ta1 - ta0).count(),
                  std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - ta1).count());
#if defined(__ANDROID__)
    __android_log_write(ANDROID_LOG_INFO, "dapple_demosaic", ln);
#elif defined(__APPLE__)
    os_log(OS_LOG_DEFAULT, "dapple_demosaic: %{public}s", ln);
#endif
  }
  copyAnchor(meta, tmp.meta);
  if (!cacheable) return;
  std::lock_guard<std::mutex> lk(g_anchorMu);
  anchorStore()[key] = tmp.meta;
}

// The embedded preview the anchor compares with, decoded on a second thread while the mosaic is fetched: only when the file's anchor is not cached yet. A FULL
// open after the editor's preview open has it (the future's destructor would otherwise wait for a decode nobody reads: 100 - 300 ms on a phone).
std::future<Result<Image8>> embeddedForAnchor(const std::filesystem::path& path, const DecodeOptions& options) {
  if (!options.computeExposureAnchor || !anchorEnabled() || !options.referenceImage.empty() || std::getenv("DAPPLE_NO_ASYNC_PREVIEW")) return {};
  std::uint64_t k[2];
  fileContentKey(path, k);
  {
    std::lock_guard<std::mutex> lk(g_anchorMu);
    if (anchorStore().count({k[0], k[1]})) return {};
  }
  return std::async(std::launch::async, [path] { return extractEmbeddedPreviewForAnchor(path); });
}

void handoffOrWait(std::future<Result<Image8>>& embedded, std::future<Result<Image8>>* fallback) {
  if (fallback) *fallback = std::move(embedded);
  else if (embedded.valid()) embedded.wait();
}

void logMosaicRefusal(const std::string& reason) {  // once per reason
  static std::mutex mu;
  static std::set<std::string> seen;
  std::lock_guard<std::mutex> lk(mu);
  if (seen.insert(reason).second) std::fprintf(stderr, "dapple: RAW decoded by LibRaw (mosaic path not used): %s\n", reason.c_str());
}
}  // namespace

std::size_t trimMosaicCacheExcept(const std::uint64_t key[2]) { return mosaicCache().trimExcept(key[0], key[1]); }

void setMosaicCacheBudget(std::size_t bytes) { mosaicCache().setBudget(bytes); }
void mosaicCacheUsage(std::size_t* bytes, std::size_t* budget, int* entries) {
  const demosaic::CacheStats st = mosaicCache().stats();
  if (bytes) *bytes = st.bytes;
  if (budget) *budget = mosaicCache().budget();
  if (entries) *entries = mosaicCache().entries();
}
std::size_t trimMosaicCache(std::size_t keepBytes) { return mosaicCache().trimTo(keepBytes); }

void clearMosaicCache() {
  mosaicCache().clear();
  std::lock_guard<std::mutex> lk(g_anchorMu);
  anchorStore().clear();
}

void mosaicCacheCounters(unsigned long long* hits, unsigned long long* misses) {
  const demosaic::CacheStats s = mosaicCache().stats();
  if (hits) *hits = s.mosaicHits;
  if (misses) *misses = s.mosaicMisses;
}

Result<SourceImage> decodeFullFromMosaic(const std::filesystem::path& path, const DecodeOptions& options, std::string* reason) {
  return decodeFullFromMosaic(path, options, reason, nullptr);
}

Result<SourceImage> decodeFullFromMosaic(const std::filesystem::path& path, const DecodeOptions& options, std::string* reason,
                                       std::future<Result<Image8>>* fallback) {
  auto refuse = [&](const std::string& why) {
    if (reason) *reason = why;
    logMosaicRefusal(why);
    return Result<SourceImage>(fail(why));
  };
  if (!mosaicPathEnabled()) {
    if (reason) *reason = "DAPPLE_DEMOSAIC=off";
    return fail("mosaic path disabled");
  }
  const auto tfStart = std::chrono::steady_clock::now();
  std::future<Result<Image8>> embedded = embeddedForAnchor(path, options);  // the embedded preview decode overlaps the decompression and the demosaic
  auto mr = mosaicCache().mosaic(path, options);
  if (!mr) {
    handoffOrWait(embedded, fallback);
    return refuse(mr.error().message);
  }
  const std::shared_ptr<const MosaicImage> m = *mr;
  if (m->cfa == CfaKind::None) {
    handoffOrWait(embedded, fallback);
    return refuse(m->reason);
  }
  SourceImage out;
  out.meta = m->meta;
  out.sceneReferred = true;
  std::string corr;
  const auto tf0 = std::chrono::steady_clock::now();
  const double fetchMs = std::chrono::duration<double, std::milli>(tf0 - tfStart).count();
  out.linear = demosaic::demosaicFull(*m, 0, &corr);
  const auto tf1 = std::chrono::steady_clock::now();
  out.meta.dngCorrections = m->dngCorrections.empty() ? corr : (corr.empty() ? m->dngCorrections : m->dngCorrections + ", " + corr);
  suppressShadowChroma(out.linear);
  const auto tf2 = std::chrono::steady_clock::now();
  attachMosaicAnchor(out.meta, *m, path, options, &embedded);
  {  // one-line stage log: the demosaic node (GPU or CPU) with crop / orientation, the shadow-chroma pass, the anchor (cached after the first open)
    auto ms = [](std::chrono::steady_clock::time_point a, std::chrono::steady_clock::time_point b) { return std::chrono::duration<double, std::milli>(b - a).count(); };
    char ln[200];
    std::snprintf(ln, sizeof ln, "full %s: mosaic %.0f ms, demosaic + crop/orientation %.0f ms, shadow chroma %.0f ms, anchor %.0f ms", pathToUtf8(path.filename()).c_str(), fetchMs, ms(tf0, tf1), ms(tf1, tf2),
                  ms(tf2, std::chrono::steady_clock::now()));
#if defined(__ANDROID__)
    __android_log_write(ANDROID_LOG_INFO, "dapple_demosaic", ln);
#elif defined(__APPLE__)
    os_log(OS_LOG_DEFAULT, "dapple_demosaic: %{public}s", ln);
#endif
  }
  return out;
}

Result<SourceImage> decodePreviewFromMosaic(const std::filesystem::path& path, const DecodeOptions& options, std::string* reason) {
  return decodePreviewFromMosaic(path, options, reason, nullptr);
}

Result<SourceImage> decodePreviewFromMosaic(const std::filesystem::path& path, const DecodeOptions& options, std::string* reason,
                                          std::future<Result<Image8>>* fallback) {
  auto refuse = [&](const std::string& why) {
    if (reason) *reason = why;
    return Result<SourceImage>(fail(why));
  };
  const char* pe = std::getenv("DAPPLE_PREVIEW_MOSAIC");
  if (!mosaicPathEnabled() || (pe && std::strcmp(pe, "off") == 0)) return refuse("mosaic preview off");
  const auto t0 = std::chrono::steady_clock::now();
  std::future<Result<Image8>> embedded = embeddedForAnchor(path, options);  // the embedded preview read for the anchor overlaps the unpack
  auto mr = mosaicCache().mosaic(path, options);
  if (!mr) {
    handoffOrWait(embedded, fallback);
    return refuse(mr.error().message);
  }
  const std::shared_ptr<const MosaicImage> m = *mr;
  if (m->cfa == CfaKind::None || !m->opcodeList3.empty()) {
    handoffOrWait(embedded, fallback);
    return refuse(m->cfa == CfaKind::None ? m->reason : std::string("OpcodeList3 (lens warp): the picture needs the whole frame"));
  }
  // X-Trans: 3 x 3 blocks give a third of the width, which is softer than a half-size decode, so a request well above that size (the 2x view) is served by the
  // half-resolution reconstruction from the same cached mosaic (docs 32.12; DAPPLE_XTRANS_HALF=off keeps LibRaw's half-size decode for that request)
  bool useHalf = false;
  {
    const char* he = std::getenv("DAPPLE_XTRANS_HALF");
    useHalf = m->cfa == CfaKind::XTrans && he && std::strcmp(he, "all") == 0;  // A/B: every preview size from the half-resolution reconstruction
  }
  if (!useHalf && m->cfa == CfaKind::XTrans && options.wantLongEdge > 0) {
    const int own = std::max(m->hasCrop ? m->cropW : m->width, m->hasCrop ? m->cropH : m->height) / 3;
    if (double(options.wantLongEdge) > 1.25 * own) {
      const char* he = std::getenv("DAPPLE_XTRANS_HALF");
      if (he && std::strcmp(he, "off") == 0) {
        handoffOrWait(embedded, fallback);
        return refuse("X-Trans: the half-size LibRaw picture is sharper than the block reduction at this size");
      }
      useHalf = true;
    }
  }
  const auto t1 = std::chrono::steady_clock::now();
  SourceImage out;
  out.meta = m->meta;
  out.sceneReferred = true;
  out.meta.dngCorrections = m->dngCorrections;
  // one binning pass gives the preview and (when the anchor is not cached yet) the anchor's picture; the anchor then runs on a second thread while this
  // one finishes the preview (shadow floor, reduction to the requested long edge): the two never touch the same data
  ImageF anchorPic;
  if (useHalf) out.linear = demosaic::halfOriented(*m);
  if (out.linear.empty()) demosaic::binnedOrientedPair(*m, anchorBinStep(*m), &out.linear, anchorNeedsPicture(*m, path, options) ? &anchorPic : nullptr);
  const auto t2 = std::chrono::steady_clock::now();
  double anchorMs = 0;
  std::future<void> anchor;
  if (options.computeExposureAnchor) anchor = std::async(std::launch::async, [&] {
    const auto ta = std::chrono::steady_clock::now();
    attachMosaicAnchor(out.meta, *m, path, options, embedded.valid() ? &embedded : nullptr, &anchorPic);
    anchorMs = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - ta).count();
  });
  suppressShadowChroma(out.linear);
  // the caller's reduction (open.cpp: resizeToLongEdge to the session's long edge), here so that it overlaps the anchor: the same pixels
  if (options.wantLongEdge > 0 && std::max(out.linear.width, out.linear.height) > options.wantLongEdge) out.linear = resizeToLongEdge(out.linear, options.wantLongEdge);
  const auto t3 = std::chrono::steady_clock::now();
  if (anchor.valid()) anchor.get();
  {
    auto ms = [](std::chrono::steady_clock::time_point a, std::chrono::steady_clock::time_point b) { return std::chrono::duration<double, std::milli>(b - a).count(); };
    char ln[240];
    std::snprintf(ln, sizeof ln, "preview %s: mosaic %.0f ms, %s %.0f ms, floor + reduction %.0f ms, anchor %.0f ms (overlapped, waited %.0f ms)", pathToUtf8(path.filename()).c_str(), ms(t0, t1),
                  useHalf ? "half-resolution reconstruction" : "block reduction", ms(t1, t2), ms(t2, t3), anchorMs, ms(t3, std::chrono::steady_clock::now()));
#if defined(__ANDROID__)
    __android_log_write(ANDROID_LOG_INFO, "dapple_demosaic", ln);
#elif defined(__APPLE__)
    os_log(OS_LOG_DEFAULT, "dapple_demosaic: %{public}s", ln);
#endif
  }
  return out;
}

// The whole picture as the guide of a region source's local adjustments (docs section 44): the cached mosaic's block reduction, at most 2048 px long
// edge, kept for the last two files (a pan opens a new region of the same picture every time).
std::shared_ptr<const SourceImage> regionParentPhoto(const std::filesystem::path& path, const DecodeOptions& options) {
  static std::mutex mu;
  static std::vector<std::pair<std::string, std::shared_ptr<const SourceImage>>> keep;
  const std::string key = pathToUtf8(path);
  {
    std::lock_guard<std::mutex> lk(mu);
    for (auto it = keep.begin(); it != keep.end(); ++it)
      if (it->first == key) {
        auto v = it->second;
        std::rotate(keep.begin(), it, it + 1);
        return v;
      }
  }
  DecodeOptions o = options;
  o.quality = DecodeQuality::Preview;
  o.wantLongEdge = 2048;
  std::string why;
  auto pr = decodePreviewFromMosaic(path, o, &why);
  if (!pr || pr->linear.empty()) return nullptr;
  auto ph = std::make_shared<SourceImage>();
  ph->meta = pr->meta;
  ph->sceneReferred = pr->sceneReferred;
  ph->linear = std::max(pr->linear.width, pr->linear.height) > 2048 ? resizeToLongEdge(pr->linear, 2048) : std::move(pr->linear);
  std::lock_guard<std::mutex> lk(mu);
  keep.insert(keep.begin(), {key, ph});
  if (keep.size() > 2) keep.pop_back();
  return ph;
}

Result<SourceImage> decodeRawRegion(const std::filesystem::path& path, int x0, int y0, int x1, int y1, const DecodeOptions& options, std::string* reason,
                                    const std::atomic<std::uint64_t>* cancelCur, std::uint64_t cancelMine) {
  auto refuse = [&](const std::string& why) {
    if (reason) *reason = why;
    return Result<SourceImage>(fail(why));
  };
  if (!mosaicPathEnabled()) return refuse("DAPPLE_DEMOSAIC=off");
  std::future<Result<Image8>> embedded;
  const bool needAnchor = options.computeExposureAnchor && anchorEnabled();
  if (needAnchor && options.referenceImage.empty() && !std::getenv("DAPPLE_NO_ASYNC_PREVIEW")) embedded = std::async(std::launch::deferred, [&path] { return extractEmbeddedPreviewForAnchor(path); });
  const auto tr0 = std::chrono::steady_clock::now();
  auto mr = mosaicCache().mosaic(path, options);
  if (!mr) return refuse(mr.error().message);
  const std::shared_ptr<const MosaicImage> m = *mr;
  if (m->cfa == CfaKind::None) return refuse(m->reason);
  if (!m->opcodeList3.empty()) return refuse("OpcodeList3 (lens warp): the region needs the whole frame");
  const auto tr1 = std::chrono::steady_clock::now();
  SourceImage out;
  out.meta = m->meta;
  out.sceneReferred = true;
  out.linear = demosaic::demosaicOrientedRegion(*m, x0, y0, x1, y1, 0, cancelCur, cancelMine);
  if (cancelCur && cancelCur->load() != cancelMine) return refuse("cancelled");
  if (out.linear.empty()) return refuse("empty region");
  out.meta.dngCorrections = m->dngCorrections;
  {
    auto rp = std::make_shared<RegionParent>();
    demosaic::orientedSize(*m, &rp->fullW, &rp->fullH);
    rp->x0 = x0, rp->y0 = y0;
    rp->photo = [path, options] { return regionParentPhoto(path, options); };
    out.parent = std::move(rp);
  }
  const auto tr2 = std::chrono::steady_clock::now();
  attachMosaicAnchor(out.meta, *m, path, options, embedded.valid() ? &embedded : nullptr);
  {  // one-line stage log: mosaic fetch (decompress when not cached), demosaic of the region, exposure anchor
    const auto tr3 = std::chrono::steady_clock::now();
    auto ms = [](std::chrono::steady_clock::time_point a, std::chrono::steady_clock::time_point b) { return std::chrono::duration<double, std::milli>(b - a).count(); };
    char ln[200];
    std::snprintf(ln, sizeof ln, "region %s: mosaic %.0f ms, demosaic %.0f ms, anchor %.0f ms", pathToUtf8(path.filename()).c_str(), ms(tr0, tr1), ms(tr1, tr2), ms(tr2, tr3));
#if defined(__ANDROID__)
    __android_log_write(ANDROID_LOG_INFO, "dapple_demosaic", ln);
#elif defined(__APPLE__)
    os_log(OS_LOG_DEFAULT, "dapple_demosaic: %{public}s", ln);
#endif
  }
  return out;
}

// ---- streaming export (section 42) ----------------------------------------------------------------------------------------------------------------
bool shadowChromaWanted(std::vector<float>& lumaSamples) { return shadowChromaEnabled() && shadowChromaDecide(lumaSamples); }
void shadowChromaFloor(ImageF& img) { shadowChromaApply(img); }
void shadowChromaFloorRows(float* px, int width, int rows, std::size_t strideFloats) { shadowChromaApplyRows(px, width, rows, strideFloats); }

Result<LazyFull> openFullLazy(const std::filesystem::path& path, const DecodeOptions& options, std::string* reason) {
  auto refuse = [&](const std::string& why) {
    if (reason) *reason = why;
    return Result<LazyFull>(fail(why));
  };
  if (!mosaicPathEnabled()) return refuse("DAPPLE_DEMOSAIC=off");
  std::future<Result<Image8>> embedded = embeddedForAnchor(path, options);  // as decodeFullFromMosaic
  auto mr = mosaicCache().mosaic(path, options);
  if (!mr) {
    if (embedded.valid()) embedded.wait();
    return refuse(mr.error().message);
  }
  const std::shared_ptr<const MosaicImage> m = *mr;
  if (m->cfa == CfaKind::None || !m->opcodeList3.empty()) {
    if (embedded.valid()) embedded.wait();
    return refuse(m->cfa == CfaKind::None ? m->reason : std::string("OpcodeList3 (lens warp): the picture needs the whole frame"));
  }
  LazyFull z;
  z.mosaic = m;
  z.meta.meta = m->meta;
  z.meta.sceneReferred = true;
  demosaic::orientedSize(*m, &z.width, &z.height);
  {  // the corrections string of the full decode (finishMosaicRgb reports the default crop; no OpcodeList3 here)
    dng::ApplyReport corr;
    if (m->hasCrop) corr.applied.push_back("DefaultCrop");
    const std::string c = corr.summary();
    z.meta.meta.dngCorrections = m->dngCorrections.empty() ? c : (c.empty() ? m->dngCorrections : m->dngCorrections + ", " + c);
  }
  attachMosaicAnchor(z.meta.meta, *m, path, options, &embedded);
  return z;
}

SourceImage materializeFull(const LazyFull& z) {
  SourceImage out;
  out.meta = z.meta.meta;
  out.sceneReferred = true;
  std::string corr;
  out.linear = demosaic::demosaicFull(*z.mosaic, 0, &corr);
  out.meta.dngCorrections = z.mosaic->dngCorrections.empty() ? corr : (corr.empty() ? z.mosaic->dngCorrections : z.mosaic->dngCorrections + ", " + corr);
  suppressShadowChroma(out.linear);
  return out;
}
