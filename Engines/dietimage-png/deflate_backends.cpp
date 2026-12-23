// Part of Diet Image. Original implementation.
//
// Uses the vendored zopfli library (Apache-2.0) through its public
// ZopfliDeflatePart() entry point, and the system zlib.

#include "deflate_backends.h"

#include <algorithm>
#include <cstdlib>
#include <cstring>

#include <zlib.h>

#include "common.h"
#include "deflate.h"  // zopfli
#include "zopfli.h"

namespace imin {

std::string DeflateSpec::name() const {
  if (kind == Zopfli) return "zopfli-i" + std::to_string(iterations);
  const char* strat = "default";
  if (strategy == Z_FILTERED) strat = "filtered";
  else if (strategy == Z_RLE) strat = "rle";
  else if (strategy == Z_HUFFMAN_ONLY) strat = "huffman";
  std::string n = "zlib" + std::to_string(level) + "-" + strat;
  if (chain > 0) n += "-c" + std::to_string(chain);
  return n;
}

namespace {

// Rows are compressed in independent chunks of about this many bytes when the
// image is large enough; the layout depends only on the data size, so output
// is identical on every machine regardless of the number of cores.
const size_t kChunkBytes = (size_t)2 << 20;

struct ChunkOut {
  std::vector<uint8_t> bytes;
  size_t size = 0;
  uLong adler = 1;
  size_t inputLen = 0;
};

class ChunkCompressor {
 public:
  ChunkCompressor(const ZlibRequest& req, bool wrapped, std::atomic<size_t>* produced, std::atomic<bool>* abortFlag)
      : req_(req), wrapped_(wrapped), produced_(produced), abortFlag_(abortFlag) {
    memset(&zs_, 0, sizeof(zs_));
    if (deflateInit2(&zs_, req.spec.level, Z_DEFLATED, wrapped ? 15 : -15, req.spec.memLevel, req.spec.strategy) !=
        Z_OK)
      throw EngineError(kExitInternal, "zlib initialisation failed");
    inited_ = true;
    if (req.spec.chain > 0) deflateTune(&zs_, 8, 16, 128, req.spec.chain);
  }
  ~ChunkCompressor() {
    if (inited_) deflateEnd(&zs_);
  }

  // Compresses rows [y0, y1). Returns false if aborted.
  bool run(size_t y0, size_t y1, bool last, ChunkOut* out) {
    RowProducer produce = req_.makeProducer();
    const size_t rowLen = req_.rowLen;
    if (!wrapped_ && y0 > 0) {
      // Prime the window with the preceding (filtered) 32 KiB.
      size_t need = (32768 + rowLen - 1) / rowLen;
      size_t d0 = y0 > need ? y0 - need : 0;
      std::vector<uint8_t> dict((y0 - d0) * rowLen);
      for (size_t y = d0; y < y0; ++y) produce(y, dict.data() + (y - d0) * rowLen);
      size_t dlen = dict.size() > 32768 ? 32768 : dict.size();
      deflateSetDictionary(&zs_, dict.data() + dict.size() - dlen, (uInt)dlen);
    }
    size_t expected = (y1 - y0) * rowLen;
    size_t initial = req_.countOnly ? ((size_t)128 << 10) : std::min(expected / 4 + 1024, (size_t)8 << 20);
    out_.resize(initial);
    zs_.next_out = out_.data();
    zs_.avail_out = (uInt)out_.size();
    size_t perBatch = rowLen >= (256u << 10) ? 1 : (256u << 10) / rowLen;
    std::vector<uint8_t> buf(rowLen * perBatch);
    uLong adler = adler32(0L, Z_NULL, 0);
    size_t y = y0;
    while (y < y1) {
      size_t k = 0;
      while (k < perBatch && y < y1) {
        produce(y, buf.data() + k * rowLen);
        ++k;
        ++y;
      }
      size_t len = k * rowLen;
      if (!wrapped_) adler = adler32(adler, buf.data(), (uInt)len);
      int flush = Z_NO_FLUSH;
      if (y == y1) flush = last ? Z_FINISH : Z_SYNC_FLUSH;
      if (!feed(buf.data(), len, flush)) return false;
    }
    out->size = (size_t)zs_.total_out;
    out->adler = adler;
    out->inputLen = expected;
    if (!req_.countOnly) {
      out_.resize(out->size);
      out_.shrink_to_fit();
      out->bytes = std::move(out_);
    }
    return true;
  }

