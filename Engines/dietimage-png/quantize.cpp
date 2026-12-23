// Part of Diet Image. Original implementation.
//
// Palette quantizer built from textbook techniques:
//  * colors live in a weighted, alpha-premultiplied RGBA space so that the
//    Euclidean distance approximates visible error (fully transparent pixels
//    all collapse to the origin);
//  * a weighted histogram whose precision adapts to the number of colors;
//  * variance-driven median cut (split the box with the largest squared
//    error along its widest axis at the SSE-minimising position);
//  * Lloyd / k-means refinement with triangle-inequality pruned nearest
//    neighbour search;
//  * serpentine Floyd-Steinberg error diffusion scaled by --dither, disabled
//    in perfectly flat areas and attenuated across strong edges.

#include "quantize.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <memory>
#include <queue>

namespace imin {

namespace {

// Weights on squared channel error (R, G, B, A). Coordinates are scaled by
// the square roots so that plain Euclidean distance is the weighted error.
const double kW[4] = {0.60, 1.00, 0.45, 1.00};
const double kColorWeightSum = 0.60 + 1.00 + 0.45;

struct Coeffs {
  float s[4];
  float pm[256][256];  // pm[a][c] = c * a / 255
  Coeffs() {
    for (int i = 0; i < 4; ++i) s[i] = (float)std::sqrt(kW[i]);
    for (int a = 0; a < 256; ++a)
      for (int c = 0; c < 256; ++c) pm[a][c] = (float)(c * a) / 255.0f;
  }
};

const Coeffs& coeffs() {
  static const Coeffs* c = new Coeffs();
  return *c;
}

inline uint32_t load8(const uint8_t* p) {
  uint32_t c;
  memcpy(&c, p, 4);
  return c;
}

inline void toVec(uint32_t c, float* v) {
  const Coeffs& k = coeffs();
  unsigned r = c & 255u, g = (c >> 8) & 255u, b = (c >> 16) & 255u, a = c >> 24;
  v[0] = k.s[0] * k.pm[a][r];
  v[1] = k.s[1] * k.pm[a][g];
  v[2] = k.s[2] * k.pm[a][b];
  v[3] = k.s[3] * (float)a;
}

inline float dist2(const float* a, const float* b) {
  float d0 = a[0] - b[0], d1 = a[1] - b[1], d2 = a[2] - b[2], d3 = a[3] - b[3];
  return d0 * d0 + d1 * d1 + d2 * d2 + d3 * d3;
}

// ---------------------------------------------------------------------------
// Nearest palette entry search with triangle-inequality pruning.
// ---------------------------------------------------------------------------

class NearestPalette {
 public:
  void build(const std::vector<std::array<float, 4>>& cols) {
    n_ = (int)cols.size();
    v_.assign(cols.begin(), cols.end());
    order_.assign((size_t)n_ * (size_t)n_, 0);
    dist_.assign((size_t)n_ * (size_t)n_, 0.0f);
    std::vector<std::pair<float, int>> tmp((size_t)n_);
    for (int i = 0; i < n_; ++i) {
      for (int j = 0; j < n_; ++j) tmp[(size_t)j] = {std::sqrt(dist2(v_[(size_t)i].data(), v_[(size_t)j].data())), j};
      std::sort(tmp.begin(), tmp.end());
      // Ensure i itself is first even with duplicates.
      for (int k = 0; k < n_; ++k) {
        if (tmp[(size_t)k].second == i) {
          std::swap(tmp[0], tmp[(size_t)k]);
          break;
        }
      }
      for (int k = 0; k < n_; ++k) {
        order_[(size_t)i * n_ + k] = (uint16_t)tmp[(size_t)k].second;
        dist_[(size_t)i * n_ + k] = tmp[(size_t)k].first;
      }
    }
  }

  int size() const { return n_; }
  const float* color(int i) const { return v_[(size_t)i].data(); }

  int nearest(const float* x, int guess, float* outD2) const {
    if (guess < 0 || guess >= n_) guess = 0;
    int best = guess;
    float bd = dist2(x, v_[(size_t)guess].data());
    float r0 = std::sqrt(bd);
    float rb = r0;
    const uint16_t* ord = &order_[(size_t)guess * n_];
    const float* dd = &dist_[(size_t)guess * n_];
    for (int k = 1; k < n_; ++k) {
      if (dd[k] >= r0 + rb) break;
      int j = ord[k];
      float d = dist2(x, v_[(size_t)j].data());
      if (d < bd) {
        bd = d;
        best = j;
        rb = std::sqrt(bd);
      }
    }
    if (outD2) *outD2 = bd;
    return best;
  }

