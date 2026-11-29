// Internal state owners for session workers and film matching. Each owns its
// synchronization and payload; DappleSession only composes their lifetimes.
#pragma once

#include "dapple/dapple_c.h"
#include "dapple/edit_params.h"
#include "dapple/film_match.h"
#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

namespace capi {

  // Background workers (film-match refresh, touch-hint burst) own a lease in
  // this registry for their whole lifetime. Registration happens before the
  // thread is created; the destructor closes the registry under the same lock,
  // then cancels the work, then waits for the count to reach zero. The final
  // decrement and notify are one critical section, so close cannot return
  // while a worker still touches the session or its condition variable.
  //
  // Lease is private to Activity: it can only be produced by a successful
  // enter(), so no unrelated caller can decrement the count. It is held by a
  // shared_ptr: the creating frame keeps one reference until after every
  // fallible step (including a failed std::thread construction) has finished,
  // and a successfully created worker owns the other until it exits.
  struct SessionActivity {
    struct Lease {
      ~Lease() { if (owner) owner->leave(); }
      Lease(const Lease&) = delete;
      Lease& operator=(const Lease&) = delete;
     private:
      friend struct SessionActivity;
      explicit Lease(SessionActivity* owner) : owner(owner) {}
      SessionActivity* owner = nullptr;
    };
    std::shared_ptr<Lease> enter() {
      // Allocate the lease (and its control block) before taking the lock:
      // allocation may throw, and a throwing shared_ptr would destroy an
      // armed Lease whose leave() locks this same mutex. The unarmed lease's
      // destructor is a no-op; only the locked section arms it.
      std::shared_ptr<Lease> lease(new Lease(nullptr));
      std::lock_guard<std::mutex> lock(mutex);
      if (closing) return {};
      ++running;
      lease->owner = this;
      return lease;  // no allocation or throw after arming
    }
    void leave() {
      std::lock_guard<std::mutex> lock(mutex);
      if (--running == 0) cv.notify_all();
    }
    template <class Cancel>
    void closeAndWait(Cancel&& cancel) {
      {
        std::lock_guard<std::mutex> lock(mutex);
        closing = true;
      }
      cancel();
      std::unique_lock<std::mutex> lock(mutex);
      cv.wait(lock, [&] { return running == 0; });
    }
   private:
    std::mutex mutex;
    std::condition_variable cv;
    int running = 0;
    bool closing = false;
  };

  // touch hint (dapple_session_touch_hint): the newest interactive frame
  // request, the sequence that ends a burst and the one-worker flag. All of
  // them live in the object that owns the snapshot and its lock.
  struct SessionHint {
    struct Snapshot {
      std::string json, lut, active;
      DappleFrameRequest rq{};
    };
    void publish(const char* json, const char* lut, const char* active, const DappleFrameRequest& rq) {
      std::lock_guard<std::mutex> lock(mutex);
      this->json = json ? json : "";
      this->lut = lut ? lut : "";
      this->active = active ? active : "";
      this->rq = rq;
      have = true;
    }
    std::optional<Snapshot> take() const {
      std::lock_guard<std::mutex> lock(mutex);
      if (!have) return std::nullopt;
      return Snapshot{json, lut, active, rq};
    }
    bool begin() {
      bool expected = false;
      return running_.compare_exchange_strong(expected, true);
    }
    void finish() { running_.store(false); }
    bool running() const { return running_.load(); }
    void bump() { sequence_.fetch_add(1, std::memory_order_relaxed); }
    std::uint64_t sequence() const { return sequence_.load(std::memory_order_relaxed); }
   private:
    mutable std::mutex mutex;
    std::string json, lut, active;
    DappleFrameRequest rq{};
    bool have = false;
    std::atomic<std::uint64_t> sequence_{0};
    std::atomic<bool> running_{false};
  };

struct FilmMatchState {
  // film exposure that keeps the photo's key (film_match.h): own 256 px proxy, results cached by filmMatchKey()
  std::mutex keyMtx;
  std::shared_ptr<dapple::SourceImage> keyProxy;
  struct FilmKeyEntry {
    std::string key;
    dapple::FilmExposure ev;
    bool exact;
  };
  std::vector<FilmKeyEntry> filmKeys;
  std::string lastMatchStock;  // stock of the newest filmKeys entry (keyMtx)
  // The match values an interactive film frame actually used (keyMtx): they ease toward the latest landed match instead of stepping when a background solve lands
  // (docs/engine/pipeline-architecture.md section 57). stockLast = the newest landed match of each stock (the film map's remembered match).
  struct FilmUsed {
    bool valid = false;
    std::string stock;
    float ev = 0.f, pev = 0.f;
    double t = 0.0;
  } filmUsed;
  std::map<std::string, dapple::FilmExposure> stockLast;
  // background refresh of the match while a slider moves: the queue, its
  // payload and its running flag are one object with atomic publish/take/stop.
  struct FilmAsync {
    struct Job {
      dapple::EditParams params;
      std::string lut, key;
    };
    // Publishes a job; true means this caller owns starting the worker.
    bool publish(const dapple::EditParams& params, const std::string& lut, const std::string& key) {
      std::lock_guard<std::mutex> lock(mutex);
      this->params = params;
      this->lut = lut;
      this->key = key;
      have = true;
      if (running_) return false;
      running_ = true;
      return true;
    }
    // Thread creation failed (or the entry could not be registered).
    void rollbackStart() {
      std::lock_guard<std::mutex> lock(mutex);
      running_ = false;
    }
    void stop() {
      std::lock_guard<std::mutex> lock(mutex);
      have = false;
    }
    bool running() const {
      std::lock_guard<std::mutex> lock(mutex);
      return running_;
    }
    std::optional<Job> take() {
      std::lock_guard<std::mutex> lock(mutex);
      if (!have) return std::nullopt;
      have = false;
      return Job{params, lut, key};
    }
    // The worker's last act: if no new job arrived, stop accepting under the
    // same lock. A concurrent queue() then either observes running_ and is
    // taken by this loop, or observes the stop and starts a new worker.
    bool finishIfIdle() {
      std::lock_guard<std::mutex> lock(mutex);
      if (have) return false;
      running_ = false;
      return true;
    }
    bool idle() const {
      std::lock_guard<std::mutex> lock(mutex);
      return !have;
    }
   private:
    mutable std::mutex mutex;
    dapple::EditParams params;
    std::string lut, key;
    bool have = false, running_ = false;
  };
  std::mutex matchMtx;  // filmCache + keyProxy: the frame thread (exact solves) and the refresh worker
  FilmAsync async;
  dapple::FilmMatchCache filmCache;  // guarded by matchMtx
};

}  // namespace capi
