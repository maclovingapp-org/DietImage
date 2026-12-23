// Part of Diet Image. Original implementation.
//
// Deflate backends producing zlib streams for IDAT: system zlib (several
// strategies) and zopfli (parallel over independent master blocks).

#ifndef DIETIMAGE_DEFLATE_BACKENDS_H
#define DIETIMAGE_DEFLATE_BACKENDS_H

#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace imin {

struct DeflateSpec {
  enum Kind { Zlib, Zopfli };
  Kind kind = Zlib;
  int level = 9;          // zlib level
  int strategy = 0;       // Z_DEFAULT_STRATEGY / Z_FILTERED / Z_RLE
  int memLevel = 9;
  int chain = 0;          // >0: cap zlib's match chain (deflateTune) for speed
  int iterations = 15;    // zopfli iterations

  static DeflateSpec zlib(int level, int strategy) {
    DeflateSpec s;
    s.kind = Zlib;
    s.level = level;
    s.strategy = strategy;
    return s;
  }
  // Quick LZ setting used to rank filters: level-6 laziness with a 32-entry
  // match chain; never pathologically slow.
  static DeflateSpec quick() {
    DeflateSpec s = zlib(6, 0);
    s.chain = 32;
    return s;
  }
  static DeflateSpec zopfli(int iterations) {
    DeflateSpec s;
    s.kind = Zopfli;
    s.iterations = iterations;
    return s;
  }
  std::string name() const;
};

// Produces row y (rowLen bytes) into the given buffer. Rows may be requested
// in any order; one producer is only used by one thread.
using RowProducer = std::function<void(size_t y, uint8_t* out)>;
using ProducerFactory = std::function<RowProducer()>;

struct ZlibRequest {
  size_t rowLen = 0;
  size_t rows = 0;
  ProducerFactory makeProducer;  // called once per chunk (per thread)
  DeflateSpec spec;
  unsigned threads = 1;          // threads for chunk-parallel compression
  // Abort as soon as the compressed size plus `overhead` exceeds *abortAbove.
  const std::atomic<size_t>* abortAbove = nullptr;
  size_t overhead = 0;
  bool countOnly = false;        // measure the size only (constant memory)
  // Abort (result.aborted, result.timedOut) once this time has passed.
  bool hasDeadline = false;
  std::chrono::steady_clock::time_point deadline;
};

struct ZlibResult {
  std::vector<uint8_t> data;     // complete zlib stream (empty if countOnly/aborted)
  size_t size = 0;               // zlib stream size
  bool aborted = false;
  bool timedOut = false;
};

// zlib-compresses the rows. Up to 4 MiB of input is one ordinary zlib
// stream; larger inputs are split into ~2 MiB row chunks that are compressed
// independently (each primed with the previous 32 KiB as dictionary, ending
// on a sync flush) and joined into one valid zlib stream.
ZlibResult zlibCompress(const ZlibRequest& req);

// Zopfli support. The input is cut into independent master blocks (each
// still uses the preceding data as its LZ77 window) that can be compressed in
// parallel and are then concatenated at bit level into one zlib stream.
const size_t kZopfliBlock = 512 * 1024;

struct ZopfliPiece {
  std::vector<uint8_t> bytes;
  size_t bits = 0;
};

size_t zopfliBlockCount(size_t size);
ZopfliPiece zopfliCompressBlock(const uint8_t* data, size_t size, size_t blockIndex, int iterations);
std::vector<uint8_t> zopfliAssemble(const uint8_t* data, size_t size, const std::vector<ZopfliPiece>& pieces);

// Measures zopfli's speed on this data: compresses `slices` slices of up to
// 64 KiB (1 iteration) spread over the buffer on up to `threads` threads and
// returns the mean seconds per input byte.
double zopfliProbeSecondsPerByte(const uint8_t* data, size_t size, unsigned slices, unsigned threads);

// Convenience: all blocks of one buffer on up to `threads` threads.
std::vector<uint8_t> zopfliCompressBuffer(const uint8_t* data, size_t size, int iterations, unsigned threads);

// Conservative zopfli cost model (one core, Apple silicon, 512 KiB blocks):
// seconds ~= bytes * (kZopfliFixedCost + iterations * kZopfliIterCost).
const double kZopfliFixedCost = 6e-7;
const double kZopfliIterCost = 1.2e-7;
// Approximate peak working memory of one zopfli block compression per input byte.
const size_t kZopfliBytesPerInputByte = 130;

}  // namespace imin

#endif  // DIETIMAGE_DEFLATE_BACKENDS_H
