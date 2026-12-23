// Part of Diet Image. Original implementation.
//
// Top-level engine: decode, reduce, (optionally) quantize, search filter and
// deflate candidates, and assemble the output PNG in memory.

#ifndef DIETIMAGE_PNG_OPTIMIZE_H
#define DIETIMAGE_PNG_OPTIMIZE_H

#include <cstdint>
#include <string>
#include <vector>

#include "common.h"
#include "png_chunks.h"

namespace imin {

struct EngineOptions {
  bool quantize = false;
  Effort effort = Effort::Normal;
  ChunkPolicy policy = ChunkPolicy::defaults();
  bool cleanTransparent = false;
  double timeoutHint = 0.0;  // seconds, 0 = none
  // quantize only
  int qualityMin = 65;
  int qualityMax = 85;
  double dither = 0.5;
  int maxColors = 256;
};

struct EngineResult {
  std::vector<uint8_t> png;
  size_t inputBytes = 0;
  uint32_t width = 0, height = 0;
  std::string colorType;
  int bitDepth = 0;
  std::string filter;
  std::string deflate;
  std::vector<std::string> chunksKept;
  std::vector<std::string> chunksRemoved;
  bool exact = true;
  // quantize only
  int colors = 0;
  double quality = 100.0;
  double mse = 0.0;
};

// Runs the whole engine on an in-memory PNG. `input` is released (emptied)
// as soon as it has been decoded, to reduce peak memory. Throws EngineError.
EngineResult runEngine(std::vector<uint8_t>& input, const EngineOptions& opt);

}  // namespace imin

#endif  // DIETIMAGE_PNG_OPTIMIZE_H
