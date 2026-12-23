// Part of Diet Image. Original implementation.

#include "filters.h"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>

#include <zlib.h>

#include "common.h"

namespace imin {

const char* filterName(FilterStrategy s) {
  switch (s) {
    case FilterStrategy::None: return "none";
    case FilterStrategy::Sub: return "sub";
    case FilterStrategy::Up: return "up";
    case FilterStrategy::Average: return "average";
    case FilterStrategy::Paeth: return "paeth";
    case FilterStrategy::MinSum: return "minsum";
    case FilterStrategy::Entropy: return "entropy";
    case FilterStrategy::Bigrams: return "bigrams";
    case FilterStrategy::Brute: return "brute";
  }
  return "none";
}

static inline uint8_t paethPredict(int a, int b, int c) {
  int p = a + b - c;
  int pa = std::abs(p - a), pb = std::abs(p - b), pc = std::abs(p - c);
  if (pa <= pb && pa <= pc) return (uint8_t)a;
  if (pb <= pc) return (uint8_t)b;
  return (uint8_t)c;
}

void filterRow(int type, const uint8_t* cur, const uint8_t* prev, size_t stride, unsigned bpp, uint8_t* out) {
  size_t i;
  switch (type) {
    case 0:
      memcpy(out, cur, stride);
      break;
    case 1:
      for (i = 0; i < bpp && i < stride; ++i) out[i] = cur[i];
      for (; i < stride; ++i) out[i] = (uint8_t)(cur[i] - cur[i - bpp]);
      break;
    case 2:
      if (!prev) {
        memcpy(out, cur, stride);
      } else {
        for (i = 0; i < stride; ++i) out[i] = (uint8_t)(cur[i] - prev[i]);
      }
      break;
    case 3:
      if (!prev) {
        for (i = 0; i < bpp && i < stride; ++i) out[i] = cur[i];
        for (; i < stride; ++i) out[i] = (uint8_t)(cur[i] - (cur[i - bpp] >> 1));
      } else {
        for (i = 0; i < bpp && i < stride; ++i) out[i] = (uint8_t)(cur[i] - (prev[i] >> 1));
        for (; i < stride; ++i) out[i] = (uint8_t)(cur[i] - ((cur[i - bpp] + prev[i]) >> 1));
      }
      break;
    case 4:
      if (!prev) {
        // Paeth with a zero row above reduces to Sub.
        for (i = 0; i < bpp && i < stride; ++i) out[i] = cur[i];
        for (; i < stride; ++i) out[i] = (uint8_t)(cur[i] - cur[i - bpp]);
      } else {
        for (i = 0; i < bpp && i < stride; ++i) out[i] = (uint8_t)(cur[i] - prev[i]);
        for (; i < stride; ++i)
          out[i] = (uint8_t)(cur[i] - paethPredict(cur[i - bpp], prev[i], prev[i - bpp]));
      }
      break;
    default:
      memcpy(out, cur, stride);
      break;
  }
}

namespace {

inline uint64_t absSum(const uint8_t* p, size_t n) {
  uint64_t s = 0;
  for (size_t i = 0; i < n; ++i) {
    unsigned v = p[i];
    s += v < 128 ? v : 256 - v;
  }
  return s;
}

}  // namespace

RowFilterer::RowFilterer(const PixelRep& rep, FilterStrategy strategy) : rep_(rep), strategy_(strategy) {
  if (strategy_ == FilterStrategy::MinSum || strategy_ == FilterStrategy::Entropy ||
      strategy_ == FilterStrategy::Bigrams) {
    for (auto& t : trial_) t.resize(rep.stride);
  }
  if (strategy_ == FilterStrategy::Bigrams) stamp_.assign(65536, 0);
}

void RowFilterer::next(size_t y, uint8_t* out) {
  const size_t stride = rep_.stride;
  const unsigned bpp = rep_.filterBpp;
  const uint8_t* cur = rep_.rows + y * stride;
  const uint8_t* prev = y > 0 ? cur - stride : nullptr;
  int fixed = -1;
  switch (strategy_) {
    case FilterStrategy::None: fixed = 0; break;
    case FilterStrategy::Sub: fixed = 1; break;
    case FilterStrategy::Up: fixed = 2; break;
    case FilterStrategy::Average: fixed = 3; break;
    case FilterStrategy::Paeth: fixed = 4; break;
    default: break;
  }
  if (fixed >= 0) {
    out[0] = (uint8_t)fixed;
    filterRow(fixed, cur, prev, stride, bpp, out + 1);
    return;
  }
  for (int t = 0; t < 5; ++t) filterRow(t, cur, prev, stride, bpp, trial_[t].data());
  int best = 0;
  if (strategy_ == FilterStrategy::MinSum) {
    uint64_t bestScore = 0;
    for (int t = 0; t < 5; ++t) {
      uint64_t s = absSum(trial_[t].data(), stride);
      if (t == 0 || s < bestScore) {
        bestScore = s;
        best = t;
      }
    }
  } else if (strategy_ == FilterStrategy::Entropy) {
    double bestScore = 0;
    for (int t = 0; t < 5; ++t) {
      uint32_t hist[256] = {0};
      const uint8_t* p = trial_[t].data();
      for (size_t i = 0; i < stride; ++i) hist[p[i]]++;
      double s = 0;
      for (int k = 0; k < 256; ++k) {
        if (hist[k]) {
          double c = (double)hist[k];
          s -= c * std::log2(c);
        }
      }
      // s + n*log2(n) is the entropy in bits; n is constant across trials.
      if (t == 0 || s < bestScore) {
        bestScore = s;
        best = t;
      }
    }
  } else if (strategy_ == FilterStrategy::Bigrams) {
    size_t bestScore = 0;
    for (int t = 0; t < 5; ++t) {
      const uint8_t* p = trial_[t].data();
      if (++stampGen_ == 0) {
        std::fill(stamp_.begin(), stamp_.end(), 0u);
        stampGen_ = 1;
      }
      size_t distinct = 0;
      for (size_t i = 0; i + 1 < stride; ++i) {
        unsigned key = ((unsigned)p[i] << 8) | p[i + 1];
        if (stamp_[key] != stampGen_) {
          stamp_[key] = stampGen_;
          ++distinct;
        }
      }
      if (t == 0 || distinct < bestScore) {
        bestScore = distinct;
        best = t;
      }
    }
  }
  out[0] = (uint8_t)best;
  memcpy(out + 1, trial_[best].data(), stride);
}

namespace {

// Brute-force filtering of rows [y0, y1) into out (rows of stride+1 bytes).
// The trial stream is primed with the preceding rows filtered by MinSum.
void bruteFilterRange(const PixelRep& rep, int level, size_t y0, size_t y1, uint8_t* out) {
  const size_t stride = rep.stride;
  const size_t rowLen = stride + 1;
  z_stream base;
  memset(&base, 0, sizeof(base));
  if (deflateInit2(&base, level, Z_DEFLATED, 15, 8, Z_DEFAULT_STRATEGY) != Z_OK)
    throw EngineError(kExitInternal, "zlib init failed");
  // Bounded match search: trial compressions must never be pathologically slow.
  deflateTune(&base, 8, 16, 128, 64);
  if (y0 > 0) {
    size_t need = (32768 + rowLen - 1) / rowLen;
    size_t d0 = y0 > need ? y0 - need : 0;
    std::vector<uint8_t> dict((y0 - d0) * rowLen);
    RowFilterer mf(rep, FilterStrategy::MinSum);
    for (size_t y = d0; y < y0; ++y) mf.next(y, dict.data() + (y - d0) * rowLen);
    size_t dlen = std::min<size_t>(dict.size(), 32768);
    deflateSetDictionary(&base, dict.data() + dict.size() - dlen, (uInt)dlen);
  }
  std::vector<uint8_t> trial[5];
  for (auto& t : trial) t.resize(rowLen);
  std::vector<uint8_t> scratch(rowLen * 2 + 4096);
  for (size_t y = y0; y < y1; ++y) {
    const uint8_t* cur = rep.rows + y * stride;
    const uint8_t* prev = y > 0 ? cur - stride : nullptr;
    int best = 0;
    size_t bestBytes = 0;
    uint64_t bestSum = 0;
    for (int t = 0; t < 5; ++t) {
      trial[t][0] = (uint8_t)t;
      filterRow(t, cur, prev, stride, rep.filterBpp, trial[t].data() + 1);
      z_stream tmp;
      if (deflateCopy(&tmp, &base) != Z_OK) {
        deflateEnd(&base);
        throw EngineError(kExitInternal, "zlib copy failed");
      }
      tmp.next_in = trial[t].data();
      tmp.avail_in = (uInt)rowLen;
      size_t produced = 0;
      do {
        tmp.next_out = scratch.data();
        tmp.avail_out = (uInt)scratch.size();
        deflate(&tmp, Z_SYNC_FLUSH);
        produced += scratch.size() - tmp.avail_out;
      } while (tmp.avail_out == 0);
      deflateEnd(&tmp);
      uint64_t sum = absSum(trial[t].data() + 1, stride);
      if (t == 0 || produced < bestBytes || (produced == bestBytes && sum < bestSum)) {
        best = t;
        bestBytes = produced;
        bestSum = sum;
      }
    }
    uint8_t* dst = out + (y - y0) * rowLen;
    memcpy(dst, trial[best].data(), rowLen);
    base.next_in = dst;
    base.avail_in = (uInt)rowLen;
    do {
      base.next_out = scratch.data();
      base.avail_out = (uInt)scratch.size();
      deflate(&base, Z_NO_FLUSH);
    } while (base.avail_in > 0 || base.avail_out == 0);
  }
  deflateEnd(&base);
}

std::vector<uint8_t> bruteFilter(const PixelRep& rep, int level, unsigned threads) {
  const size_t rowLen = rep.stride + 1;
  std::vector<uint8_t> out(rowLen * rep.height);
  // Independent ~2 MiB row ranges so that the work can run in parallel; the
  // layout depends only on the image, not on the number of threads.
  size_t rowsPerChunk = std::max<size_t>(1, ((size_t)2 << 20) / rowLen);
  size_t chunks = (rep.height + rowsPerChunk - 1) / rowsPerChunk;
  parallelFor(chunks, threads, [&](size_t i) {
    size_t y0 = i * rowsPerChunk, y1 = std::min<size_t>(rep.height, y0 + rowsPerChunk);
    bruteFilterRange(rep, level, y0, y1, out.data() + y0 * rowLen);
  });
  return out;
}

}  // namespace

std::vector<uint8_t> filterImage(const PixelRep& rep, FilterStrategy strategy, int bruteLevel, unsigned threads) {
  if (strategy == FilterStrategy::Brute) return bruteFilter(rep, bruteLevel, std::max(1u, threads));
  const size_t rowLen = rep.stride + 1;
  std::vector<uint8_t> out(rowLen * rep.height);
  RowFilterer f(rep, strategy);
  for (size_t y = 0; y < rep.height; ++y) f.next(y, out.data() + y * rowLen);
  return out;
}

}  // namespace imin
