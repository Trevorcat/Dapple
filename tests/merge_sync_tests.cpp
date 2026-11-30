#include "dapple/dapple_c.h"

#include <atomic>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <stdexcept>
#include <string>
#include <thread>

namespace {

static_assert(sizeof(DappleProgressCell) == 8 && alignof(DappleProgressCell) == 4);
static_assert(offsetof(DappleProgressCell, fraction) == 0 && offsetof(DappleProgressCell, stage) == 4);

void require(bool condition, const char* message) {
  if (!condition) throw std::runtime_error(message);
}

bool waitFor(const std::atomic<bool>& flag) {
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(10);
  while (!flag.load(std::memory_order_relaxed)) {
    if (std::chrono::steady_clock::now() >= deadline) return false;
    std::this_thread::yield();
  }
  return true;
}

void scalarAccess() {
  DappleProgressCell cell{};
  volatile int32_t cancel = 0;
  require(dapple_progress_cell_fraction(&cell) == 0 && dapple_progress_cell_stage(&cell) == 0, "initial progress");
  require(dapple_progress_to_cell(.5f, "merge", &cell) == 0, "progress callback must not cancel");
  require(dapple_progress_cell_fraction(&cell) == .5f && dapple_progress_cell_stage(&cell) == 4, "merge progress mapping");
  dapple_progress_cell_set_fraction(&cell, .75f);
  require(dapple_progress_cell_fraction(&cell) == .75f && dapple_progress_cell_stage(&cell) == 4, "fraction update preserves stage");
  dapple_progress_to_cell(1.f, "done", &cell);
  require(dapple_progress_cell_stage(&cell) == 13, "done stage mapping");
  dapple_progress_to_cell(1.f, nullptr, &cell);
  require(dapple_progress_cell_stage(&cell) == 14, "unknown stage mapping");
  dapple_cancel_flag_store(&cancel, 7);
  require(dapple_cancel_flag_load(&cancel) == 7, "cancel values are not truncated to bool");
  dapple_cancel_flag_store(&cancel, 0);
  require(dapple_cancel_flag_load(&cancel) == 0, "idle cancel reset");
  require(dapple_progress_cell_fraction(nullptr) == 0 && dapple_progress_cell_stage(nullptr) == 0, "null progress reads");
  require(dapple_cancel_flag_load(nullptr) == 0, "null cancel reads");
  dapple_progress_cell_set_fraction(nullptr, .5f);
  dapple_cancel_flag_store(nullptr, 1);
  require(dapple_progress_to_cell(.5f, "merge", nullptr) == 0, "null callback user");
}

void concurrentProgress() {
  DappleProgressCell cell{};
  std::atomic<bool> done{false};
  std::thread worker([&] {
    for (int i = 0; i < 200000; ++i) dapple_progress_to_cell(float(i % 101) / 100.f, "merge", &cell);
    dapple_progress_to_cell(1.f, "done", &cell);
    done.store(true, std::memory_order_relaxed);
  });
  bool valid = true;
  do {
    const float fraction = dapple_progress_cell_fraction(&cell);
    const int32_t stage = dapple_progress_cell_stage(&cell);
    valid = valid && std::isfinite(fraction) && fraction >= 0 && fraction <= 1 && (stage == 0 || stage == 4 || stage == 13);
  } while (!done.load(std::memory_order_relaxed));
  worker.join();
  require(valid, "concurrent progress produced invalid samples");
  require(dapple_progress_cell_fraction(&cell) == 1 && dapple_progress_cell_stage(&cell) == 13, "final progress after join");
}

struct DetectionProgress {
  DappleProgressCell cell{};
  std::atomic<bool> reported{false};
  std::atomic<bool> resume{false};
};

int32_t detectionProgress(float fraction, const char* stage, void* user) {
  auto& progress = *static_cast<DetectionProgress*>(user);
  dapple_progress_to_cell(fraction, stage, &progress.cell);
  progress.reported.store(true, std::memory_order_relaxed);
  return waitFor(progress.resume) ? 0 : 1;
}

void concurrentCancellation() {
  DetectionProgress progress;
  volatile int32_t cancel = 0;
  std::string error;
  bool returnedNull = false;
  std::atomic<bool> finished{false};
  std::thread worker([&] {
    const char* paths[] = {"__dapple_merge_sync_missing_1__.raw", "__dapple_merge_sync_missing_2__.raw"};
    char* result = dapple_detect_sequences_json(paths, 2, "{\"verifyContent\":false}", detectionProgress, &progress, &cancel);
    returnedNull = result == nullptr;
    error = dapple_last_error();
    dapple_free_string(result);
    finished.store(true, std::memory_order_relaxed);
  });
  const bool reported = waitFor(progress.reported);
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(10);
  bool observedProgress = false;
  do {
    const float fraction = dapple_progress_cell_fraction(&progress.cell);
    const int32_t stage = dapple_progress_cell_stage(&progress.cell);
    observedProgress = fraction > 0 && fraction < 1 && stage == 12;
    if (observedProgress) break;
    std::this_thread::yield();
  } while (std::chrono::steady_clock::now() < deadline);
  dapple_cancel_flag_store(&cancel, 1);
  progress.resume.store(true, std::memory_order_relaxed);
  const bool completed = waitFor(finished);
  worker.join();
  require(reported && observedProgress, "detection must publish progress before cancellation");
  require(completed && returnedNull && error == "cancelled", "cross-thread cancel must reach the real detection loop");
}

}  // namespace

int main() {
  try {
    scalarAccess();
    concurrentProgress();
    concurrentCancellation();
    std::puts("MERGE_SYNC RESULT passed=3 failed=0");
    return 0;
  } catch (const std::exception& error) {
    std::fprintf(stderr, "MERGE_SYNC FAIL %s\n", error.what());
    return 1;
  }
}
