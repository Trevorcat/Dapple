// Linux-only fault injection at the OS boundary: exercise partial pool startup
// without adding a failure switch to the production thread pool.
#include <atomic>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <dlfcn.h>
#include <pthread.h>
#include <stdexcept>
#include <vector>

#include "src/support/parallel.h"

namespace {
std::atomic<int> admitted{0}, rejected{0};
int allowance = 0;
}

extern "C" __attribute__((visibility("default")))
int pthread_create(pthread_t* thread, const pthread_attr_t* attr, void* (*start)(void*), void* arg) {
  using Create = int (*)(pthread_t*, const pthread_attr_t*, void* (*)(void*), void*);
  static const auto realCreate = reinterpret_cast<Create>(dlsym(RTLD_NEXT, "pthread_create"));
  if (admitted.load() >= allowance) {
    ++rejected;
    return EAGAIN;
  }
  const int result = realCreate ? realCreate(thread, attr, start, arg) : EAGAIN;
  if (result == 0) ++admitted;
  return result;
}

int main(int argc, char** argv) {
  if (argc != 2) return 2;
  allowance = std::atoi(argv[1]);
  // The frame pool wants seven workers; the background pool wants three.
  setenv("DAPPLE_THREADS", "8", 1);
  try {
  for (bool background : {false, true}) {
    const int before = admitted.load(), errorsBefore = rejected.load();
    dapple::ThreadPool& pool = background ? dapple::ThreadPool::background() : dapple::ThreadPool::instance();
    const int wanted = background ? 3 : 7;
    const int available = std::min(wanted, std::max(0, allowance - before));
    if (admitted.load() - before != available || rejected.load() - errorsBefore != (available < wanted ? 1 : 0)) return 3;
    for (int repeat = 0; repeat < 100; ++repeat) {
      std::vector<std::atomic<int>> visits(4096);
      pool.run(int(visits.size()), 7, [&](int begin, int end) {
        for (int i = begin; i < end; ++i) ++visits[i];
      });
      for (const auto& count : visits) if (count.load() != 1) return 4;
    }
    bool caught = false;
    try {
      pool.run(4096, 7, [](int, int) { throw std::runtime_error("job failure"); });
    } catch (const std::runtime_error&) {
      caught = true;
    }
    if (!caught) return 5;
  }
  } catch (const std::system_error& error) {
    std::fprintf(stderr, "pool startup escaped after %d workers: %s\n", admitted.load(), error.what());
    // Let already-launched workers enter the pool: a failed constructor must
    // never leave them referring to an object destroyed by stack unwinding.
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
    return 6;
  }
  std::printf("pool startup: %d workers admitted, %d launches rejected; jobs and exceptions passed\n",
              admitted.load(), rejected.load());
}
