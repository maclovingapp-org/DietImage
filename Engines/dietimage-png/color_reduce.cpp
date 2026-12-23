// Part of Diet Image. Original implementation.

#include "color_reduce.h"

#include <algorithm>
#include <cstring>

namespace imin {

namespace {

// Packed 8-bit color in native (little-endian) byte order: r | g<<8 | b<<16 | a<<24.
inline uint32_t load8(const uint8_t* p) {
  uint32_t c;
  memcpy(&c, p, 4);
  return c;
}
inline unsigned cR(uint32_t c) { return c & 255u; }
inline unsigned cG(uint32_t c) { return (c >> 8) & 255u; }
inline unsigned cB(uint32_t c) { return (c >> 16) & 255u; }
inline unsigned cA(uint32_t c) { return c >> 24; }

// Minimal gray bit depth able to represent an 8-bit gray value exactly.
inline int grayBitsFor(unsigned v) {
  if (v % 255u == 0) return 1;
  if (v % 85u == 0) return 2;
  if (v % 17u == 0) return 4;
  return 8;
}

// Small open-addressing table for up to kMax distinct colors, remembering
// first-appearance order.
class ColorTable {
 public:
  static const int kMax = 257;
  ColorTable() { std::fill(slot_, slot_ + kCap, (int16_t)-1); }
  // Returns the color index, or -1 when the table would exceed kMax colors.
  int insert(uint32_t c) {
    unsigned h = hash(c);
    for (;;) {
      int16_t s = slot_[h];
      if (s < 0) break;
      if (colors[(size_t)s] == c) return s;
      h = (h + 1) & (kCap - 1);
    }
    if ((int)colors.size() >= kMax) return -1;
    slot_[h] = (int16_t)colors.size();
    colors.push_back(c);
    return (int)colors.size() - 1;
  }
  int find(uint32_t c) const {
    unsigned h = hash(c);
    for (;;) {
      int16_t s = slot_[h];
      if (s < 0) return -1;
      if (colors[(size_t)s] == c) return s;
      h = (h + 1) & (kCap - 1);
    }
  }
  std::vector<uint32_t> colors;

