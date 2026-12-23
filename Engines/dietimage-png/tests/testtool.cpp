// Part of Diet Image. Original implementation.
//
// Test helper for dietimage-png (not shipped). Subcommands:
//   gen <dir> [rgbIcc] [grayIcc]  generate deterministic test PNGs
//   compare <a.png> <b.png> [--ignore-transparent-rgb]
//                                  decode both to RGBA16 with lodepng, compare
//   chunks <file.png>              print chunk types, one per line
//   info <file.png>                print "colortype bitdepth palettesize w h"
//   unique <file.png>              number of distinct RGBA8 colors
//   mse <a.png> <b.png>            plain RGBA8 MSE and PSNR between two images
//   alpha <a.png> <b.png>          number of pixels whose 8-bit alpha differs
//   visible <a.png> <b.png>        max abs difference of premultiplied RGBA8
//   bkgd <file.png>                bKGD color as 16-bit "r g b" (or "none")

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <set>
#include <string>
#include <vector>

#include <zlib.h>

#include "lodepng.h"

namespace {

typedef std::vector<unsigned char> Bytes;

struct Rng {
  uint64_t s;
  explicit Rng(uint64_t seed) : s(seed * 2654435761ull + 1) {}
  uint32_t next() {
    s ^= s << 13;
    s ^= s >> 7;
    s ^= s << 17;
    return (uint32_t)(s >> 11);
  }
  int range(int n) { return (int)(next() % (uint32_t)n); }
};

void die(const std::string& m) {
  fprintf(stderr, "testtool: %s\n", m.c_str());
  exit(2);
}

Bytes readFile(const std::string& p) {
  Bytes b;
  if (lodepng::load_file(b, p)) die("cannot read " + p);
  return b;
}

void writeFile(const std::string& p, const Bytes& b) {
  if (lodepng::save_file(b, p)) die("cannot write " + p);
}

void put32(Bytes& o, uint32_t v) {
  o.push_back((unsigned char)(v >> 24));
  o.push_back((unsigned char)(v >> 16));
  o.push_back((unsigned char)(v >> 8));
  o.push_back((unsigned char)v);
}

Bytes chunk(const std::string& type, const Bytes& data) {
  Bytes c;
  put32(c, (uint32_t)data.size());
  c.insert(c.end(), type.begin(), type.end());
  c.insert(c.end(), data.begin(), data.end());
  uLong crc = crc32(0, (const Bytef*)&c[4], (uInt)(data.size() + 4));
  put32(c, (uint32_t)crc);
  return c;
}

Bytes str(const std::string& s) { return Bytes(s.begin(), s.end()); }

Bytes zcompress(const Bytes& in) {
  uLongf n = compressBound((uLong)in.size());
  Bytes out(n);
  if (compress2(out.data(), &n, in.data(), (uLong)in.size(), 9) != Z_OK) die("compress failed");
  out.resize(n);
  return out;
}

struct Parsed {
  std::vector<std::pair<std::string, Bytes>> chunks;
};

Parsed parse(const Bytes& f) {
  Parsed p;
  size_t pos = 8;
  while (pos + 12 <= f.size()) {
    uint32_t len = ((uint32_t)f[pos] << 24) | ((uint32_t)f[pos + 1] << 16) | ((uint32_t)f[pos + 2] << 8) | f[pos + 3];
    std::string t((const char*)&f[pos + 4], 4);
    if (pos + 12 + len > f.size()) break;
    p.chunks.push_back({t, Bytes(f.begin() + (long)pos + 8, f.begin() + (long)pos + 8 + len)});
    pos += 12 + len;
    if (t == "IEND") break;
  }
  return p;
}

Bytes rebuild(const Parsed& p) {
  Bytes o = {137, 80, 78, 71, 13, 10, 26, 10};
  for (const auto& c : p.chunks) {
    Bytes ch = chunk(c.first, c.second);
    o.insert(o.end(), ch.begin(), ch.end());
  }
  return o;
}

// Inserts chunks: `early` right after IHDR, `mid` before the first IDAT,
// `late` after the last IDAT.
Bytes insertChunks(const Bytes& png, const std::vector<std::pair<std::string, Bytes>>& early,
                   const std::vector<std::pair<std::string, Bytes>>& mid,
                   const std::vector<std::pair<std::string, Bytes>>& late) {
  Parsed p = parse(png);
  Parsed q;
  bool midDone = false;
  for (size_t i = 0; i < p.chunks.size(); ++i) {
    const auto& c = p.chunks[i];
    if (c.first == "IDAT" && !midDone) {
      for (const auto& m : mid) q.chunks.push_back(m);
      midDone = true;
    }
    if (c.first == "IEND")
      for (const auto& l : late) q.chunks.push_back(l);
    q.chunks.push_back(c);
    if (c.first == "IHDR")
      for (const auto& e : early) q.chunks.push_back(e);
  }
  return rebuild(q);
}

// Encodes raw pixels in exactly the given PNG color type / depth.
Bytes encodeRaw(const Bytes& raw, unsigned w, unsigned h, LodePNGColorType ct, unsigned bd,
                const std::vector<unsigned char>* palette = nullptr, bool interlace = false,
                const Bytes* trnsKey = nullptr) {
  lodepng::State st;
  st.info_raw.colortype = ct;
  st.info_raw.bitdepth = bd;
  st.info_png.color.colortype = ct;
  st.info_png.color.bitdepth = bd;
  st.encoder.auto_convert = 0;
  st.info_png.interlace_method = interlace ? 1 : 0;
  if (palette) {
    for (size_t i = 0; i + 4 <= palette->size(); i += 4) {
      lodepng_palette_add(&st.info_png.color, (*palette)[i], (*palette)[i + 1], (*palette)[i + 2], (*palette)[i + 3]);
      lodepng_palette_add(&st.info_raw, (*palette)[i], (*palette)[i + 1], (*palette)[i + 2], (*palette)[i + 3]);
    }
  }
  if (trnsKey) {
    st.info_png.color.key_defined = 1;
    st.info_raw.key_defined = 1;
    st.info_png.color.key_r = st.info_raw.key_r = ((*trnsKey)[0] << 8) | (*trnsKey)[1];
    st.info_png.color.key_g = st.info_raw.key_g = ((*trnsKey)[2] << 8) | (*trnsKey)[3];
    st.info_png.color.key_b = st.info_raw.key_b = ((*trnsKey)[4] << 8) | (*trnsKey)[5];
  }
  Bytes out;
  unsigned err = lodepng::encode(out, raw, w, h, st);
  if (err) die(std::string("encode failed: ") + lodepng_error_text(err));
  return out;
}

// Smooth "photographic" RGB field with a little noise.
void photoPixel(unsigned x, unsigned y, unsigned w, unsigned h, Rng& rng, double* rgb) {
  double fx = (double)x / w, fy = (double)y / h;
  double base = 0.5 + 0.35 * std::sin(fx * 5.1 + fy * 2.3) * std::cos(fy * 3.7 - fx * 1.3);
  double sky = 1.0 - fy;
  rgb[0] = 255 * (0.25 + 0.5 * base * fx + 0.2 * sky);
  rgb[1] = 255 * (0.2 + 0.55 * base * (1 - fx * 0.5) + 0.15 * std::sin(fx * 13 + fy * 7));
  rgb[2] = 255 * (0.3 + 0.45 * sky + 0.2 * base);
  // Soft circular "objects".
  double cx = fx - 0.62, cy = fy - 0.58;
  double r2 = cx * cx + cy * cy;
  if (r2 < 0.03) {
    double k = 1 - r2 / 0.03;
    rgb[0] = rgb[0] * (1 - k) + 230 * k;
    rgb[1] = rgb[1] * (1 - k) + 140 * k;
    rgb[2] = rgb[2] * (1 - k) + 60 * k;
  }
  for (int c = 0; c < 3; ++c) {
    rgb[c] += (double)rng.range(13) - 6.0;
    if (rgb[c] < 0) rgb[c] = 0;
    if (rgb[c] > 255) rgb[c] = 255;
  }
}

Bytes makeRGB8(unsigned w, unsigned h, uint64_t seed) {
  Rng rng(seed);
  Bytes raw((size_t)w * h * 3);
  for (unsigned y = 0; y < h; ++y)
    for (unsigned x = 0; x < w; ++x) {
      double c[3];
      photoPixel(x, y, w, h, rng, c);
      for (int k = 0; k < 3; ++k) raw[((size_t)y * w + x) * 3 + k] = (unsigned char)std::lround(c[k]);
    }
  return raw;
}

Bytes makeScreenshot(unsigned w, unsigned h) {
  Rng rng(42);
  Bytes raw((size_t)w * h * 3);
  auto set = [&](unsigned x, unsigned y, unsigned char r, unsigned char g, unsigned char b) {
    if (x >= w || y >= h) return;
    size_t i = ((size_t)y * w + x) * 3;
    raw[i] = r; raw[i + 1] = g; raw[i + 2] = b;
  };
  for (unsigned y = 0; y < h; ++y)
    for (unsigned x = 0; x < w; ++x) set(x, y, 236, 236, 238);
  // Menu bar, sidebar, window.
  for (unsigned y = 0; y < 28; ++y)
    for (unsigned x = 0; x < w; ++x) set(x, y, 250, 250, 250);
  for (unsigned y = 28; y < h; ++y)
    for (unsigned x = 0; x < 220; ++x) set(x, y, 222, 226, 232);
  for (unsigned y = 80; y < h - 60; ++y)
    for (unsigned x = 260; x < w - 40; ++x) set(x, y, 255, 255, 255);
  // Title bar gradient.
  for (unsigned y = 80; y < 110; ++y)
    for (unsigned x = 260; x < w - 40; ++x) {
      unsigned char v = (unsigned char)(245 - (y - 80) / 2);
      set(x, y, v, v, v);
    }
  // Traffic lights.
  const unsigned char tl[3][3] = {{255, 95, 87}, {255, 189, 46}, {40, 200, 64}};
  for (int k = 0; k < 3; ++k)
    for (int dy = -6; dy <= 6; ++dy)
      for (int dx = -6; dx <= 6; ++dx)
        if (dx * dx + dy * dy <= 36) set(280 + 20 * k + dx, 95 + dy, tl[k][0], tl[k][1], tl[k][2]);
  // "Text" lines of glyph-like blocks.
  for (unsigned line = 0; line < 40; ++line) {
    unsigned y0 = 130 + line * 18;
    if (y0 + 12 > h - 70) break;
    unsigned x = 290;
    while (x < w - 120) {
      unsigned glyphW = 4 + (unsigned)rng.range(5);
      if (rng.range(7) == 0) {
        x += 6;
        continue;
      }
      for (unsigned gy = 0; gy < 11; ++gy)
        for (unsigned gx = 0; gx < glyphW; ++gx)
          if (rng.range(3) != 0) {
            unsigned char v = (unsigned char)(30 + rng.range(40));
            set(x + gx, y0 + gy, v, v, (unsigned char)(v + 10));
          }
      x += glyphW + 2;
    }
  }
  // Sidebar items.
  for (unsigned i = 0; i < 20; ++i)
    for (unsigned y = 50 + i * 30; y < 50 + i * 30 + 14; ++y)
      for (unsigned x = 20; x < 20 + 60 + (i * 37) % 100; ++x) set(x, y, 60, 60, 70);
  // Accent button.
  for (unsigned y = h - 110; y < h - 80; ++y)
    for (unsigned x = w - 240; x < w - 80; ++x) set(x, y, 10, 132, 255);
  return raw;
}

void gen(const std::string& dir, const std::string& rgbIcc, const std::string& grayIcc) {
  auto path = [&](const char* n) { return dir + "/" + n; };
  Bytes iccRGB, iccGray;
  if (!rgbIcc.empty()) lodepng::load_file(iccRGB, rgbIcc);
  if (!grayIcc.empty()) lodepng::load_file(iccGray, grayIcc);
  if (iccRGB.size() < 132) die("need an RGB ICC profile");
  if (iccGray.size() < 132) die("need a gray ICC profile");
  auto iccp = [&](const Bytes& prof, const char* name) {
    Bytes d = str(name);
    d.push_back(0);
    d.push_back(0);
    Bytes z = zcompress(prof);
    d.insert(d.end(), z.begin(), z.end());
    return d;
  };

  // --- RGB 8 (photo-like, many colors)
  const unsigned W = 256, H = 192;
  Bytes rgb = makeRGB8(W, H, 1);
  Bytes rgbPng = encodeRaw(rgb, W, H, LCT_RGB, 8);
  writeFile(path("rgb8.png"), rgbPng);

  // --- RGBA 8 with smooth alpha
  {
    Rng rng(2);
    Bytes raw((size_t)W * H * 4);
    for (unsigned y = 0; y < H; ++y)
      for (unsigned x = 0; x < W; ++x) {
        size_t i = ((size_t)y * W + x);
        raw[4 * i] = rgb[3 * i];
        raw[4 * i + 1] = rgb[3 * i + 1];
        raw[4 * i + 2] = rgb[3 * i + 2];
        double d = std::hypot((double)x - W / 2.0, (double)y - H / 2.0) / (W / 2.0);
        int a = (int)std::lround(255 * (1.2 - d));
        raw[4 * i + 3] = (unsigned char)std::max(0, std::min(255, a));
      }
    writeFile(path("rgba8.png"), encodeRaw(raw, W, H, LCT_RGBA, 8));
  }

  // --- Gray 8 and gray+alpha 8
  {
    Bytes g((size_t)W * H), ga((size_t)W * H * 2);
    Rng rng(3);
    for (unsigned y = 0; y < H; ++y)
      for (unsigned x = 0; x < W; ++x) {
        size_t i = (size_t)y * W + x;
        int v = (int)(x + y / 2) % 256 + rng.range(5) - 2;
        v = std::max(0, std::min(255, v));
        g[i] = (unsigned char)v;
        ga[2 * i] = (unsigned char)v;
        ga[2 * i + 1] = (unsigned char)((x * 255) / (W - 1));
      }
    writeFile(path("gray8.png"), encodeRaw(g, W, H, LCT_GREY, 8));
    writeFile(path("gray_alpha8.png"), encodeRaw(ga, W, H, LCT_GREY_ALPHA, 8));
  }

  // --- Low bit depth gray (1/2/4) with patterns
  for (unsigned bd : {1u, 2u, 4u}) {
    unsigned maxv = (1u << bd) - 1;
    Bytes g8((size_t)W * H);
    for (unsigned y = 0; y < H; ++y)
      for (unsigned x = 0; x < W; ++x) g8[(size_t)y * W + x] = (unsigned char)(((x / 8 + y / 8) % (maxv + 1)) * 255 / maxv);
    // Encode from 8-bit raw into a bd-bit PNG (values are exactly representable).
    lodepng::State st;
    st.info_raw.colortype = LCT_GREY;
    st.info_raw.bitdepth = 8;
    st.info_png.color.colortype = LCT_GREY;
    st.info_png.color.bitdepth = bd;
    st.encoder.auto_convert = 0;
    Bytes out;
    if (lodepng::encode(out, g8, W, H, st)) die("gray low-bit encode failed");
    std::string n = "gray" + std::to_string(bd) + ".png";
    writeFile(path(n.c_str()), out);
  }

  // --- Palette images: 8-bit with 200 colors (+ some translucent), and 1/2/4 bit
  {
    std::vector<unsigned char> pal;
    Rng rng(4);
    for (int i = 0; i < 200; ++i) {
      pal.push_back((unsigned char)rng.range(256));
      pal.push_back((unsigned char)rng.range(256));
      pal.push_back((unsigned char)rng.range(256));
      pal.push_back((unsigned char)(i < 10 ? 40 + i * 20 : 255));
    }
    Bytes idx((size_t)W * H);
    for (unsigned y = 0; y < H; ++y)
      for (unsigned x = 0; x < W; ++x) idx[(size_t)y * W + x] = (unsigned char)(((x / 6) * 7 + (y / 5) * 3) % 200);
    writeFile(path("palette8.png"), encodeRaw(idx, W, H, LCT_PALETTE, 8, &pal));
    for (unsigned bd : {1u, 2u, 4u}) {
      unsigned n = 1u << bd;
      std::vector<unsigned char> p2(pal.begin() + 40, pal.begin() + 40 + 4 * n);
      Bytes id2((size_t)W * H);
      for (unsigned y = 0; y < H; ++y)
        for (unsigned x = 0; x < W; ++x) id2[(size_t)y * W + x] = (unsigned char)((x / 10 + y / 7) % n);
      // lodepng wants packed input for palette < 8 bits when raw depth == bd: use raw depth 8.
      lodepng::State st;
      st.info_raw.colortype = LCT_PALETTE;
      st.info_raw.bitdepth = 8;
      st.info_png.color.colortype = LCT_PALETTE;
      st.info_png.color.bitdepth = bd;
      st.encoder.auto_convert = 0;
      for (size_t i = 0; i < p2.size(); i += 4) {
        lodepng_palette_add(&st.info_png.color, p2[i], p2[i + 1], p2[i + 2], p2[i + 3]);
        lodepng_palette_add(&st.info_raw, p2[i], p2[i + 1], p2[i + 2], p2[i + 3]);
      }
      Bytes out;
      unsigned err = lodepng::encode(out, id2, W, H, st);
      if (err) die(std::string("palette low-bit encode failed: ") + lodepng_error_text(err));
      std::string name = "palette" + std::to_string(bd) + ".png";
      writeFile(path(name.c_str()), out);
    }
  }

  // --- 16-bit: true 16-bit RGB, reducible RGBA16, true gray16, reducible gray16
  {
    Rng rng(5);
    Bytes rgb16((size_t)W * H * 6), rgba16r((size_t)W * H * 8), g16((size_t)W * H * 2), g16r((size_t)W * H * 2);
    for (unsigned y = 0; y < H; ++y)
      for (unsigned x = 0; x < W; ++x) {
        size_t i = (size_t)y * W + x;
        for (int c = 0; c < 3; ++c) {
          unsigned v = (unsigned)((x * 256 + y * 97 * (c + 1) + (unsigned)rng.range(64)) & 0xFFFF);
          rgb16[6 * i + 2 * c] = (unsigned char)(v >> 8);
          rgb16[6 * i + 2 * c + 1] = (unsigned char)v;
          unsigned char b8 = rgb[3 * i + (size_t)c];
          rgba16r[8 * i + 2 * c] = b8;
          rgba16r[8 * i + 2 * c + 1] = b8;
        }
        unsigned char a8 = (unsigned char)(x < 20 ? 0 : 255 - (y % 64));
        rgba16r[8 * i + 6] = a8;
        rgba16r[8 * i + 7] = a8;
        unsigned gv = (unsigned)(x * 250 + y * 3) & 0xFFFF;
        g16[2 * i] = (unsigned char)(gv >> 8);
        g16[2 * i + 1] = (unsigned char)gv;
        unsigned char g8 = (unsigned char)((x + y) & 255);
        g16r[2 * i] = g8;
        g16r[2 * i + 1] = g8;
      }
    writeFile(path("rgb16.png"), encodeRaw(rgb16, W, H, LCT_RGB, 16));
    writeFile(path("rgba16_reducible.png"), encodeRaw(rgba16r, W, H, LCT_RGBA, 16));
    writeFile(path("gray16.png"), encodeRaw(g16, W, H, LCT_GREY, 16));
    writeFile(path("gray16_reducible.png"), encodeRaw(g16r, W, H, LCT_GREY, 16));
  }

  // --- Interlaced input
  writeFile(path("interlaced.png"), encodeRaw(rgb, W, H, LCT_RGB, 8, nullptr, true));

  // --- Metadata-rich RGB image (with an RGB ICC profile)
  {
    Bytes gama = {0, 0, 0xB1, 0x8F};
    Bytes chrm;
    for (uint32_t v : {31270u, 32900u, 64000u, 33000u, 30000u, 60000u, 15000u, 6000u}) put32(chrm, v);
    Bytes phys;
    put32(phys, 2835);
    put32(phys, 2835);
    phys.push_back(1);
    Bytes sbit = {7, 8, 6};
    Bytes bkgd = {0, 10, 0, 20, 0, 30};
    Bytes text1 = str("Copyright");
    text1.push_back(0);
    Bytes t1b = str("(c) Diet Image tests");
    text1.insert(text1.end(), t1b.begin(), t1b.end());
    Bytes text2 = str("Comment");
    text2.push_back(0);
    Bytes t2b = str("this comment should be stripped by default");
    text2.insert(text2.end(), t2b.begin(), t2b.end());
    Bytes ztxt = str("Description");
    ztxt.push_back(0);
    ztxt.push_back(0);
    Bytes zz = zcompress(str("A compressed description text chunk, repeated repeated repeated."));
    ztxt.insert(ztxt.end(), zz.begin(), zz.end());
    Bytes itxt = str("Author");
    for (int k = 0; k < 3; ++k) itxt.push_back(0);  // null, compression flag, method
    Bytes lang = str("en");
    itxt.insert(itxt.end(), lang.begin(), lang.end());
    itxt.push_back(0);
    itxt.push_back(0);  // empty translated keyword
    Bytes ab = str("Jane Tester");
    itxt.insert(itxt.end(), ab.begin(), ab.end());
    Bytes time = {0x07, 0xE9, 3, 14, 15, 9, 26};
    // Minimal big-endian TIFF header as EXIF payload.
    Bytes exif = {'M', 'M', 0, 42, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0};
    Bytes unknown = str("private data for an unknown chunk");
    Bytes png = insertChunks(rgbPng,
                             {{"iCCP", iccp(iccRGB, "Display P3")}, {"gAMA", gama}, {"cHRM", chrm}, {"sBIT", sbit}},
                             {{"bKGD", bkgd}, {"pHYs", phys}, {"eXIf", exif}, {"tEXt", text1}, {"prVt", unknown}},
                             {{"tEXt", text2}, {"zTXt", ztxt}, {"iTXt", itxt}, {"tIME", time}});
    writeFile(path("meta.png"), png);
    // Same file with a broken CRC on the first tEXt chunk (ancillary: droppable).
    Bytes bad = png;
    for (size_t i = 8; i + 8 < bad.size();) {
      uint32_t len = ((uint32_t)bad[i] << 24) | ((uint32_t)bad[i + 1] << 16) | ((uint32_t)bad[i + 2] << 8) | bad[i + 3];
      if (memcmp(&bad[i + 4], "tEXt", 4) == 0) {
        bad[i + 8 + len] ^= 0xFF;
        break;
      }
      i += 12 + len;
    }
    writeFile(path("meta_badcrc.png"), bad);

    // sRGB variant with only sRGB + pHYs.
    Bytes png2 = insertChunks(rgbPng, {{"sRGB", Bytes{0}}}, {{"pHYs", phys}}, {});
    writeFile(path("meta_srgb.png"), png2);
  }

  // --- Gray-type image with a gray ICC profile (must stay gray).
  {
    Bytes g((size_t)W * H);
    for (unsigned y = 0; y < H; ++y)
      for (unsigned x = 0; x < W; ++x) g[(size_t)y * W + x] = (unsigned char)((x / 16) * 17);  // 16 levels
    Bytes base = encodeRaw(g, W, H, LCT_GREY, 8);
    writeFile(path("gray_icc.png"), insertChunks(base, {{"iCCP", iccp(iccGray, "Gray")}}, {}, {}));
  }
  // --- RGB-type image with only gray pixels and an RGB ICC profile (must stay color).
  {
    Bytes c((size_t)W * H * 3);
    for (unsigned y = 0; y < H; ++y)
      for (unsigned x = 0; x < W; ++x)
        for (int k = 0; k < 3; ++k) c[((size_t)y * W + x) * 3 + k] = (unsigned char)((x + y) & 255);
    Bytes base = encodeRaw(c, W, H, LCT_RGB, 8);
    writeFile(path("rgb_graypixels_icc.png"), insertChunks(base, {{"iCCP", iccp(iccRGB, "Display P3")}}, {}, {}));
    // Same pixels without a profile: may become gray.
    writeFile(path("rgb_graypixels.png"), base);
  }

  // --- Transparent pixels with varying RGB (bit-exact preservation test).
  {
    Rng rng(6);
    Bytes raw((size_t)W * H * 4);
    for (unsigned y = 0; y < H; ++y)
      for (unsigned x = 0; x < W; ++x) {
        size_t i = (size_t)y * W + x;
        bool hole = ((x / 16) + (y / 16)) % 3 == 0;
        raw[4 * i] = (unsigned char)(hole ? rng.range(256) : (x * 3) & 255);
        raw[4 * i + 1] = (unsigned char)(hole ? rng.range(256) : (y * 2) & 255);
        raw[4 * i + 2] = (unsigned char)(hole ? rng.range(256) : 128);
        raw[4 * i + 3] = hole ? 0 : 255;
      }
    writeFile(path("transparent_rgb.png"), encodeRaw(raw, W, H, LCT_RGBA, 8));
  }

  // --- Binary alpha with one consistent transparent color (tRNS key candidate).
  {
    Bytes raw((size_t)W * H * 4);
    for (unsigned y = 0; y < H; ++y)
      for (unsigned x = 0; x < W; ++x) {
        size_t i = (size_t)y * W + x;
        bool hole = ((x / 20) + (y / 20)) % 2 == 0;
        if (hole) {
          raw[4 * i] = 1; raw[4 * i + 1] = 2; raw[4 * i + 2] = 3; raw[4 * i + 3] = 0;
        } else {
          size_t j = 3 * i;
          raw[4 * i] = rgb[j]; raw[4 * i + 1] = rgb[j + 1]; raw[4 * i + 2] = rgb[j + 2]; raw[4 * i + 3] = 255;
        }
      }
    writeFile(path("keycolor.png"), encodeRaw(raw, W, H, LCT_RGBA, 8));
  }

  // --- RGB with a tRNS key color in the input.
  {
    Bytes key = {0, rgb[0], 0, rgb[1], 0, rgb[2]};
    writeFile(path("rgb_trns.png"), encodeRaw(rgb, W, H, LCT_RGB, 8, nullptr, false, &key));
  }

  // --- Large photographic-like image (3000x2000) and screenshot-like image.
  {
    const unsigned LW = 3000, LH = 2000;
    Bytes big = makeRGB8(LW, LH, 7);
    lodepng::State st;
    st.info_raw.colortype = LCT_RGB;
    st.info_raw.bitdepth = 8;
    st.info_png.color.colortype = LCT_RGB;
    st.info_png.color.bitdepth = 8;
    st.encoder.auto_convert = 0;
    st.encoder.zlibsettings.windowsize = 2048;  // quick, not optimal
    st.encoder.filter_strategy = LFS_ZERO;
    Bytes out;
    if (lodepng::encode(out, big, LW, LH, st)) die("large encode failed");
    writeFile(path("large.png"), out);
  }
  {
    const unsigned SW = 1440, SH = 900;
    Bytes shot = makeScreenshot(SW, SH);
    writeFile(path("screenshot.png"), encodeRaw(shot, SW, SH, LCT_RGB, 8));
  }

  // --- Gray with binary alpha and a consistent transparent gray (gray + tRNS key).
  {
    Bytes ga((size_t)W * H * 2);
    for (unsigned y = 0; y < H; ++y)
      for (unsigned x = 0; x < W; ++x) {
        size_t i = (size_t)y * W + x;
        bool hole = (x / 32 + y / 32) % 2 == 0;
        ga[2 * i] = hole ? 7 : (unsigned char)(16 + (x + y) % 200);
        ga[2 * i + 1] = hole ? 0 : 255;
      }
    writeFile(path("graykey.png"), encodeRaw(ga, W, H, LCT_GREY_ALPHA, 8));
  }
  // --- Palette image with a bKGD index.
  {
    Parsed p = parse(readFile(path("palette8.png")));
    Parsed q;
    for (const auto& c : p.chunks) {
      if (c.first == "IDAT" && (q.chunks.empty() || q.chunks.back().first != "bKGD" ) &&
          (q.chunks.empty() || q.chunks.back().first != "IDAT"))
        q.chunks.push_back({"bKGD", Bytes{17}});
      q.chunks.push_back(c);
    }
    writeFile(path("palette_bkgd.png"), rebuild(q));
    // Gray 16-bit with a bKGD value that is not representable in 8 bits.
    Bytes g16((size_t)W * H * 2);
    for (size_t i = 0; i < (size_t)W * H; ++i) {
      g16[2 * i] = (unsigned char)(i % 251);
      g16[2 * i + 1] = (unsigned char)(i % 251);
    }
    Bytes base = encodeRaw(g16, W, H, LCT_GREY, 16);
    writeFile(path("gray16_bkgd.png"), insertChunks(base, {}, {{"bKGD", Bytes{0x12, 0x34}}}, {}));
  }
  // --- Degenerate sizes and a fully transparent image with random RGB.
  {
    Bytes one = {10, 200, 30, 128};
    writeFile(path("tiny1x1.png"), encodeRaw(one, 1, 1, LCT_RGBA, 8));
    Bytes row(1000 * 3), col(1000 * 3);
    for (unsigned i = 0; i < 1000; ++i)
      for (int c = 0; c < 3; ++c) {
        row[3 * i + (size_t)c] = (unsigned char)((i * (c + 1)) & 255);
        col[3 * i + (size_t)c] = (unsigned char)((i * (c + 3)) & 255);
      }
    writeFile(path("row1000x1.png"), encodeRaw(row, 1000, 1, LCT_RGB, 8));
    writeFile(path("col1x1000.png"), encodeRaw(col, 1, 1000, LCT_RGB, 8));
    Rng rng(9);
    Bytes t(64 * 64 * 4);
    for (size_t i = 0; i < 64 * 64; ++i) {
      t[4 * i] = (unsigned char)rng.range(256);
      t[4 * i + 1] = (unsigned char)rng.range(256);
      t[4 * i + 2] = (unsigned char)rng.range(256);
      t[4 * i + 3] = 0;
    }
    writeFile(path("alltransparent.png"), encodeRaw(t, 64, 64, LCT_RGBA, 8));
  }

  // --- APNG: add acTL + fcTL to a normal PNG.
  {
    Bytes actl;
    put32(actl, 1);
    put32(actl, 0);
    Bytes fctl;
    put32(fctl, 0);
    put32(fctl, W);
    put32(fctl, H);
    put32(fctl, 0);
    put32(fctl, 0);
    fctl.push_back(0); fctl.push_back(1); fctl.push_back(0); fctl.push_back(0);
    writeFile(path("animated.png"), insertChunks(rgbPng, {{"acTL", actl}}, {{"fcTL", fctl}}, {}));
  }

  // --- Broken inputs.
  {
    Bytes t(rgbPng.begin(), rgbPng.begin() + (long)(rgbPng.size() * 2 / 3));
    writeFile(path("truncated.png"), t);
    Bytes c = rgbPng;
    c[c.size() / 2] ^= 0x5A;
    writeFile(path("corrupt_crc.png"), c);
    // Valid CRCs but garbage deflate data.
    Parsed p = parse(rgbPng);
    for (auto& ch : p.chunks)
      if (ch.first == "IDAT")
        for (size_t k = 2; k < ch.second.size(); k += 7) ch.second[k] ^= 0xA5;
    writeFile(path("corrupt_zlib.png"), rebuild(p));
    Bytes n = str("This is not a PNG file.\nJust some text.\n");
    writeFile(path("notpng.png"), n);
    writeFile(path("empty.png"), Bytes());
  }
}

bool decode16(const std::string& file, Bytes& px, unsigned& w, unsigned& h) {
  Bytes f = readFile(file);
  lodepng::State st;
  st.info_raw.colortype = LCT_RGBA;
  st.info_raw.bitdepth = 16;
  unsigned err = lodepng::decode(px, w, h, st, f);
  if (err) {
    fprintf(stderr, "decode %s: %s\n", file.c_str(), lodepng_error_text(err));
    return false;
  }
  return true;
}

bool decode8(const std::string& file, Bytes& px, unsigned& w, unsigned& h) {
  Bytes f = readFile(file);
  unsigned err = lodepng::decode(px, w, h, f, LCT_RGBA, 8);
  if (err) {
    fprintf(stderr, "decode %s: %s\n", file.c_str(), lodepng_error_text(err));
    return false;
  }
  return true;
}

}  // namespace

