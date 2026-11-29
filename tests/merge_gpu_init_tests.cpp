// Isolated CAPI registration test; does not demonstrate App GPU execution.
#include "dapple/dapple_c.h"
#include "engine/nodes/demosaic/demosaic_backend.h"
#include <cstdio>
#include <cstring>
#include <string>
#ifndef DAPPLE_HAVE_GPU
#error This test requires the actual GPU-enabled CAPI objects.
#endif
namespace {
int checks = 0, failures = 0;
void check(bool ok, const char* expression) {
  ++checks;
  if (!ok) { ++failures; std::printf("FAIL %s\n", expression); }
}
void run(const char* kind, int count, const char* options, bool expected) {
  dapple::demosaic::setGpuBackend(nullptr);
  const char* paths[21];
  for (auto& path : paths) path = "/does-not-exist/pipeline-gpu-init.arw";
  char* report = nullptr;
  auto* session = dapple_session_open_merged(paths, count, kind, options, nullptr, nullptr, nullptr, &report);
  check(session == nullptr, "missing inputs cannot produce a session");
  if (session) dapple_session_close(session);
  check(report == nullptr, "failed open has no result report");
  dapple_free_string(report);
  auto* backend = dapple::demosaic::gpuBackend();
  std::printf("CASE %s count=%d options=%s registered=%d error=%s\n", kind, count, options ? options : "default", backend != nullptr, dapple_last_error());
  check((backend != nullptr) == expected, "registration matches validated kind / quality / edge");
  if (backend) {
    std::string why;
    check(!backend->available(why), "runtime off keeps registered backend unavailable");
    check(why == "GPU runtime switch off", "runtime-off gate runs before device creation");
  }
}
}
int main() {
  // Ensures this test never asks the HAL to create a real device, even if a driver exists.
  dapple_gpu_set_enabled(0);
  for (const char* kind : {"hdr", "focus", "pano"}) {
    run(kind, 2, nullptr, true);
    run(kind, 2, "{\"quality\":\"preview\",\"longEdge\":2048}", false);
    run(kind, 2, "{\"quality\":\"preview\",\"longEdge\":4096}", true);
    run(kind, 1, nullptr, false);
  }
  run("invalid", 2, nullptr, false);
  run("hdr", 10, nullptr, false);
  run("pano", 21, nullptr, false);
  dapple::demosaic::setGpuBackend(nullptr);
  dapple_gpu_set_enabled(-1);
  std::printf("%d checks, %d failures\n", checks, failures);
  return failures ? 1 : 0;
}