 private:
  static const int kCap = 1024;
  static unsigned hash(uint32_t c) { return (c * 0x9E3779B1u) >> 22; }
  int16_t slot_[kCap];
};

enum class AlphaKind { Opaque, Key, Full };

enum Kind { kGray = 0, kPalette = 1, kGrayAlpha = 2, kRGB = 3, kRGBA = 4 };

struct Candidate {
  Kind kind;
  int cost;  // bits per pixel
};

void put16(std::vector<uint8_t>& v, unsigned x) {
  v.push_back((uint8_t)(x >> 8));
  v.push_back((uint8_t)x);
}

// ---------------------------------------------------------------------------
// 8-bit analysis
// ---------------------------------------------------------------------------

struct Analysis8 {
  bool gray = true;
  bool anyTransparent = false;
  bool semi = false;
  bool keyConsistent = true;
  uint32_t keyRGB = 0;
  bool keySet = false;
  int grayBits = 1;
  bool paletteOK = true;
  ColorTable table;
  AlphaKind alpha = AlphaKind::Opaque;
  // Key colors (only meaningful when alpha == Key).
  bool grayKeyOK = false;
  unsigned grayKey = 0;       // 8-bit gray value
  int grayKeyBits = 8;        // bit depth needed by gray rep incl. key
  bool rgbKeyOK = false;
  uint32_t rgbKey = 0;        // packed rgb (alpha bits zero)
};

bool opaqueUsesRGB8(const Image& img, uint32_t rgb) {
  const uint8_t* p = img.px.data();
  size_t n = img.pixelCount();
  for (size_t i = 0; i < n; ++i) {
    uint32_t c = load8(p + 4 * i);
    if (cA(c) != 0 && (c & 0xFFFFFFu) == rgb) return true;
  }
  return false;
}

Analysis8 analyse8(const Image& img, const ReduceOptions& opt) {
  Analysis8 a;
  const uint8_t* p = img.px.data();
  size_t n = img.pixelCount();
  uint32_t prev = 0;
  bool havePrev = false;
  for (size_t i = 0; i < n; ++i) {
    uint32_t c = load8(p + 4 * i);
    if (havePrev && c == prev) continue;
    prev = c;
    havePrev = true;
    unsigned r = cR(c), g = cG(c), b = cB(c), al = cA(c);
    if (a.gray) {
      if (r != g || g != b) a.gray = false;
      else if (a.grayBits < 8) a.grayBits = std::max(a.grayBits, grayBitsFor(r));
    }
    if (al == 0) {
      a.anyTransparent = true;
      uint32_t rgb = c & 0xFFFFFFu;
      if (!a.keySet) {
        a.keyRGB = rgb;
        a.keySet = true;
      } else if (rgb != a.keyRGB) {
        a.keyConsistent = false;
      }
    } else if (al != 255) {
      a.semi = true;
    }
    if (a.paletteOK && a.table.insert(c) < 0) a.paletteOK = false;
  }
  if (opt.hasBackground) {
    unsigned r = opt.bgR, g = opt.bgG, b = opt.bgB;
    if (r != g || g != b) a.gray = false;
    else a.grayBits = std::max(a.grayBits, grayBitsFor(r));
  }
  if (a.paletteOK) {
    size_t count = a.table.colors.size();
    if (opt.hasBackground) {
      uint32_t bg = opt.bgR | (opt.bgG << 8) | (opt.bgB << 16);
      bool found = false;
      for (uint32_t c : a.table.colors)
        if ((c & 0xFFFFFFu) == bg) found = true;
      if (!found) ++count;
    }
    if (count > 256) a.paletteOK = false;
  }

  if (!a.anyTransparent && !a.semi) {
    a.alpha = AlphaKind::Opaque;
  } else if (a.semi || !a.keyConsistent) {
    a.alpha = AlphaKind::Full;
  } else {
    a.alpha = AlphaKind::Key;
  }

  if (a.alpha == AlphaKind::Key) {
    bool conflict = opaqueUsesRGB8(img, a.keyRGB);
    if (!conflict) {
      a.rgbKeyOK = true;
      a.rgbKey = a.keyRGB;
      if (a.gray) {
        a.grayKeyOK = true;
        a.grayKey = cR(a.keyRGB);
        a.grayKeyBits = a.grayBits;
      }
    } else if (opt.cleanTransparent) {
      // Transparent pixels may take any color: find one no opaque pixel uses.
      if (a.gray) {
        bool used[256] = {false};
        const uint8_t* q = img.px.data();
        for (size_t i = 0; i < n; ++i)
          if (q[4 * i + 3] != 0) used[q[4 * i]] = true;
        for (int bits = a.grayBits; bits <= 8 && !a.grayKeyOK; bits *= 2) {
          unsigned step = 255u / ((1u << bits) - 1u);
          for (unsigned v = 0; v <= 255; v += step) {
            if (!used[v]) {
              a.grayKeyOK = true;
              a.grayKey = v;
              a.grayKeyBits = bits;
              break;
            }
          }
        }
      }
      uint32_t seed = 0x12345u;
      for (int attempt = 0; attempt < 64 && !a.rgbKeyOK; ++attempt) {
        seed = seed * 1103515245u + 12345u;
        uint32_t cand = (seed >> 4) & 0xFFFFFFu;
        if (!opaqueUsesRGB8(img, cand)) {
          a.rgbKeyOK = true;
          a.rgbKey = cand;
        }
      }
    }
  }
  return a;
}

// ---------------------------------------------------------------------------
// 16-bit analysis (image not representable in 8 bits)
// ---------------------------------------------------------------------------

struct Analysis16 {
  bool gray = true;
  bool anyTransparent = false;
  bool semi = false;
  bool keyConsistent = true;
  uint64_t keyRGB = 0;
  bool keySet = false;
  AlphaKind alpha = AlphaKind::Opaque;
  bool grayKeyOK = false;
  unsigned grayKey = 0;
  bool rgbKeyOK = false;
  uint64_t rgbKey = 0;  // r<<32 | g<<16 | b
};

inline unsigned rd16(const uint8_t* p) { return ((unsigned)p[0] << 8) | p[1]; }

inline uint64_t rgb16(const uint8_t* p) {
  return ((uint64_t)rd16(p) << 32) | ((uint64_t)rd16(p + 2) << 16) | (uint64_t)rd16(p + 4);
}

bool opaqueUsesRGB16(const Image& img, uint64_t rgb) {
  const uint8_t* p = img.px.data();
  size_t n = img.pixelCount();
  for (size_t i = 0; i < n; ++i) {
    const uint8_t* q = p + 8 * i;
    if (rd16(q + 6) != 0 && rgb16(q) == rgb) return true;
  }
  return false;
}

Analysis16 analyse16(const Image& img, const ReduceOptions& opt) {
  Analysis16 a;
  const uint8_t* p = img.px.data();
  size_t n = img.pixelCount();
  for (size_t i = 0; i < n; ++i) {
    const uint8_t* q = p + 8 * i;
    unsigned r = rd16(q), g = rd16(q + 2), b = rd16(q + 4), al = rd16(q + 6);
    if (a.gray && (r != g || g != b)) a.gray = false;
    if (al == 0) {
      a.anyTransparent = true;
      uint64_t rgb = rgb16(q);
      if (!a.keySet) {
        a.keyRGB = rgb;
        a.keySet = true;
      } else if (rgb != a.keyRGB) {
        a.keyConsistent = false;
      }
    } else if (al != 65535) {
      a.semi = true;
    }
  }
  if (opt.hasBackground && (opt.bgR != opt.bgG || opt.bgG != opt.bgB)) a.gray = false;
  if (!a.anyTransparent && !a.semi) a.alpha = AlphaKind::Opaque;
  else if (a.semi || !a.keyConsistent) a.alpha = AlphaKind::Full;
  else a.alpha = AlphaKind::Key;

  if (a.alpha == AlphaKind::Key) {
    if (!opaqueUsesRGB16(img, a.keyRGB)) {
      a.rgbKeyOK = true;
      a.rgbKey = a.keyRGB;
      if (a.gray) {
        a.grayKeyOK = true;
        a.grayKey = (unsigned)(a.keyRGB & 0xFFFF);
      }
    } else if (opt.cleanTransparent) {
      if (a.gray) {
        std::vector<uint8_t> used(65536, 0);
        for (size_t i = 0; i < n; ++i) {
          const uint8_t* q = p + 8 * i;
          if (rd16(q + 6) != 0) used[rd16(q)] = 1;
        }
        for (unsigned v = 0; v < 65536; ++v) {
          if (!used[v]) {
            a.grayKeyOK = true;
            a.grayKey = v;
            break;
          }
        }
      }
      uint64_t seed = 0x9876543ull;
      for (int attempt = 0; attempt < 64 && !a.rgbKeyOK; ++attempt) {
        seed = seed * 6364136223846793005ull + 1442695040888963407ull;
        uint64_t cand = (seed >> 16) & 0xFFFFFFFFFFFFull;
        if (!opaqueUsesRGB16(img, cand)) {
          a.rgbKeyOK = true;
          a.rgbKey = cand;
        }
      }
    }
  }
  return a;
}

// ---------------------------------------------------------------------------
// Rep builders
// ---------------------------------------------------------------------------

PixelRep newRep(const Image& img, const std::string& name, uint8_t ct, uint8_t depth, unsigned channels) {
  PixelRep rep;
  rep.name = name;
  rep.colorType = ct;
  rep.bitDepth = depth;
  unsigned bitsPerPixel = channels * depth;
  rep.stride = ((size_t)img.width * bitsPerPixel + 7) / 8;
  rep.filterBpp = bitsPerPixel >= 8 ? bitsPerPixel / 8 : 1;
  rep.height = img.height;
  return rep;
}

void allocRows(PixelRep& rep) {
  rep.storage = std::make_shared<std::vector<uint8_t>>(rep.stride * rep.height, 0);
  rep.rows = rep.storage->data();
}

// Background payloads.
std::vector<uint8_t> bkgdGray(const ReduceOptions& opt, int depth, int bits) {
  std::vector<uint8_t> v;
  if (!opt.hasBackground) return v;
  unsigned g = opt.bgR;
  if (depth == 8) g >>= (8 - bits);
  put16(v, g);
  return v;
}

std::vector<uint8_t> bkgdRGB(const ReduceOptions& opt) {
  std::vector<uint8_t> v;
  if (!opt.hasBackground) return v;
  put16(v, opt.bgR);
  put16(v, opt.bgG);
  put16(v, opt.bgB);
  return v;
}

PixelRep buildGray8(const Image& img, const Analysis8& a, const ReduceOptions& opt) {
  bool key = a.alpha == AlphaKind::Key;
  int bits = key ? a.grayKeyBits : a.grayBits;
  PixelRep rep = newRep(img, "gray" + std::to_string(bits), 0, (uint8_t)bits, 1);
  allocRows(rep);
  uint8_t* out = rep.storage->data();
  const uint8_t* p = img.px.data();
  unsigned shift = 8 - (unsigned)bits;
  unsigned keyVal = a.grayKey >> shift;
  for (uint32_t y = 0; y < img.height; ++y) {
    uint8_t* row = out + (size_t)y * rep.stride;
    const uint8_t* src = p + (size_t)y * img.width * 4;
    for (uint32_t x = 0; x < img.width; ++x) {
      unsigned v = (key && src[4 * x + 3] == 0) ? keyVal : (unsigned)(src[4 * x] >> shift);
      if (bits == 8) {
        row[x] = (uint8_t)v;
      } else {
        unsigned perByte = 8u / (unsigned)bits;
        unsigned pos = x % perByte;
        row[x / perByte] |= (uint8_t)(v << (8u - (unsigned)bits * (pos + 1)));
      }
    }
  }
  if (key) put16(rep.trns, keyVal);
  rep.bkgd = bkgdGray(opt, 8, bits);
  return rep;
}

PixelRep buildGrayAlpha8(const Image& img, const ReduceOptions& opt) {
  PixelRep rep = newRep(img, "gray-alpha8", 4, 8, 2);
  allocRows(rep);
  uint8_t* out = rep.storage->data();
  const uint8_t* p = img.px.data();
  size_t n = img.pixelCount();
  for (size_t i = 0; i < n; ++i) {
    out[2 * i] = p[4 * i];
    out[2 * i + 1] = p[4 * i + 3];
  }
  rep.bkgd = bkgdGray(opt, 8, 8);
  return rep;
}

PixelRep buildRGB8(const Image& img, const Analysis8& a, const ReduceOptions& opt) {
  bool key = a.alpha == AlphaKind::Key;
  PixelRep rep = newRep(img, "rgb8", 2, 8, 3);
  allocRows(rep);
  uint8_t* out = rep.storage->data();
  const uint8_t* p = img.px.data();
  size_t n = img.pixelCount();
  uint8_t kr = (uint8_t)cR(a.rgbKey), kg = (uint8_t)cG(a.rgbKey), kb = (uint8_t)cB(a.rgbKey);
  for (size_t i = 0; i < n; ++i) {
    const uint8_t* s = p + 4 * i;
    uint8_t* d = out + 3 * i;
    if (key && s[3] == 0) {
      d[0] = kr; d[1] = kg; d[2] = kb;
    } else {
      d[0] = s[0]; d[1] = s[1]; d[2] = s[2];
    }
  }
  if (key) {
    put16(rep.trns, kr);
    put16(rep.trns, kg);
    put16(rep.trns, kb);
  }
  rep.bkgd = bkgdRGB(opt);
  return rep;
}

PixelRep buildRGBA8(const Image& img, const ReduceOptions& opt) {
  PixelRep rep = newRep(img, "rgba8", 6, 8, 4);
  rep.rows = img.px.data();  // identical layout: alias the canonical buffer
  rep.bkgd = bkgdRGB(opt);
  return rep;
}

// Palette orderings.
enum class PalOrder { Luma, Scan, Chain };

unsigned luma(uint32_t c) { return 299u * cR(c) + 587u * cG(c) + 114u * cB(c); }

std::vector<int> paletteOrder(const std::vector<uint32_t>& colors, PalOrder order) {
  std::vector<int> trans, opaque;
  for (int i = 0; i < (int)colors.size(); ++i) (cA(colors[(size_t)i]) != 255 ? trans : opaque).push_back(i);
  auto byLuma = [&](int x, int y) {
    unsigned lx = luma(colors[(size_t)x]), ly = luma(colors[(size_t)y]);
    if (lx != ly) return lx < ly;
    return x < y;
  };
  if (order == PalOrder::Luma) {
    std::sort(trans.begin(), trans.end(), [&](int x, int y) {
      unsigned ax = cA(colors[(size_t)x]), ay = cA(colors[(size_t)y]);
      if (ax != ay) return ax < ay;
      return byLuma(x, y);
    });
    std::sort(opaque.begin(), opaque.end(), byLuma);
  } else if (order == PalOrder::Chain && opaque.size() > 2) {
    // Greedy nearest-neighbour chain through RGB space, starting darkest.
    std::vector<int> rest = opaque;
    std::sort(rest.begin(), rest.end(), byLuma);
    std::vector<int> chain;
    chain.push_back(rest[0]);
    std::vector<bool> used(rest.size(), false);
    used[0] = true;
    for (size_t k = 1; k < rest.size(); ++k) {
      uint32_t last = colors[(size_t)chain.back()];
      int best = -1;
      long bestD = 0;
      for (size_t j = 0; j < rest.size(); ++j) {
        if (used[j]) continue;
        uint32_t c = colors[(size_t)rest[j]];
        long dr = (long)cR(c) - (long)cR(last), dg = (long)cG(c) - (long)cG(last), db = (long)cB(c) - (long)cB(last);
        long d = 3 * dr * dr + 4 * dg * dg + 2 * db * db;
        if (best < 0 || d < bestD) {
          best = (int)j;
          bestD = d;
        }
      }
      used[(size_t)best] = true;
      chain.push_back(rest[(size_t)best]);
    }
    opaque = chain;
  }
  std::vector<int> out = trans;
  out.insert(out.end(), opaque.begin(), opaque.end());
  return out;
}

PixelRep buildPalette(const Image& img, const Analysis8& a, const ReduceOptions& opt, PalOrder order) {
  std::vector<uint32_t> colors = a.table.colors;
  int bgIndexInColors = -1;
  if (opt.hasBackground) {
    uint32_t bg = opt.bgR | (opt.bgG << 8) | (opt.bgB << 16);
    for (size_t i = 0; i < colors.size(); ++i) {
      if ((colors[i] & 0xFFFFFFu) == bg) {
        bgIndexInColors = (int)i;
        break;
      }
    }
    if (bgIndexInColors < 0) {
      colors.push_back(bg | 0xFF000000u);
      bgIndexInColors = (int)colors.size() - 1;
    }
  }
  size_t count = colors.size();
  int bits = count <= 2 ? 1 : count <= 4 ? 2 : count <= 16 ? 4 : 8;
  const char* orderName = order == PalOrder::Luma ? "luma" : order == PalOrder::Scan ? "scan" : "chain";
  PixelRep rep = newRep(img, std::string("palette") + std::to_string(bits) + "-" + orderName, 3, (uint8_t)bits, 1);
  rep.paletteSize = count;
  std::vector<int> ord = paletteOrder(colors, order);
  std::vector<uint8_t> remap(count);
  for (size_t pos = 0; pos < ord.size(); ++pos) remap[(size_t)ord[pos]] = (uint8_t)pos;
  size_t trnsLen = 0;
  for (size_t pos = 0; pos < ord.size(); ++pos) {
    uint32_t c = colors[(size_t)ord[pos]];
    rep.plte.push_back((uint8_t)cR(c));
    rep.plte.push_back((uint8_t)cG(c));
    rep.plte.push_back((uint8_t)cB(c));
    if (cA(c) != 255) trnsLen = pos + 1;
  }
  for (size_t pos = 0; pos < trnsLen; ++pos) rep.trns.push_back((uint8_t)cA(colors[(size_t)ord[pos]]));
  if (opt.hasBackground) rep.bkgd.push_back(remap[(size_t)bgIndexInColors]);

  allocRows(rep);
  uint8_t* out = rep.storage->data();
  const uint8_t* p = img.px.data();
  unsigned perByte = 8u / (unsigned)bits;
  uint32_t prev = 0;
  uint8_t prevIdx = 0;
  bool havePrev = false;
  for (uint32_t y = 0; y < img.height; ++y) {
    uint8_t* row = out + (size_t)y * rep.stride;
    const uint8_t* src = p + (size_t)y * img.width * 4;
    for (uint32_t x = 0; x < img.width; ++x) {
      uint32_t c = load8(src + 4 * x);
      uint8_t idx;
      if (havePrev && c == prev) {
        idx = prevIdx;
      } else {
        int ci = a.table.find(c);
        if (ci < 0) throw EngineError(kExitInternal, "internal error: palette lookup failed");
        idx = remap[(size_t)ci];
        prev = c;
        prevIdx = idx;
        havePrev = true;
      }
      if (bits == 8) {
        row[x] = idx;
      } else {
        unsigned pos = x % perByte;
        row[x / perByte] |= (uint8_t)(idx << (8u - (unsigned)bits * (pos + 1)));
      }
    }
  }
  return rep;
}

// 16-bit builders.
PixelRep buildGray16(const Image& img, const Analysis16& a, const ReduceOptions& opt) {
  bool key = a.alpha == AlphaKind::Key;
  PixelRep rep = newRep(img, "gray16", 0, 16, 1);
  allocRows(rep);
  uint8_t* out = rep.storage->data();
  const uint8_t* p = img.px.data();
  size_t n = img.pixelCount();
  for (size_t i = 0; i < n; ++i) {
    const uint8_t* s = p + 8 * i;
    if (key && s[6] == 0 && s[7] == 0) {
      out[2 * i] = (uint8_t)(a.grayKey >> 8);
      out[2 * i + 1] = (uint8_t)a.grayKey;
    } else {
      out[2 * i] = s[0];
      out[2 * i + 1] = s[1];
    }
  }
  if (key) put16(rep.trns, a.grayKey);
  rep.bkgd = bkgdGray(opt, 16, 16);
  return rep;
}

PixelRep buildGrayAlpha16(const Image& img, const ReduceOptions& opt) {
  PixelRep rep = newRep(img, "gray-alpha16", 4, 16, 2);
  allocRows(rep);
  uint8_t* out = rep.storage->data();
  const uint8_t* p = img.px.data();
  size_t n = img.pixelCount();
  for (size_t i = 0; i < n; ++i) {
    const uint8_t* s = p + 8 * i;
    uint8_t* d = out + 4 * i;
    d[0] = s[0]; d[1] = s[1]; d[2] = s[6]; d[3] = s[7];
  }
  rep.bkgd = bkgdGray(opt, 16, 16);
  return rep;
}

PixelRep buildRGB16(const Image& img, const Analysis16& a, const ReduceOptions& opt) {
  bool key = a.alpha == AlphaKind::Key;
  PixelRep rep = newRep(img, "rgb16", 2, 16, 3);
  allocRows(rep);
  uint8_t* out = rep.storage->data();
  const uint8_t* p = img.px.data();
  size_t n = img.pixelCount();
  uint8_t k[6];
  for (int i = 0; i < 6; ++i) k[i] = (uint8_t)(a.rgbKey >> (40 - 8 * i));
  for (size_t i = 0; i < n; ++i) {
    const uint8_t* s = p + 8 * i;
    uint8_t* d = out + 6 * i;
    if (key && s[6] == 0 && s[7] == 0) memcpy(d, k, 6);
    else memcpy(d, s, 6);
  }
  if (key) rep.trns.assign(k, k + 6);
  rep.bkgd = bkgdRGB(opt);
  return rep;
}

PixelRep buildRGBA16(const Image& img, const ReduceOptions& opt) {
  PixelRep rep = newRep(img, "rgba16", 6, 16, 4);
  rep.rows = img.px.data();
  rep.bkgd = bkgdRGB(opt);
  return rep;
}

void sortCandidates(std::vector<Candidate>& c) {
  std::stable_sort(c.begin(), c.end(), [](const Candidate& x, const Candidate& y) {
    if (x.cost != y.cost) return x.cost < y.cost;
    return (int)x.kind < (int)y.kind;
  });
}

size_t repBudget(Effort e) {
  switch (e) {
    case Effort::Fast: return 1;
    case Effort::Normal: return 2;
    case Effort::Extra: return 3;
    case Effort::Max: return 5;
  }
  return 2;
}

std::vector<PalOrder> paletteOrders(Effort e) {
  switch (e) {
    case Effort::Fast:
    case Effort::Normal: return {PalOrder::Luma};
    case Effort::Extra: return {PalOrder::Luma, PalOrder::Scan};
    case Effort::Max: return {PalOrder::Luma, PalOrder::Scan, PalOrder::Chain};
  }
  return {PalOrder::Luma};
}

}  // namespace

const char* colorTypeName(uint8_t ct) {
  switch (ct) {
    case 0: return "gray";
    case 2: return "rgb";
    case 3: return "palette";
    case 4: return "gray-alpha";
    case 6: return "rgba";
  }
  return "unknown";
}

size_t countColors8(const Image& img, size_t limit) {
  // Hash set of packed colors; stops early once `limit` is exceeded.
  size_t cap = 1024;
  while (cap < limit * 4) cap <<= 1;
  std::vector<uint32_t> keys(cap);
  std::vector<uint8_t> used(cap, 0);
  size_t count = 0;
  const uint8_t* p = img.px.data();
  size_t n = img.pixelCount();
  uint32_t prev = 0;
  bool havePrev = false;
  unsigned shift = 0;
  while ((1ull << (32 - shift)) > cap) ++shift;
  for (size_t i = 0; i < n; ++i) {
    uint32_t c = load8(p + 4 * i);
    if (havePrev && c == prev) continue;
    prev = c;
    havePrev = true;
    size_t h = (size_t)((c * 0x9E3779B1u) >> shift);
    for (;;) {
      if (!used[h]) {
        used[h] = 1;
        keys[h] = c;
        if (++count > limit) return count;
        break;
      }
      if (keys[h] == c) break;
      h = (h + 1) & (cap - 1);
    }
  }
  return count;
}

std::vector<PixelRep> buildRepresentations(Image& img, ReduceOptions opt) {
  size_t n = img.pixelCount();

  // Clean fully transparent pixels if allowed.
  if (opt.cleanTransparent) {
    if (img.depth == 8) {
      uint8_t* p = img.px.data();
      for (size_t i = 0; i < n; ++i)
        if (p[4 * i + 3] == 0) memset(p + 4 * i, 0, 4);
    } else {
      uint8_t* p = img.px.data();
      for (size_t i = 0; i < n; ++i)
        if (p[8 * i + 6] == 0 && p[8 * i + 7] == 0) memset(p + 8 * i, 0, 8);
    }
  }

  // 16 -> 8 bit when every sample (and the background) is exactly representable.
  if (img.depth == 16) {
    const uint8_t* p = img.px.data();
    bool can8 = true;
    size_t bytes = n * 8;
    for (size_t i = 0; i < bytes; i += 2) {
      if (p[i] != p[i + 1]) {
        can8 = false;
        break;
      }
    }
    if (opt.hasBackground) {
      for (unsigned v : {opt.bgR, opt.bgG, opt.bgB})
        if ((v >> 8) != (v & 255u)) can8 = false;
    }
    if (can8) {
      PixelBuffer px8(n * 4);
      uint8_t* d = px8.data();
      for (size_t i = 0; i < n * 4; ++i) d[i] = p[2 * i];
      img.px = std::move(px8);
      img.depth = 8;
      opt.bgR >>= 8;
      opt.bgG >>= 8;
      opt.bgB >>= 8;
    }
  }

  bool allowGray = opt.constraint != ClassConstraint::ColorOnly;
  bool allowColor = opt.constraint != ClassConstraint::GrayOnly;
  std::vector<PixelRep> reps;

  if (img.depth == 8) {
    Analysis8 a = analyse8(img, opt);
    std::vector<Candidate> cands;
    auto collect = [&](bool gOK, bool cOK) {
      cands.clear();
      if (a.gray && gOK) {
        if (a.alpha == AlphaKind::Opaque) cands.push_back({kGray, a.grayBits});
        else if (a.alpha == AlphaKind::Key && a.grayKeyOK) cands.push_back({kGray, a.grayKeyBits});
        if (a.alpha != AlphaKind::Opaque) cands.push_back({kGrayAlpha, 16});
      }
      if (cOK) {
        if (a.paletteOK) {
          size_t cnt = a.table.colors.size() + (opt.hasBackground ? 1 : 0);
          cands.push_back({kPalette, cnt <= 2 ? 1 : cnt <= 4 ? 2 : cnt <= 16 ? 4 : 8});
        }
        if (a.alpha == AlphaKind::Opaque || (a.alpha == AlphaKind::Key && a.rgbKeyOK)) cands.push_back({kRGB, 24});
        if (a.alpha != AlphaKind::Opaque) cands.push_back({kRGBA, 32});
      }
    };
    collect(allowGray, allowColor);
    if (cands.empty()) collect(true, true);  // inconsistent constraint: fall back
    sortCandidates(cands);
    // Quantize mode prefers palette/gray reps; small images also try the
    // others since PLTE overhead can dominate there.
    if (opt.paletteMode && img.pixelCount() > 512 * 512) {
      std::vector<Candidate> keep;
      for (const auto& c : cands)
        if (c.kind == kPalette || c.kind == kGray) keep.push_back(c);
      if (!keep.empty()) cands = keep;
    }
    size_t budget = repBudget(opt.effort);
    if (cands.size() > budget) cands.resize(budget);
    for (const auto& c : cands) {
      switch (c.kind) {
        case kGray: reps.push_back(buildGray8(img, a, opt)); break;
        case kGrayAlpha: reps.push_back(buildGrayAlpha8(img, opt)); break;
        case kPalette:
          for (PalOrder o : paletteOrders(opt.effort)) reps.push_back(buildPalette(img, a, opt, o));
          break;
        case kRGB: reps.push_back(buildRGB8(img, a, opt)); break;
        case kRGBA: reps.push_back(buildRGBA8(img, opt)); break;
      }
    }
  } else {
    Analysis16 a = analyse16(img, opt);
    std::vector<Candidate> cands;
    auto collect = [&](bool gOK, bool cOK) {
      cands.clear();
      if (a.gray && gOK) {
        if (a.alpha == AlphaKind::Opaque || (a.alpha == AlphaKind::Key && a.grayKeyOK)) cands.push_back({kGray, 16});
        if (a.alpha != AlphaKind::Opaque) cands.push_back({kGrayAlpha, 32});
      }
      if (cOK) {
        if (a.alpha == AlphaKind::Opaque || (a.alpha == AlphaKind::Key && a.rgbKeyOK)) cands.push_back({kRGB, 48});
        if (a.alpha != AlphaKind::Opaque) cands.push_back({kRGBA, 64});
      }
    };
    collect(allowGray, allowColor);
    if (cands.empty()) collect(true, true);
    sortCandidates(cands);
    size_t budget = repBudget(opt.effort);
    if (cands.size() > budget) cands.resize(budget);
    for (const auto& c : cands) {
      switch (c.kind) {
        case kGray: reps.push_back(buildGray16(img, a, opt)); break;
        case kGrayAlpha: reps.push_back(buildGrayAlpha16(img, opt)); break;
        case kRGB: reps.push_back(buildRGB16(img, a, opt)); break;
        case kRGBA: reps.push_back(buildRGBA16(img, opt)); break;
        default: break;
      }
    }
  }
  if (reps.empty()) throw EngineError(kExitInternal, "internal error: no valid color representation");
  return reps;
}

}  // namespace imin