int main(int argc, char** argv) {
  if (argc < 2) die("missing command");
  std::string cmd = argv[1];
  if (cmd == "gen" && argc >= 3) {
    gen(argv[2], argc > 3 ? argv[3] : "", argc > 4 ? argv[4] : "");
    return 0;
  }
  if (cmd == "compare" && argc >= 4) {
    bool ignoreTransparent = argc > 4 && std::string(argv[4]) == "--ignore-transparent-rgb";
    Bytes a, b;
    unsigned wa, ha, wb, hb;
    if (!decode16(argv[2], a, wa, ha) || !decode16(argv[3], b, wb, hb)) return 2;
    if (wa != wb || ha != hb) {
      printf("size mismatch %ux%u vs %ux%u\n", wa, ha, wb, hb);
      return 1;
    }
    size_t diff = 0;
    for (size_t i = 0; i < a.size(); i += 8) {
      bool transparentA = a[i + 6] == 0 && a[i + 7] == 0;
      bool transparentB = b[i + 6] == 0 && b[i + 7] == 0;
      if (ignoreTransparent && transparentA && transparentB) continue;
      if (memcmp(&a[i], &b[i], 8) != 0) ++diff;
    }
    if (diff) {
      printf("%zu pixels differ\n", diff);
      return 1;
    }
    printf("identical\n");
    return 0;
  }
  if (cmd == "chunks" && argc >= 3) {
    Parsed p = parse(readFile(argv[2]));
    for (const auto& c : p.chunks) {
      std::string extra;
      if (c.first == "tEXt" || c.first == "zTXt" || c.first == "iTXt") {
        extra = " ";
        for (unsigned char ch : c.second) {
          if (!ch) break;
          extra.push_back((char)ch);
        }
      }
      printf("%s%s\n", c.first.c_str(), extra.c_str());
    }
    return 0;
  }
  if (cmd == "info" && argc >= 3) {
    Bytes f = readFile(argv[2]);
    Parsed p = parse(f);
    if (p.chunks.empty() || p.chunks[0].first != "IHDR") die("no IHDR");
    const Bytes& ih = p.chunks[0].second;
    size_t palSize = 0;
    for (const auto& c : p.chunks)
      if (c.first == "PLTE") palSize = c.second.size() / 3;
    unsigned w = ((unsigned)ih[0] << 24) | ((unsigned)ih[1] << 16) | ((unsigned)ih[2] << 8) | ih[3];
    unsigned h = ((unsigned)ih[4] << 24) | ((unsigned)ih[5] << 16) | ((unsigned)ih[6] << 8) | ih[7];
    printf("%u %u %zu %u %u\n", ih[9], ih[8], palSize, w, h);
    return 0;
  }
  if (cmd == "unique" && argc >= 3) {
    Bytes px;
    unsigned w, h;
    if (!decode8(argv[2], px, w, h)) return 2;
    std::set<uint32_t> s;
    for (size_t i = 0; i < px.size(); i += 4)
      s.insert(((uint32_t)px[i] << 24) | ((uint32_t)px[i + 1] << 16) | ((uint32_t)px[i + 2] << 8) | px[i + 3]);
    printf("%zu\n", s.size());
    return 0;
  }
  if (cmd == "mse" && argc >= 4) {
    Bytes a, b;
    unsigned wa, ha, wb, hb;
    if (!decode8(argv[2], a, wa, ha) || !decode8(argv[3], b, wb, hb)) return 2;
    if (wa != wb || ha != hb) die("size mismatch");
    double s = 0;
    for (size_t i = 0; i < a.size(); ++i) {
      double d = (double)a[i] - (double)b[i];
      s += d * d;
    }
    double mse = s / (double)a.size();
    double psnr = mse > 0 ? 10 * std::log10(255.0 * 255.0 / mse) : 99.0;
    printf("%.4f %.2f\n", mse, psnr);
    return 0;
  }
  if (cmd == "bkgd" && argc >= 3) {
    Parsed p = parse(readFile(argv[2]));
    const Bytes& ih = p.chunks[0].second;
    unsigned bd = ih[8], ct = ih[9];
    Bytes plte, bk;
    for (const auto& c : p.chunks) {
      if (c.first == "PLTE") plte = c.second;
      if (c.first == "bKGD") bk = c.second;
    }
    if (bk.empty()) {
      printf("none\n");
      return 0;
    }
    unsigned r, g, b;
    if (ct == 3) {
      r = plte[3 * bk[0]] * 257u; g = plte[3 * bk[0] + 1] * 257u; b = plte[3 * bk[0] + 2] * 257u;
    } else {
      unsigned maxv = bd == 16 ? 65535u : (1u << bd) - 1u;
      auto v = [&](size_t o) { return (((unsigned)bk[o] << 8) | bk[o + 1]) * 65535u / maxv; };
      if (ct == 0 || ct == 4) r = g = b = v(0);
      else { r = v(0); g = v(2); b = v(4); }
    }
    printf("%u %u %u\n", r, g, b);
    return 0;
  }
  if ((cmd == "alpha" || cmd == "visible") && argc >= 4) {
    Bytes a, b;
    unsigned wa, ha, wb, hb;
    if (!decode8(argv[2], a, wa, ha) || !decode8(argv[3], b, wb, hb)) return 2;
    if (wa != wb || ha != hb) die("size mismatch");
    if (cmd == "alpha") {
      size_t diff = 0;
      for (size_t i = 3; i < a.size(); i += 4) diff += a[i] != b[i];
      printf("%zu\n", diff);
      return 0;
    }
    int maxd = 0;
    for (size_t i = 0; i < a.size(); i += 4) {
      for (int c = 0; c < 4; ++c) {
        int va = c == 3 ? a[i + 3] : a[i + c] * a[i + 3] / 255;
        int vb = c == 3 ? b[i + 3] : b[i + c] * b[i + 3] / 255;
        maxd = std::max(maxd, std::abs(va - vb));
      }
    }
    printf("%d\n", maxd);
    return 0;
  }
  die("bad arguments");
  return 2;
}
