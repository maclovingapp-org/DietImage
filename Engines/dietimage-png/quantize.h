// Part of Diet Image. Original implementation.
//
// Lossy palette quantization: alpha-aware weighted color space, variance
// based median cut, k-means (Lloyd) refinement and edge-aware
// Floyd-Steinberg error diffusion.

#ifndef DIETIMAGE_QUANTIZE_H
#define DIETIMAGE_QUANTIZE_H

#include <cstdint>
#include <vector>

#include "common.h"

namespace imin {

struct QuantizeParams {
  int qualityMin = 65;
  int qualityMax = 85;
  double dither = 0.5;       // 0..1 scale of the diffused error
  int maxColors = 256;       // 2..256
  Effort effort = Effort::Normal;
  bool cleanTransparent = false;
  unsigned threads = 1;
};

struct QuantizeStats {
  bool exact = false;        // image already had <= maxColors colors
  int colors = 0;            // palette entries
  double quality = 100.0;    // 0..100, see qualityFromMSE
  double mse = 0.0;          // weighted premultiplied MSE (0..255 scale)
};

// Maps a mean squared error (0..255 sample scale) to the 0..100 quality scale:
// PSNR = 10*log10(255^2 / mse); quality = clamp((PSNR - 20) * 4, 0, 100).
double qualityFromMSE(double mse);

// Quantizes an 8-bit RGBA image in place. The resulting image has at most
// params.maxColors distinct RGBA values; `palette` receives them (packed
// r | g<<8 | b<<16 | a<<24). Throws EngineError(kExitQuality) if the minimum
// quality cannot be reached.
QuantizeStats quantizeInPlace(Image& img, const QuantizeParams& params, std::vector<uint32_t>* palette);

}  // namespace imin

#endif  // DIETIMAGE_QUANTIZE_H
