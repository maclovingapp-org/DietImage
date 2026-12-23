// Part of Diet Image. Original implementation.
//
// Searches (pixel representation x filter strategy x deflate backend) for
// the smallest encoding, following the effort ladder described in README.md.

#ifndef DIETIMAGE_ENCODER_SEARCH_H
#define DIETIMAGE_ENCODER_SEARCH_H

#include <cstdint>
#include <vector>

#include "color_reduce.h"
#include "common.h"
#include "deflate_backends.h"
#include "filters.h"

namespace imin {

struct EncodeSettings {
  Effort effort = Effort::Normal;
  unsigned threads = 1;
  Budget* budget = nullptr;  // optional --timeout-hint budget
};

struct EncodeResult {
  size_t rep = 0;                    // index into the reps vector
  FilterStrategy filter = FilterStrategy::None;
  DeflateSpec spec;
  std::vector<uint8_t> zdata;        // complete zlib stream for IDAT
};

// Returns the smallest encoding found (total size including PLTE/tRNS).
EncodeResult searchBestEncoding(const std::vector<PixelRep>& reps, const EncodeSettings& settings);

}  // namespace imin

#endif  // DIETIMAGE_ENCODER_SEARCH_H
