// Part of Diet Image. Original implementation.
//
// PNG scanline filtering (filter method 0) and per-row filter selection
// strategies.

#ifndef DIETIMAGE_FILTERS_H
#define DIETIMAGE_FILTERS_H

#include <cstddef>
#include <cstdint>
#include <vector>

#include "color_reduce.h"

namespace imin {

enum class FilterStrategy {
  None = 0,   // every row filter type 0
  Sub,        // every row filter type 1
  Up,         // every row filter type 2
  Average,    // every row filter type 3
  Paeth,      // every row filter type 4
  MinSum,     // per row: minimum sum of absolute signed residuals
  Entropy,    // per row: minimum Shannon entropy of the residual bytes
  Bigrams,    // per row: fewest distinct byte pairs
  Brute,      // per row: smallest incremental deflate output (trial compression)
};

const char* filterName(FilterStrategy s);

// Applies one PNG filter type (0..4) to a row. `prev` may be null (first row).
void filterRow(int type, const uint8_t* cur, const uint8_t* prev, size_t stride, unsigned bpp, uint8_t* out);

// Streaming filterer for the heuristic strategies (everything but Brute).
// Produces rows of stride+1 bytes (filter type byte + residuals) in order.
class RowFilterer {
 public:
  RowFilterer(const PixelRep& rep, FilterStrategy strategy);
  // Filters row y (any order; the choice depends only on rows y-1 and y) into `out`.
  void next(size_t y, uint8_t* out);

 private:
  const PixelRep& rep_;
  FilterStrategy strategy_;
  std::vector<uint8_t> trial_[5];
  std::vector<uint32_t> stamp_;   // bigram "seen" marks
  uint32_t stampGen_ = 0;
};

// Produces the complete filtered image (height * (stride + 1) bytes).
// For FilterStrategy::Brute, each row takes the filter type whose trial
// deflate (zlib `bruteLevel` with a bounded match chain, continuing the
// stream of the rows chosen so far) adds the fewest bytes; independent ~2 MiB
// row ranges are processed on up to `threads` threads.
std::vector<uint8_t> filterImage(const PixelRep& rep, FilterStrategy strategy, int bruteLevel = 6,
                                 unsigned threads = 1);

}  // namespace imin

#endif  // DIETIMAGE_FILTERS_H
