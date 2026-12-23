// Part of Diet Image. Original implementation.
//
// Shared types and small utilities for the dietimage-png engine.

#ifndef DIETIMAGE_PNG_COMMON_H
#define DIETIMAGE_PNG_COMMON_H

#include <chrono>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <stdexcept>
#include <string>
#include <vector>

// Optional timing trace for development builds (-DDIETIMAGE_TRACE).
#ifdef DIETIMAGE_TRACE
#include <cstdio>
#define IMIN_TRACE(...) fprintf(stderr, __VA_ARGS__)
#else
#define IMIN_TRACE(...) \
  do {                  \
  } while (0)
#endif

namespace imin {

// Process exit codes (part of the CLI contract).
enum ExitCode {
  kExitOK = 0,
  kExitInternal = 1,
  kExitUsage = 2,
  kExitUnsupported = 3,
  kExitQuality = 4,
  kExitWrite = 5,
};

// Error carrying the exit code the process should terminate with.
struct EngineError : public std::runtime_error {
  int code;
  EngineError(int c, const std::string& msg) : std::runtime_error(msg), code(c) {}
};

enum class Effort { Fast = 0, Normal = 1, Extra = 2, Max = 3 };
const char* effortName(Effort e);

// Heap byte buffer that can adopt memory from malloc (e.g. lodepng's output)
// without copying.
class PixelBuffer {
 public:
  PixelBuffer() = default;
  explicit PixelBuffer(size_t n);                       // zero-initialised
  static PixelBuffer adopt(unsigned char* p, size_t n);  // takes ownership (free())
  PixelBuffer(PixelBuffer&& o) noexcept : p_(o.p_), n_(o.n_) {
    o.p_ = nullptr;
    o.n_ = 0;
  }
  PixelBuffer& operator=(PixelBuffer&& o) noexcept;
  PixelBuffer(const PixelBuffer&) = delete;
  PixelBuffer& operator=(const PixelBuffer&) = delete;
  ~PixelBuffer();
  uint8_t* data() { return p_; }
  const uint8_t* data() const { return p_; }
  size_t size() const { return n_; }

 private:
  uint8_t* p_ = nullptr;
  size_t n_ = 0;
};

// Canonical decoded image: RGBA, 8 bits per channel (4 bytes/pixel) or
// 16 bits per channel big-endian (8 bytes/pixel, as lodepng produces it).
struct Image {
  uint32_t width = 0;
  uint32_t height = 0;
  int depth = 8;              // 8 or 16
  PixelBuffer px;             // width * height * (depth == 16 ? 8 : 4) bytes

  size_t pixelCount() const { return (size_t)width * (size_t)height; }
  size_t bytesPerPixel() const { return depth == 16 ? 8 : 4; }
};

// Monotonic clock helpers.
using Clock = std::chrono::steady_clock;
inline double secondsSince(Clock::time_point t0) {
  return std::chrono::duration<double>(Clock::now() - t0).count();
}

// Rough time budget used to degrade gracefully (for --timeout-hint).
struct Budget {
  Clock::time_point start = Clock::now();
  double limitSeconds = 0.0;  // 0 = unlimited
  bool limited() const { return limitSeconds > 0.0; }
  double elapsed() const { return secondsSince(start); }
  double remaining() const {
    return limited() ? limitSeconds - elapsed() : 1e30;
  }
};

// Number of worker threads to use (bounded; never reads env vars).
unsigned hardwareThreads();

// Runs fn(i) for i in [0, n) on up to `threads` threads. Tasks are claimed
// dynamically in increasing index order. The first exception thrown by any
// task is rethrown in the caller after all threads finish.
void parallelFor(size_t n, unsigned threads, const std::function<void(size_t)>& fn);

}  // namespace imin

#endif  // DIETIMAGE_PNG_COMMON_H
