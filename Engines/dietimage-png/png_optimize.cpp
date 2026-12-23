// Part of Diet Image. Original implementation.
//
// Decoding uses the vendored lodepng (zlib license).

#include "png_optimize.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <limits>

#include <zlib.h>

#include "color_reduce.h"
#include "deflate_backends.h"
#include "encoder_search.h"
#include "filters.h"
#include "lodepng.h"
#include "quantize.h"

namespace imin {

namespace {

const uint64_t kMaxPixels = 150000000ull;  // ~150 megapixels

// ---------------------------------------------------------------------------
// Ancillary helpers
// ---------------------------------------------------------------------------

void moveToRemoved(ChunkPlan& plan, const std::string& type) {
  plan.kept.erase(std::remove(plan.kept.begin(), plan.kept.end(), type), plan.kept.end());
  if (std::find(plan.removed.begin(), plan.removed.end(), type) == plan.removed.end()) plan.removed.push_back(type);
}

unsigned rd16(const uint8_t* p) { return ((unsigned)p[0] << 8) | p[1]; }

// Parses bKGD into canonical-depth RGB. Returns false if malformed.
bool parseBackground(const ParsedPNG& png, const std::vector<uint8_t>& raw, int canonicalDepth, uint16_t* r,
                     uint16_t* g, uint16_t* b) {
  uint8_t ct = png.colorType, bd = png.bitDepth;
  if (ct == 3) {
    if (raw.size() != 1) return false;
    size_t idx = raw[0];
    if (idx * 3 + 2 >= png.plte.size()) return false;
    *r = png.plte[idx * 3];
    *g = png.plte[idx * 3 + 1];
    *b = png.plte[idx * 3 + 2];
    return true;
  }
  unsigned maxv = bd == 16 ? 65535u : (1u << bd) - 1u;
  auto scale = [&](unsigned v) -> uint16_t {
    if (canonicalDepth == 16) return (uint16_t)v;  // bd == 16
    return (uint16_t)(v * 255u / maxv);             // bd <= 8 -> 8-bit value
  };
  if (ct == 0 || ct == 4) {
    if (raw.size() != 2) return false;
    unsigned v = rd16(raw.data());
    if (v > maxv) return false;
    *r = *g = *b = scale(v);
    return true;
  }
  if (raw.size() != 6) return false;
  unsigned vr = rd16(raw.data()), vg = rd16(raw.data() + 2), vb = rd16(raw.data() + 4);
  if (vr > maxv || vg > maxv || vb > maxv) return false;
  *r = scale(vr);
  *g = scale(vg);
  *b = scale(vb);
  return true;
}

struct SigBits {
  unsigned r = 0, g = 0, b = 0, a = 0;  // a == 0: no alpha information
};

bool parseSBIT(const ParsedPNG& png, const std::vector<uint8_t>& raw, SigBits* s) {
  unsigned depth = png.colorType == 3 ? 8u : png.bitDepth;
  auto ok = [&](unsigned v) { return v >= 1 && v <= depth; };
  switch (png.colorType) {
    case 0:
      if (raw.size() != 1 || !ok(raw[0])) return false;
      s->r = s->g = s->b = raw[0];
      return true;
    case 2:
    case 3:
      if (raw.size() != 3 || !ok(raw[0]) || !ok(raw[1]) || !ok(raw[2])) return false;
      s->r = raw[0]; s->g = raw[1]; s->b = raw[2];
      return true;
    case 4:
      if (raw.size() != 2 || !ok(raw[0]) || !ok(raw[1])) return false;
      s->r = s->g = s->b = raw[0];
      s->a = raw[1];
      return true;
    case 6:
      if (raw.size() != 4 || !ok(raw[0]) || !ok(raw[1]) || !ok(raw[2]) || !ok(raw[3])) return false;
      s->r = raw[0]; s->g = raw[1]; s->b = raw[2]; s->a = raw[3];
      return true;
  }
  return false;
}

std::vector<uint8_t> encodeSBIT(const SigBits& s, uint8_t ct, uint8_t bitDepth) {
  unsigned depth = ct == 3 ? 8u : bitDepth;
  auto clampv = [&](unsigned v) { return (uint8_t)std::max(1u, std::min(v, depth)); };
  unsigned gray = std::max(s.r, std::max(s.g, s.b));
  unsigned alpha = s.a ? s.a : depth;
  switch (ct) {
    case 0: return {clampv(gray)};
    case 2:
    case 3: return {clampv(s.r), clampv(s.g), clampv(s.b)};
    case 4: return {clampv(gray), clampv(alpha)};
    case 6: return {clampv(s.r), clampv(s.g), clampv(s.b), clampv(alpha)};
  }
  return {};
}

Image decodeCanonical(const std::vector<uint8_t>& input, const ParsedPNG& png) {
  Image img;
  img.depth = png.bitDepth == 16 ? 16 : 8;
  lodepng::State st;
  st.info_raw.colortype = LCT_RGBA;
  st.info_raw.bitdepth = (unsigned)img.depth;
  st.decoder.read_text_chunks = 0;
  st.decoder.remember_unknown_chunks = 0;
  // CRCs were verified by parsePNG (which tolerates bad ancillary CRCs).
  st.decoder.ignore_crc = 1;
  unsigned char* out = nullptr;
  unsigned w = 0, h = 0;
  unsigned err = lodepng_decode(&out, &w, &h, &st, input.data(), input.size());
  if (err) {
    free(out);
    if (err == 83) throw std::bad_alloc();
    throw EngineError(kExitUnsupported, std::string("failed to decode PNG: ") + lodepng_error_text(err));
  }
  img.width = w;
  img.height = h;
  img.px = PixelBuffer::adopt(out, (size_t)w * h * img.bytesPerPixel());
  return img;
}

// 16-bit canonical -> 8-bit with rounding (quantize mode).
void to8bitRounded(Image& img) {
  if (img.depth != 16) return;
  size_t n = img.pixelCount() * 4;
  PixelBuffer px8(n);
  const uint8_t* p = img.px.data();
  uint8_t* d = px8.data();
  for (size_t i = 0; i < n; ++i) {
    unsigned v = rd16(p + 2 * i);
    d[i] = (uint8_t)((v * 255u + 32767u) / 65535u);
  }
  img.px = std::move(px8);
  img.depth = 8;
}

}  // namespace

EngineResult runEngine(std::vector<uint8_t>& input, const EngineOptions& opt) {
  Budget budget;
  budget.limitSeconds = opt.timeoutHint;

  ParsedPNG png = parsePNG(input.data(), input.size());
  if (png.animated) throw EngineError(kExitUnsupported, "animated PNG (APNG) is not supported");
  if ((uint64_t)png.width * png.height > kMaxPixels)
    throw EngineError(kExitUnsupported, "image too large (more than 150 megapixels)");

  ChunkPlan plan = planChunks(png, opt.policy);
  EngineResult res;
  Image img = decodeCanonical(input, png);
  res.inputBytes = input.size();
  std::vector<uint8_t>().swap(input);  // everything needed has been extracted
  IMIN_TRACE("[trace] decoded %.3f\n", budget.elapsed());

  ReduceOptions ro;
  ro.effort = opt.effort;
  ro.cleanTransparent = opt.cleanTransparent;
  if (plan.keepICCP) {
    // An ICC profile's color space must match the color type family: keep
    // the input's gray/color class (a valid input already satisfies it).
    ro.constraint = (png.colorType == 0 || png.colorType == 4) ? ClassConstraint::GrayOnly
                                                                : ClassConstraint::ColorOnly;
  }
  if (plan.keepBKGD) {
    uint16_t r, g, b;
    if (parseBackground(png, plan.bkgdRaw, img.depth, &r, &g, &b)) {
      ro.hasBackground = true;
      ro.bgR = r;
      ro.bgG = g;
      ro.bgB = b;
    } else {
      plan.keepBKGD = false;
      moveToRemoved(plan, "bKGD");
    }
  }
  SigBits sbit;
  if (plan.keepSBIT && !parseSBIT(png, plan.sbitRaw, &sbit)) {
    plan.keepSBIT = false;
    moveToRemoved(plan, "sBIT");
  }

  res.width = img.width;
  res.height = img.height;

  unsigned threads = hardwareThreads();
  if (opt.quantize) {
    if (img.depth == 16) {
      to8bitRounded(img);
      if (ro.hasBackground) {
        ro.bgR = (uint16_t)((ro.bgR * 255u + 32767u) / 65535u);
        ro.bgG = (uint16_t)((ro.bgG * 255u + 32767u) / 65535u);
        ro.bgB = (uint16_t)((ro.bgB * 255u + 32767u) / 65535u);
      }
    }
    QuantizeParams qp;
    qp.qualityMin = opt.qualityMin;
    qp.qualityMax = opt.qualityMax;
    qp.dither = opt.dither;
    qp.maxColors = opt.maxColors;
    qp.effort = opt.effort;
    qp.cleanTransparent = opt.cleanTransparent;
    qp.threads = threads;
    std::vector<uint32_t> palette;
    QuantizeStats qs = quantizeInPlace(img, qp, &palette);
    IMIN_TRACE("[trace] quantized %.3f\n", budget.elapsed());
    res.exact = qs.exact;
    res.colors = qs.colors;
    res.quality = qs.quality;
    res.mse = qs.mse;
    if (ro.hasBackground && !palette.empty()) {
      // Snap the background to the closest palette color so it costs no entry.
      long best = -1;
      uint32_t bestC = palette[0];
      for (uint32_t c : palette) {
        long dr = (long)(c & 255) - ro.bgR, dg = (long)((c >> 8) & 255) - ro.bgG, db = (long)((c >> 16) & 255) - ro.bgB;
        long d = dr * dr + dg * dg + db * db;
        if (best < 0 || d < best) {
          best = d;
          bestC = c;
        }
      }
      ro.bgR = (uint16_t)(bestC & 255);
      ro.bgG = (uint16_t)((bestC >> 8) & 255);
      ro.bgB = (uint16_t)((bestC >> 16) & 255);
    }
    ro.paletteMode = true;
    // Quantized pixels under alpha 0 are already normalised by the quantizer.
  }

  std::vector<PixelRep> reps = buildRepresentations(img, ro);
  IMIN_TRACE("[trace] reps %.3f (%zu)\n", budget.elapsed(), reps.size());

  EncodeSettings es;
  es.effort = opt.effort;
  es.threads = threads;
  es.budget = &budget;
  EncodeResult enc = searchBestEncoding(reps, es);
  IMIN_TRACE("[trace] encoded %.3f\n", budget.elapsed());
  const PixelRep& rep = reps[enc.rep];

  OutputHeader hdr;
  hdr.width = img.width;
  hdr.height = img.height;
  hdr.colorType = rep.colorType;
  hdr.bitDepth = rep.bitDepth;
  hdr.plte = rep.plte;
  hdr.trns = rep.trns;
  if (plan.keepBKGD) hdr.bkgd = rep.bkgd;
  if (plan.keepSBIT) hdr.sbit = encodeSBIT(sbit, rep.colorType, rep.bitDepth);

  res.png = assemblePNG(hdr, plan, enc.zdata);
  res.colorType = colorTypeName(rep.colorType);
  res.bitDepth = rep.bitDepth;
  res.filter = filterName(enc.filter);
  res.deflate = enc.spec.name();
  res.chunksKept = plan.kept;
  res.chunksRemoved = plan.removed;
  if (opt.quantize && rep.colorType == 3) res.colors = (int)rep.paletteSize;
  return res;
}

}  // namespace imin