 private:
  int n_ = 0;
  std::vector<std::array<float, 4>> v_;
  std::vector<uint16_t> order_;
  std::vector<float> dist_;
};

// ---------------------------------------------------------------------------
// Histogram with adaptive precision
// ---------------------------------------------------------------------------

struct Bin {
  uint32_t key = 0;
  uint32_t used = 0;
  double count = 0;
  double sum[4] = {0, 0, 0, 0};
  double sq = 0;  // sum of squared norms
};

class Histogram {
 public:
  explicit Histogram(size_t limit) : limit_(limit) {
    cap_ = 1;
    while (cap_ < limit * 2) cap_ <<= 1;
    bins_.assign(cap_, Bin());
    hashShift_ = 32;
    for (size_t c = cap_; c > 1; c >>= 1) --hashShift_;
  }

  void add(uint32_t c, double count) {
    float v[4];
    toVec(c, v);
    uint32_t key = makeKey(c);
    Bin& b = slot(key);
    b.count += count;
    for (int i = 0; i < 4; ++i) b.sum[i] += (double)v[i] * count;
    b.sq += ((double)v[0] * v[0] + (double)v[1] * v[1] + (double)v[2] * v[2] + (double)v[3] * v[3]) * count;
    if (size_ > limit_) reduce();
  }

  template <typename F>
  void forEach(F f) const {
    for (const Bin& b : bins_)
      if (b.used) f(b);
  }
  size_t size() const { return size_; }

 private:
  uint32_t makeKey(uint32_t c) const {
    unsigned r = (c & 255u) >> shift_, g = ((c >> 8) & 255u) >> shift_, b = ((c >> 16) & 255u) >> shift_;
    unsigned a = (c >> 24) >> ashift_;
    return r | (g << 8) | (b << 16) | (a << 24);
  }

  Bin& slot(uint32_t key) {
    size_t h = (size_t)((key * 0x9E3779B1u) >> hashShift_);
    for (;;) {
      Bin& b = bins_[h];
      if (!b.used) {
        b.used = 1;
        b.key = key;
        ++size_;
        return b;
      }
      if (b.key == key) return b;
      h = (h + 1) & (cap_ - 1);
    }
  }

  void reduce() {
    unsigned oldShift = shift_, oldA = ashift_;
    while (size_ > limit_ / 2 && shift_ < 7) {
      ++shift_;
      ashift_ = shift_ / 2;
      std::vector<Bin> old;
      old.swap(bins_);
      bins_.assign(cap_, Bin());
      size_ = 0;
      for (const Bin& b : old) {
        if (!b.used) continue;
        unsigned ds = shift_ - oldShift, da = ashift_ - oldA;
        unsigned r = (b.key & 255u) >> ds, g = ((b.key >> 8) & 255u) >> ds, bl = ((b.key >> 16) & 255u) >> ds;
        unsigned a = (b.key >> 24) >> da;
        Bin& nb = slot(r | (g << 8) | (bl << 16) | (a << 24));
        nb.count += b.count;
        for (int i = 0; i < 4; ++i) nb.sum[i] += b.sum[i];
        nb.sq += b.sq;
      }
      oldShift = shift_;
      oldA = ashift_;
    }
  }

