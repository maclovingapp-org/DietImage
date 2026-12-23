// Part of Diet Image. Original implementation.
//
// Lossless color type / bit depth / palette reduction. Produces one or more
// candidate PNG pixel representations ("reps") of the canonical RGBA image,
// each bit-exact with the input.

#ifndef DIETIMAGE_COLOR_REDUCE_H
#define DIETIMAGE_COLOR_REDUCE_H

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include "common.h"

namespace imin {

enum class ClassConstraint { Any, GrayOnly, ColorOnly };

struct ReduceOptions {
  ClassConstraint constraint = ClassConstraint::Any;
  bool cleanTransparent = false;  // may rewrite RGB of alpha==0 pixels
  bool paletteMode = false;       // quantize: only palette (or gray) reps for images > 512x512 px
  Effort effort = Effort::Normal;
  // Background color (bKGD) that must stay representable, at the canonical
  // image depth (8- or 16-bit values).
  bool hasBackground = false;
  uint16_t bgR = 0, bgG = 0, bgB = 0;
};

// A candidate encoding of the pixels.
struct PixelRep {
  std::string name;            // e.g. "palette-lum", "gray4", "rgba8"
  uint8_t colorType = 6;       // PNG color type
  uint8_t bitDepth = 8;
  size_t stride = 0;           // bytes per unfiltered row
  unsigned filterBpp = 1;      // byte distance used by the Sub/Avg/Paeth filters
  size_t paletteSize = 0;
  std::vector<uint8_t> plte;   // PLTE payload
  std::vector<uint8_t> trns;   // tRNS payload (empty = none)
  std::vector<uint8_t> bkgd;   // re-encoded bKGD payload (empty = none)
  uint32_t height = 0;
  const uint8_t* rows = nullptr;                  // height * stride bytes
  std::shared_ptr<std::vector<uint8_t>> storage;  // owns `rows` unless it aliases the image
  size_t rawSize() const { return stride * height; }
};

const char* colorTypeName(uint8_t colorType);

// Analyses `img` and returns candidate reps, best guess first. `img` may be
// modified: transparent pixels cleaned (if allowed) and 16-bit data that is
// exactly representable in 8 bits converted to 8 bits. Reps may alias
// img.px, so `img` must outlive them. Throws EngineError on failure.
std::vector<PixelRep> buildRepresentations(Image& img, ReduceOptions opt);

// Number of unique RGBA colors in an 8-bit image, stopping at limit+1.
size_t countColors8(const Image& img, size_t limit);

}  // namespace imin

#endif  // DIETIMAGE_COLOR_REDUCE_H