 private:
  bool feed(const uint8_t* data, size_t len, int flush) {
    zs_.next_in = const_cast<Bytef*>(data);
    zs_.avail_in = (uInt)len;
    for (;;) {
      if (zs_.avail_out == 0) grow();
      int ret = deflate(&zs_, flush);
      if (ret == Z_STREAM_ERROR) throw EngineError(kExitInternal, "zlib deflate failed");
      size_t total = (size_t)zs_.total_out;
      if (produced_) {
        size_t now = produced_->fetch_add(total - reported_) + (total - reported_);
        reported_ = total;
        if (req_.abortAbove && now + req_.overhead > req_.abortAbove->load(std::memory_order_relaxed)) {
          if (abortFlag_) abortFlag_->store(true);
          return false;
        }
        if (abortFlag_ && abortFlag_->load(std::memory_order_relaxed)) return false;
      }
      if (req_.hasDeadline && std::chrono::steady_clock::now() > req_.deadline) {
        timedOut = true;
        if (abortFlag_) abortFlag_->store(true);
        return false;
      }
      if (flush == Z_FINISH) {
        if (ret == Z_STREAM_END) return true;
        continue;
      }
      if (zs_.avail_in == 0 && zs_.avail_out > 0) return true;
    }
  }

  void grow() {
    if (req_.countOnly) {  // discard: reuse the scratch buffer
      zs_.next_out = out_.data();
      zs_.avail_out = (uInt)out_.size();
      return;
    }
    size_t used = out_.size();
    out_.resize(used + used / 2 + 1024);
    zs_.next_out = out_.data() + used;
    zs_.avail_out = (uInt)(out_.size() - used);
  }

 public:
  bool timedOut = false;

