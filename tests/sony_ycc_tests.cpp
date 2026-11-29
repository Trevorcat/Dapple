// Read-only, opt-in sample check. No owner files are modified or written.
#include <libraw/libraw.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <vector>

namespace {
int checks = 0, failures = 0;
#define CHECK(c) do { ++checks; if (!(c)) { ++failures; std::fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #c); } } while (0)
struct SerialControl {
  std::string old;
  bool had = false;
  SerialControl() { if (const char* p = std::getenv("DAPPLE_LIBRAW_YCC_SERIAL")) old = p, had = true; }
  static void set(const char* value) {
#ifdef _WIN32
    _putenv_s("DAPPLE_LIBRAW_YCC_SERIAL", value ? value : "");
#else
    if (value) setenv("DAPPLE_LIBRAW_YCC_SERIAL", value, 1); else unsetenv("DAPPLE_LIBRAW_YCC_SERIAL");
#endif
  }
  ~SerialControl() { set(had ? old.c_str() : nullptr); }
};
struct Stream : LibRaw_buffer_datastream {
  using LibRaw_buffer_datastream::LibRaw_buffer_datastream;
  bool armed = false, shortRead = false;
  std::mutex mutex;
  std::set<std::thread::id> readers;
  int read(void* dest, size_t size, size_t count) override {
    if (armed && size * count > 4096) {
      std::lock_guard<std::mutex> lock(mutex);
      readers.insert(std::this_thread::get_id());
      if (shortRead) return 0;
    }
    return LibRaw_buffer_datastream::read(dest, size, count);
  }
};
struct Outcome { int rc = 0; unsigned long long checksum = 1469598103934665603ULL; size_t threads = 0; unsigned width = 0, height = 0; };
Outcome unpack(const std::vector<unsigned char>& bytes, bool serial, bool damaged) {
  SerialControl::set(serial ? "1" : nullptr);
  Stream stream(bytes.data(), bytes.size());
  auto raw = std::make_unique<LibRaw>();
  Outcome out;
  out.rc = raw->open_datastream(&stream); CHECK(out.rc == LIBRAW_SUCCESS);
  if (out.rc != LIBRAW_SUCCESS) return out;
  libraw_decoder_info_t info{}; raw->get_decoder_info(&info);
  CHECK(info.decoder_name && std::strstr(info.decoder_name, "sony_ycbcr"));
  stream.armed = true; stream.shortRead = damaged;
  out.rc = raw->unpack(); out.threads = stream.readers.size();
  if (out.rc == LIBRAW_SUCCESS) {
    const auto& s = raw->imgdata.sizes; out.width = s.raw_width; out.height = s.raw_height;
    const auto* pixels = raw->imgdata.rawdata.color4_image;
    if (!pixels) pixels = raw->imgdata.image;
    CHECK(pixels != nullptr);
    if (pixels) for (size_t i = 0; i < size_t(s.raw_width) * s.raw_height; ++i) for (int c = 0; c < 3; ++c) {
      out.checksum ^= pixels[i][c]; out.checksum *= 1099511628211ULL;
    }
  }
  std::printf("%s%s rc=%d readers=%zu raw=%ux%u checksum=%llu\n", serial ? "serial" : "parallel", damaged ? " short-read" : "", out.rc, out.threads, out.width, out.height, out.checksum);
  return out;
}
}
int main(int argc, char** argv) {
  const char* sample = argc > 1 ? argv[1] : std::getenv("DAPPLE_TEST_YCC");
  if (!sample || !*sample) { std::puts("SKIP: set DAPPLE_TEST_YCC to a Sony YCC sample"); return 77; }
  SerialControl restore;
  std::ifstream in(sample, std::ios::binary);
  std::vector<unsigned char> bytes{std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>()};
  CHECK(!bytes.empty()); if (bytes.empty()) return 1;
  const auto serial = unpack(bytes, true, false), parallel = unpack(bytes, false, false);
  CHECK(serial.rc == LIBRAW_SUCCESS && parallel.rc == LIBRAW_SUCCESS);
  CHECK(serial.width == parallel.width && serial.height == parallel.height);
  CHECK(serial.checksum == parallel.checksum);
  CHECK(serial.threads == 1);
  if (argc > 2 && std::string(argv[2]) == "--require-parallel") CHECK(parallel.threads > 1);
  const auto serialBad = unpack(bytes, true, true), parallelBad = unpack(bytes, false, true);
  CHECK(serialBad.rc != LIBRAW_SUCCESS && parallelBad.rc != LIBRAW_SUCCESS);
  CHECK(serialBad.rc == parallelBad.rc);
  std::printf("%d checks, %d failures\n", checks, failures);
  return failures ? 1 : 0;
}
