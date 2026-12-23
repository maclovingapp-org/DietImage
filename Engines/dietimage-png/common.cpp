// Part of Diet Image. Original implementation.

#include "common.h"

#include <atomic>
#include <cstdlib>
#include <new>
#include <exception>
#include <mutex>
#include <thread>

namespace imin {

const char* effortName(Effort e) {
  switch (e) {
    case Effort::Fast: return "fast";
    case Effort::Normal: return "normal";
    case Effort::Extra: return "extra";
    case Effort::Max: return "max";
  }
  return "normal";
}

PixelBuffer::PixelBuffer(size_t n) {
  if (n == 0) return;
  p_ = static_cast<uint8_t*>(calloc(n, 1));
  if (!p_) throw std::bad_alloc();
  n_ = n;
}

PixelBuffer PixelBuffer::adopt(unsigned char* p, size_t n) {
  PixelBuffer b;
  b.p_ = p;
  b.n_ = p ? n : 0;
  return b;
}

PixelBuffer& PixelBuffer::operator=(PixelBuffer&& o) noexcept {
  if (this != &o) {
    free(p_);
    p_ = o.p_;
    n_ = o.n_;
    o.p_ = nullptr;
    o.n_ = 0;
  }
  return *this;
}

PixelBuffer::~PixelBuffer() { free(p_); }

unsigned hardwareThreads() {
  static unsigned cached = 0;
  if (cached) return cached;
  unsigned n = std::thread::hardware_concurrency();
  // Diet Image runs several engines at once and passes each its share of the
  // cores; standalone use keeps the hardware count.
  if (const char* budget = getenv("DIETIMAGE_THREADS")) {
    long requested = strtol(budget, nullptr, 10);
    if (requested >= 1 && requested <= 64) n = (unsigned)requested;
  }
  if (n < 1) n = 1;
  if (n > 8) n = 8;
  cached = n;
  return n;
}

void parallelFor(size_t n, unsigned threads, const std::function<void(size_t)>& fn) {
  if (n == 0) return;
  if (threads < 1) threads = 1;
  if (threads > n) threads = (unsigned)n;
  if (threads == 1) {
    for (size_t i = 0; i < n; ++i) fn(i);
    return;
  }
  std::atomic<size_t> next{0};
  std::atomic<bool> failed{false};
  std::exception_ptr firstError;
  std::mutex errMutex;
  auto worker = [&]() {
    for (;;) {
      if (failed.load(std::memory_order_relaxed)) return;
      size_t i = next.fetch_add(1);
      if (i >= n) return;
      try {
        fn(i);
      } catch (...) {
        std::lock_guard<std::mutex> lock(errMutex);
        if (!firstError) firstError = std::current_exception();
        failed.store(true);
        return;
      }
    }
  };
  std::vector<std::thread> pool;
  pool.reserve(threads - 1);
  try {
    for (unsigned t = 1; t < threads; ++t) pool.emplace_back(worker);
  } catch (...) {
    // Could not spawn more threads: continue with the ones we have.
  }
  worker();
  for (auto& th : pool) th.join();
  if (firstError) std::rethrow_exception(firstError);
}

}  // namespace imin