  size_t limit_;
  size_t cap_;
  unsigned hashShift_;
  std::vector<Bin> bins_;
  size_t size_ = 0;
  unsigned shift_ = 0, ashift_ = 0;
};

struct Entry {
  float v[4];
  double w;
};

// ---------------------------------------------------------------------------
// Median cut (hierarchical, recorded so any palette size can be read off)
// ---------------------------------------------------------------------------

struct Box {
  uint32_t begin, end;
  double w;
  double sum[4];
  double sq[4];
  double sse;
  int born, died;
};

void boxStats(const std::vector<Entry>& e, Box& b) {
  b.w = 0;
  for (int d = 0; d < 4; ++d) b.sum[d] = b.sq[d] = 0;
  for (uint32_t i = b.begin; i < b.end; ++i) {
    b.w += e[i].w;
    for (int d = 0; d < 4; ++d) {
      b.sum[d] += e[i].w * e[i].v[d];
      b.sq[d] += e[i].w * e[i].v[d] * e[i].v[d];
    }
  }
  b.sse = 0;
  if (b.w > 0)
    for (int d = 0; d < 4; ++d) b.sse += b.sq[d] - b.sum[d] * b.sum[d] / b.w;
  if (b.sse < 0) b.sse = 0;
}

class MedianCut {
 public:
  MedianCut(std::vector<Entry>& entries, int maxLeaves) : e_(entries) {
    if (e_.empty()) return;
    Box root;
    root.begin = 0;
    root.end = (uint32_t)e_.size();
    root.born = 0;
    root.died = 1 << 30;
    boxStats(e_, root);
    boxes_.push_back(root);
    auto cmp = [&](int a, int b) { return boxes_[(size_t)a].sse < boxes_[(size_t)b].sse; };
    std::priority_queue<int, std::vector<int>, decltype(cmp)> heap(cmp);
    heap.push(0);
    int step = 0;
    while ((int)(step + 1) < maxLeaves && !heap.empty()) {
      int bi = heap.top();
      heap.pop();
      Box parent = boxes_[(size_t)bi];
      if (parent.end - parent.begin < 2 || parent.sse <= 0) continue;
      int axis = 0;
      double bestVar = -1;
      for (int d = 0; d < 4; ++d) {
        double var = parent.sq[d] - parent.sum[d] * parent.sum[d] / parent.w;
        if (var > bestVar) {
          bestVar = var;
          axis = d;
        }
      }
      std::sort(e_.begin() + parent.begin, e_.begin() + parent.end,
                [axis](const Entry& a, const Entry& b) { return a.v[axis] < b.v[axis]; });
      // Choose the split minimising the total SSE of both halves.
      size_t n = parent.end - parent.begin;
      std::vector<double> pw(n + 1, 0), ps(4 * (n + 1), 0), pq(4 * (n + 1), 0);
      for (size_t i = 0; i < n; ++i) {
        const Entry& en = e_[parent.begin + i];
        pw[i + 1] = pw[i] + en.w;
        for (int d = 0; d < 4; ++d) {
          ps[4 * (i + 1) + d] = ps[4 * i + d] + en.w * en.v[d];
          pq[4 * (i + 1) + d] = pq[4 * i + d] + en.w * en.v[d] * en.v[d];
        }
      }
      size_t bestSplit = n / 2;
      double bestCost = -1;
      for (size_t i = 1; i < n; ++i) {
        double wl = pw[i], wr = pw[n] - pw[i];
        if (wl <= 0 || wr <= 0) continue;
        double cost = 0;
        for (int d = 0; d < 4; ++d) {
          double sl = ps[4 * i + d], sr = ps[4 * n + d] - sl;
          double ql = pq[4 * i + d], qr = pq[4 * n + d] - ql;
          cost += (ql - sl * sl / wl) + (qr - sr * sr / wr);
        }
        if (bestCost < 0 || cost < bestCost) {
          bestCost = cost;
          bestSplit = i;
        }
      }
      ++step;
      boxes_[(size_t)bi].died = step;
      Box l, r;
      l.begin = parent.begin;
      l.end = parent.begin + (uint32_t)bestSplit;
      r.begin = l.end;
      r.end = parent.end;
      l.born = r.born = step;
      l.died = r.died = 1 << 30;
      boxStats(e_, l);
      boxStats(e_, r);
      boxes_.push_back(l);
      heap.push((int)boxes_.size() - 1);
      boxes_.push_back(r);
      heap.push((int)boxes_.size() - 1);
    }
    splits_ = step;
  }

  // Leaves when the palette has k entries (k >= 1).
  std::vector<const Box*> leaves(int k) const {
    std::vector<const Box*> out;
    int s = std::min(k - 1, splits_);
    for (const Box& b : boxes_)
      if (b.born <= s && s < b.died) out.push_back(&b);
    return out;
  }