 private:
  const ZlibRequest& req_;
  bool wrapped_;
  std::atomic<size_t>* produced_;
  std::atomic<bool>* abortFlag_;
  z_stream zs_;
  bool inited_ = false;
  std::vector<uint8_t> out_;
  size_t reported_ = 0;
};

uint8_t zlibFlagByte(int level) {
  if (level >= 7) return 0xDA;
  if (level == 6) return 0x9C;
  if (level >= 2) return 0x5E;
  return 0x01;
}

}  // namespace

ZlibResult zlibCompress(const ZlibRequest& req) {
  ZlibResult res;
  const size_t total = req.rowLen * req.rows;
  size_t rowsPerChunk = std::max<size_t>(1, kChunkBytes / std::max<size_t>(1, req.rowLen));
  size_t chunks = (req.rows + rowsPerChunk - 1) / rowsPerChunk;
  std::atomic<size_t> produced{0};
  std::atomic<bool> abortFlag{false};
  if (total <= 2 * kChunkBytes || chunks <= 1) {
    ChunkCompressor c(req, true, &produced, &abortFlag);
    ChunkOut out;
    if (!c.run(0, req.rows, true, &out)) {
      res.aborted = true;
      res.timedOut = c.timedOut;
      return res;
    }
    res.size = out.size;
    res.data = std::move(out.bytes);
    return res;
  }
  std::vector<ChunkOut> outs(chunks);
  std::atomic<bool> timedOut{false};
  parallelFor(chunks, std::max(1u, req.threads), [&](size_t i) {
    if (abortFlag.load()) return;
    size_t y0 = i * rowsPerChunk, y1 = std::min(req.rows, y0 + rowsPerChunk);
    ChunkCompressor c(req, false, &produced, &abortFlag);
    if (!c.run(y0, y1, i + 1 == chunks, &outs[i])) {
      abortFlag.store(true);
      if (c.timedOut) timedOut.store(true);
    }
  });
  if (abortFlag.load()) {
    res.aborted = true;
    res.timedOut = timedOut.load();
    return res;
  }
  uLong adler = outs[0].adler;
  size_t size = 2 + 4 + outs[0].size;
  for (size_t i = 1; i < chunks; ++i) {
    adler = adler32_combine(adler, outs[i].adler, (z_off_t)outs[i].inputLen);
    size += outs[i].size;
  }
  res.size = size;
  if (req.countOnly) return res;
  res.data.reserve(size);
  res.data.push_back(0x78);
  res.data.push_back(zlibFlagByte(req.spec.level));
  for (auto& o : outs) {
    res.data.insert(res.data.end(), o.bytes.begin(), o.bytes.end());
    std::vector<uint8_t>().swap(o.bytes);
  }
  res.data.push_back((uint8_t)(adler >> 24));
  res.data.push_back((uint8_t)(adler >> 16));
  res.data.push_back((uint8_t)(adler >> 8));
  res.data.push_back((uint8_t)adler);
  return res;
}

size_t zopfliBlockCount(size_t size) { return size == 0 ? 1 : (size + kZopfliBlock - 1) / kZopfliBlock; }

ZopfliPiece zopfliCompressBlock(const uint8_t* data, size_t size, size_t blockIndex, int iterations) {
  size_t blocks = zopfliBlockCount(size);
  ZopfliOptions opt;
  ZopfliInitOptions(&opt);
  opt.numiterations = iterations < 1 ? 1 : iterations;
  size_t start = blockIndex * kZopfliBlock;
  size_t end = start + kZopfliBlock > size ? size : start + kZopfliBlock;
  unsigned char bp = 0;
  unsigned char* out = nullptr;
  size_t outsize = 0;
  ZopfliDeflatePart(&opt, 2, blockIndex + 1 == blocks ? 1 : 0, data, start, end, &bp, &out, &outsize);
  if (!out && outsize) throw std::bad_alloc();
  ZopfliPiece piece;
  try {
    piece.bytes.assign(out, out + outsize);
  } catch (...) {
    free(out);
    throw;
  }
  piece.bits = outsize * 8 - (bp ? (size_t)(8 - bp) : 0);
  free(out);
  return piece;
}

std::vector<uint8_t> zopfliAssemble(const uint8_t* data, size_t size, const std::vector<ZopfliPiece>& parts) {
  std::vector<uint8_t> z;
  size_t total = 2 + 4;
  for (const auto& p : parts) total += p.bytes.size();
  z.reserve(total);
  z.push_back(0x78);
  z.push_back(0xDA);
  // Bit-level concatenation of the independent deflate pieces (LSB first).
  unsigned bitPos = 0;  // bits used in z.back() when non-zero
  for (const auto& p : parts) {
    size_t fullBytes = p.bits / 8;
    unsigned tail = (unsigned)(p.bits % 8);
    if (bitPos == 0) {
      z.insert(z.end(), p.bytes.begin(), p.bytes.begin() + (long)fullBytes);
      if (tail) {
        z.push_back((uint8_t)(p.bytes[fullBytes] & ((1u << tail) - 1u)));
        bitPos = tail;
      }
    } else {
      for (size_t k = 0; k < fullBytes; ++k) {
        uint8_t v = p.bytes[k];
        z.back() |= (uint8_t)(v << bitPos);
        z.push_back((uint8_t)(v >> (8 - bitPos)));
      }
      if (tail) {
        uint8_t v = (uint8_t)(p.bytes[fullBytes] & ((1u << tail) - 1u));
        z.back() |= (uint8_t)(v << bitPos);
        unsigned newPos = bitPos + tail;
        if (newPos > 8) {
          z.push_back((uint8_t)(v >> (8 - bitPos)));
          newPos -= 8;
        } else if (newPos == 8) {
          newPos = 0;  // byte exactly filled
        }
        bitPos = newPos;
      }
    }
  }
  uLong ad = adler32(0L, Z_NULL, 0);
  const uint8_t* p = data;
  size_t remaining = size;
  while (remaining > 0) {
    uInt piece = remaining > 0x40000000u ? 0x40000000u : (uInt)remaining;
    ad = adler32(ad, p, piece);
    p += piece;
    remaining -= piece;
  }
  z.push_back((uint8_t)(ad >> 24));
  z.push_back((uint8_t)(ad >> 16));
  z.push_back((uint8_t)(ad >> 8));
  z.push_back((uint8_t)ad);
  return z;
}

double zopfliProbeSecondsPerByte(const uint8_t* data, size_t size, unsigned slices, unsigned threads) {
  if (size == 0 || slices == 0) return 0.0;
  const size_t len = std::min<size_t>(size, 64 * 1024);
  std::vector<double> rates(slices, 0.0);
  parallelFor(slices, threads, [&](size_t i) {
    size_t span = size - len;
    size_t start = slices > 1 ? span * i / (slices - 1) : span / 2;
    ZopfliOptions opt;
    ZopfliInitOptions(&opt);
    opt.numiterations = 1;
    unsigned char bp = 0;
    unsigned char* out = nullptr;
    size_t outsize = 0;
    auto t0 = std::chrono::steady_clock::now();
    ZopfliDeflatePart(&opt, 2, 1, data, start, start + len, &bp, &out, &outsize);
    double dt = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
    free(out);
    rates[i] = dt / (double)len;
  });
  double sum = 0;
  for (double r : rates) sum += r;
  return sum / (double)slices;
}

std::vector<uint8_t> zopfliCompressBuffer(const uint8_t* data, size_t size, int iterations, unsigned threads) {
  size_t blocks = zopfliBlockCount(size);
  std::vector<ZopfliPiece> parts(blocks);
  parallelFor(blocks, threads, [&](size_t i) { parts[i] = zopfliCompressBlock(data, size, i, iterations); });
  return zopfliAssemble(data, size, parts);
}

}  // namespace imin