 private:
  std::vector<Entry>& e_;
  std::vector<Box> boxes_;
  int splits_ = 0;
};

// ---------------------------------------------------------------------------
// K-means refinement
// ---------------------------------------------------------------------------

struct Clustering {
  std::vector<std::array<float, 4>> centroids;  // index 0 is the fixed transparent entry if hasTransparent
  double sse = 0;                               // inter-entry weighted squared error
};

Clustering refine(const std::vector<Entry>& e, const MedianCut& mc, int k, bool hasTransparent, int iterations) {
  Clustering cl;
  int fixed = hasTransparent ? 1 : 0;
  if (hasTransparent) cl.centroids.push_back({0, 0, 0, 0});
  std::vector<int> assign(e.size(), 0);
  if (!e.empty()) {
    auto leaves = mc.leaves(std::max(1, k - fixed));
    for (const Box* b : leaves) {
      int idx = (int)cl.centroids.size();
      std::array<float, 4> c;
      for (int d = 0; d < 4; ++d) c[(size_t)d] = (float)(b->sum[d] / b->w);
      cl.centroids.push_back(c);
      for (uint32_t i = b->begin; i < b->end; ++i) assign[i] = idx;
    }
  }
  int n = (int)cl.centroids.size();
  NearestPalette np;
  double prevSSE = -1;
  for (int it = 0; it <= iterations; ++it) {
    np.build(cl.centroids);
    std::vector<double> acc((size_t)n * 4, 0), wsum((size_t)n, 0);
    double sse = 0;
    double worst = -1;
    size_t worstIdx = 0;
    for (size_t i = 0; i < e.size(); ++i) {
      float d;
      int j = np.nearest(e[i].v, assign[i], &d);
      assign[i] = j;
      double wd = e[i].w * d;
      sse += wd;
      if (wd > worst) {
        worst = wd;
        worstIdx = i;
      }
      wsum[(size_t)j] += e[i].w;
      for (int c = 0; c < 4; ++c) acc[(size_t)j * 4 + c] += e[i].w * e[i].v[c];
    }
    cl.sse = sse;
    if (it == iterations) break;
    if (prevSSE >= 0 && prevSSE - sse <= prevSSE * 1e-4) break;
    prevSSE = sse;
    bool reseeded = false;
    for (int j = fixed; j < n; ++j) {
      if (wsum[(size_t)j] > 0) {
        for (int c = 0; c < 4; ++c) cl.centroids[(size_t)j][(size_t)c] = (float)(acc[(size_t)j * 4 + c] / wsum[(size_t)j]);
      } else if (!reseeded && !e.empty()) {
        for (int c = 0; c < 4; ++c) cl.centroids[(size_t)j][(size_t)c] = e[worstIdx].v[c];
        reseeded = true;
      }
    }
  }
  return cl;
}

// Straight RGBA8 palette from premultiplied weighted centroids.
std::vector<uint32_t> toStraight(const std::vector<std::array<float, 4>>& cents) {
  const Coeffs& k = coeffs();
  std::vector<uint32_t> out;
  out.reserve(cents.size());
  for (const auto& c : cents) {
    double af = c[3] / k.s[3];
    int a = (int)std::lround(af);
    a = std::max(0, std::min(255, a));
    if (a >= 254) a = 255;  // keep (almost) opaque clusters fully opaque
    if (a == 0) {
      out.push_back(0);
      continue;
    }
    unsigned ch[3];
    for (int i = 0; i < 3; ++i) {
      double pmv = c[(size_t)i] / k.s[i];  // premultiplied 0..255
      double v = af > 0 ? pmv * 255.0 / af : 0;
      long q = std::lround(v);
      ch[i] = (unsigned)std::max(0L, std::min(255L, q));
    }
    out.push_back(ch[0] | (ch[1] << 8) | (ch[2] << 16) | ((uint32_t)a << 24));
  }
  return out;
}

struct Settings {
  size_t histLimit;
  int itersSearch;
  int itersFinal;
};

Settings settingsFor(Effort e) {
  switch (e) {
    case Effort::Fast: return {1u << 14, 1, 3};
    case Effort::Normal: return {1u << 16, 2, 8};
    case Effort::Extra: return {1u << 17, 3, 12};
    case Effort::Max: return {1u << 18, 4, 20};
  }
  return {1u << 16, 2, 8};
}

int qualityInt(double mse) { return (int)std::floor(qualityFromMSE(mse) + 1e-9); }

// Collects up to `limit` unique colors; returns false if there are more.
bool uniqueColors(const Image& img, size_t limit, std::vector<uint32_t>* out) {
  size_t cap = 1024;
  while (cap < limit * 4) cap <<= 1;
  unsigned shift = 32;
  for (size_t c = cap; c > 1; c >>= 1) --shift;
  std::vector<uint32_t> keys(cap);
  std::vector<uint8_t> used(cap, 0);
  const uint8_t* p = img.px.data();
  size_t n = img.pixelCount();
  uint32_t prev = 0;
  bool havePrev = false;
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
        out->push_back(c);
        if (out->size() > limit) return false;
        break;
      }
      if (keys[h] == c) break;
      h = (h + 1) & (cap - 1);
    }
  }
  return true;
}

}  // namespace

double qualityFromMSE(double mse) {
  if (mse <= 1e-12) return 100.0;
  double psnr = 10.0 * std::log10(255.0 * 255.0 / mse);
  double q = (psnr - 20.0) * 4.0;
  return std::max(0.0, std::min(100.0, q));
}

QuantizeStats quantizeInPlace(Image& img, const QuantizeParams& params, std::vector<uint32_t>* paletteOut) {
  if (img.depth != 8) throw EngineError(kExitInternal, "internal error: quantizer expects 8-bit input");
  QuantizeStats st;
  const Clock::time_point t0 = Clock::now();
  (void)t0;  // used by IMIN_TRACE in development builds
  const size_t npx = img.pixelCount();
  uint8_t* px = img.px.data();
  const int maxColors = std::max(2, std::min(256, params.maxColors));

  if (params.cleanTransparent) {
    for (size_t i = 0; i < npx; ++i)
      if (px[4 * i + 3] == 0) memset(px + 4 * i, 0, 4);
  }

  // ---- Exact palette when the image already has few enough colors.
  {
    std::vector<uint32_t> uniq;
    if (uniqueColors(img, (size_t)maxColors, &uniq)) {
      st.exact = true;
      st.colors = (int)uniq.size();
      st.quality = 100.0;
      st.mse = 0.0;
      if (paletteOut) *paletteOut = uniq;
      return st;
    }
  }

  const Settings cfg = settingsFor(params.effort);
  const Coeffs& K = coeffs();

  // ---- Histogram (fully transparent pixels are counted separately).
  Histogram hist(cfg.histLimit);
  double transparentCount = 0;
  {
    size_t i = 0;
    while (i < npx) {
      uint32_t c = load8(px + 4 * i);
      size_t j = i + 1;
      while (j < npx && load8(px + 4 * j) == c) ++j;
      double run = (double)(j - i);
      if ((c >> 24) == 0) transparentCount += run;
      else hist.add(c, run);
      i = j;
    }
  }
  IMIN_TRACE("[trace]   q.hist %.3f\n", secondsSince(t0));
  const bool hasTransparent = transparentCount > 0;
  std::vector<Entry> entries;
  entries.reserve(hist.size());
  double intraSSE = 0;
  hist.forEach([&](const Bin& b) {
    Entry e;
    for (int d = 0; d < 4; ++d) e.v[d] = (float)(b.sum[d] / b.count);
    e.w = b.count;
    double norm2 = 0;
    for (int d = 0; d < 4; ++d) norm2 += b.sum[d] * b.sum[d];
    double intra = b.sq - norm2 / b.count;
    if (intra > 0) intraSSE += intra;
    entries.push_back(e);
  });

  const double denom = (double)npx * kColorWeightSum;
  const int fixed = hasTransparent ? 1 : 0;
  MedianCut mc(entries, maxColors - fixed);

  IMIN_TRACE("[trace]   q.mediancut %.3f\n", secondsSince(t0));
  auto evalK = [&](int k, int iters) {
    Clustering cl = refine(entries, mc, k, hasTransparent, iters);
    double mse = (cl.sse + intraSSE) / denom;
    return std::make_pair(cl, mse);
  };

  // ---- Palette size search.
  auto full = evalK(maxColors, cfg.itersSearch);
  if (qualityInt(full.second) < params.qualityMin) {
    full = evalK(maxColors, cfg.itersFinal);
    if (qualityInt(full.second) < params.qualityMin)
      throw EngineError(kExitQuality, "quality too low: best achievable quality " +
                                          std::to_string(qualityInt(full.second)) + " is below minimum " +
                                          std::to_string(params.qualityMin));
  }
  int chosenK = maxColors;
  if (qualityInt(full.second) >= params.qualityMax) {
    int lo = 2, hi = maxColors;
    while (lo < hi) {
      int mid = (lo + hi) / 2;
      auto r = evalK(mid, cfg.itersSearch);
      if (qualityInt(r.second) >= params.qualityMax) hi = mid;
      else lo = mid + 1;
    }
    chosenK = hi;
  }
  IMIN_TRACE("[trace]   q.search %.3f\n", secondsSince(t0));
  Clustering finalCl = evalK(chosenK, cfg.itersFinal).first;

  // ---- Final palette in straight RGBA8, and its exact vectors.
  std::vector<uint32_t> pal = toStraight(finalCl.centroids);
  std::vector<std::array<float, 4>> palVec(pal.size());
  for (size_t i = 0; i < pal.size(); ++i) toVec(pal[i], palVec[i].data());
  NearestPalette np;
  np.build(palVec);
  int transparentIdx = -1;
  for (size_t i = 0; i < pal.size(); ++i)
    if ((pal[i] >> 24) == 0) {
      transparentIdx = (int)i;
      break;
    }

  IMIN_TRACE("[trace]   q.final %.3f\n", secondsSince(t0));
  const uint32_t W = img.width, H = img.height;

  // ---- Undithered error (reported MSE / quality), computed in parallel.
  unsigned threads = std::max(1u, params.threads);
  size_t stripes = std::min<size_t>(H, (size_t)threads * 4);
  std::vector<double> stripeErr(stripes, 0.0);
  const bool dither = params.dither > 0.0;
  parallelFor(stripes, threads, [&](size_t s) {
    size_t y0 = H * s / stripes, y1 = H * (s + 1) / stripes;
    // Small direct-mapped cache of recent exact colors.
    const size_t kCache = 4096;
    std::vector<uint32_t> ckey(kCache, 0);
    std::vector<int16_t> cidx(kCache, -1);
    std::vector<float> cd(kCache, 0.f);
    double err = 0;
    int guess = 0;
    for (size_t y = y0; y < y1; ++y) {
      uint8_t* row = px + (size_t)y * W * 4;
      for (uint32_t x = 0; x < W; ++x) {
        uint32_t c = load8(row + 4 * x);
        int idx;
        float d;
        if ((c >> 24) == 0 && transparentIdx >= 0) {
          idx = transparentIdx;
          d = 0;
        } else {
          size_t h = (c * 0x9E3779B1u) >> 20;
          if (cidx[h] >= 0 && ckey[h] == c) {
            idx = cidx[h];
            d = cd[h];
          } else {
            float v[4];
            toVec(c, v);
            idx = np.nearest(v, guess, &d);
            ckey[h] = c;
            cidx[h] = (int16_t)idx;
            cd[h] = d;
          }
        }
        guess = idx;
        err += d;
        if (!dither) memcpy(row + 4 * x, &pal[(size_t)idx], 4);
      }
    }
    stripeErr[s] = err;
  });
  double totalErr = 0;
  for (double e : stripeErr) totalErr += e;
  st.mse = totalErr / denom;
  st.quality = qualityInt(st.mse);
  if ((int)st.quality < params.qualityMin)
    throw EngineError(kExitQuality, "quality too low: achieved quality " + std::to_string((int)st.quality) +
                                        " is below minimum " + std::to_string(params.qualityMin));

  IMIN_TRACE("[trace]   q.msepass %.3f\n", secondsSince(t0));
  if (dither) {
    // ---- Per-pixel dither mask: 0 = none (flat/transparent), 1 = half (edge), 2 = full.
    std::vector<uint8_t> mask(npx);
    parallelFor(stripes, threads, [&](size_t s) {
      size_t y0 = H * s / stripes, y1 = H * (s + 1) / stripes;
      for (size_t y = y0; y < y1; ++y) {
        const uint8_t* row = px + (size_t)y * W * 4;
        for (uint32_t x = 0; x < W; ++x) {
          const uint8_t* p = row + 4 * x;
          uint32_t c = load8(p);
          if ((c >> 24) == 0) {
            mask[y * W + x] = 0;
            continue;
          }
          const uint8_t* nb[4] = {x > 0 ? p - 4 : nullptr, x + 1 < W ? p + 4 : nullptr,
                                  y > 0 ? p - (size_t)W * 4 : nullptr, y + 1 < H ? p + (size_t)W * 4 : nullptr};
          bool flat = true;
          int maxDiff = 0;
          for (const uint8_t* q : nb) {
            if (!q) continue;
            if (load8(q) != c) flat = false;
            for (int k = 0; k < 4; ++k) maxDiff = std::max(maxDiff, std::abs((int)q[k] - (int)p[k]));
          }
          mask[y * W + x] = flat ? 0 : (maxDiff > 64 ? 1 : 2);
        }
      }
    });

    // ---- Serpentine Floyd-Steinberg in the weighted premultiplied space.
    const float strength = (float)std::min(1.0, params.dither);
    const float maxErr[4] = {32.f * K.s[0], 32.f * K.s[1], 32.f * K.s[2], 32.f * K.s[3]};
    std::vector<float> errA((size_t)(W + 2) * 4, 0.f), errB((size_t)(W + 2) * 4, 0.f);
    float* cur = errA.data();
    float* nxt = errB.data();
    int guess = 0;
    for (uint32_t y = 0; y < H; ++y) {
      std::fill(nxt, nxt + (size_t)(W + 2) * 4, 0.f);
      const bool ltr = (y % 2) == 0;
      uint8_t* row = px + (size_t)y * W * 4;
      for (uint32_t k = 0; k < W; ++k) {
        uint32_t x = ltr ? k : W - 1 - k;
        uint32_t c = load8(row + 4 * x);
        uint8_t m = mask[(size_t)y * W + x];
        int idx;
        if (m == 0) {
          if ((c >> 24) == 0 && transparentIdx >= 0) {
            idx = transparentIdx;
          } else {
            float v[4];
            toVec(c, v);
            idx = np.nearest(v, guess, nullptr);
          }
        } else {
          float t[4];
          toVec(c, t);
          float* e = cur + (size_t)(x + 1) * 4;
          for (int d = 0; d < 4; ++d) t[d] += e[d];
          const float amax = K.s[3] * 255.f;
          if ((c >> 24) == 255) t[3] = amax;
          t[3] = std::max(0.f, std::min(amax, t[3]));
          float aval = t[3] / K.s[3];
          for (int d = 0; d < 3; ++d) t[d] = std::max(0.f, std::min(K.s[d] * aval, t[d]));
          idx = np.nearest(t, guess, nullptr);
          const float* pv = np.color(idx);
          float scale = strength * (m == 1 ? 0.5f : 1.0f);
          float q[4];
          for (int d = 0; d < 4; ++d) {
            float ed = (t[d] - pv[d]) * scale;
            q[d] = std::max(-maxErr[d], std::min(maxErr[d], ed));
          }
          int dir = ltr ? 1 : -1;
          size_t xr = (size_t)((int)x + 1 + dir), xl = (size_t)((int)x + 1 - dir), xc = (size_t)x + 1;
          for (int d = 0; d < 4; ++d) {
            cur[xr * 4 + (size_t)d] += q[d] * (7.f / 16.f);
            nxt[xl * 4 + (size_t)d] += q[d] * (3.f / 16.f);
            nxt[xc * 4 + (size_t)d] += q[d] * (5.f / 16.f);
            nxt[xr * 4 + (size_t)d] += q[d] * (1.f / 16.f);
          }
        }
        guess = idx;
        memcpy(row + 4 * x, &pal[(size_t)idx], 4);
      }
      std::swap(cur, nxt);
    }
  }

  IMIN_TRACE("[trace]   q.remap %.3f\n", secondsSince(t0));
  // Count distinct output colors (palette entries may coincide after rounding).
  std::vector<uint32_t> distinct = pal;
  std::sort(distinct.begin(), distinct.end());
  distinct.erase(std::unique(distinct.begin(), distinct.end()), distinct.end());
  st.colors = (int)distinct.size();
  if (paletteOut) *paletteOut = distinct;
  st.exact = false;
  return st;
}

}  // namespace imin
