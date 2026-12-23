// Part of Diet Image. Original implementation.

#include "encoder_search.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <limits>
#include <map>
#include <memory>
#include <mutex>

#include <zlib.h>

namespace imin {

namespace {

const size_t kNone = std::numeric_limits<size_t>::max();

struct Pair {
  size_t rep;
  FilterStrategy filter;
  bool operator==(const Pair& o) const { return rep == o.rep && filter == o.filter; }
};

std::vector<FilterStrategy> filterSet(Effort e, const PixelRep& rep, bool large) {
  const bool lowDepth = rep.colorType == 3 || rep.bitDepth < 8;
  using F = FilterStrategy;
  switch (e) {
    case Effort::Fast:
      if (lowDepth) return {F::None, F::MinSum};
      return {F::MinSum, F::None};
    case Effort::Normal:
    case Effort::Extra:
      if (large) {
        if (lowDepth) return {F::None, F::MinSum, F::Sub, F::Bigrams};
        return {F::MinSum, F::None, F::Entropy, F::Bigrams, F::Paeth, F::Up};
      }
      return {F::MinSum, F::None, F::Entropy, F::Bigrams, F::Paeth, F::Sub, F::Up, F::Average};
    case Effort::Max:
      return {F::MinSum, F::None, F::Entropy, F::Bigrams, F::Brute, F::Paeth, F::Sub, F::Up, F::Average};
  }
  return {F::MinSum};
}

// Concurrent single-stream trials for small images, bounded by memory.
unsigned trialThreads(unsigned hw, size_t rawSize, bool materialize) {
  const size_t kBudget = (size_t)320 << 20;
  size_t perTask = rawSize - rawSize / 4 + ((size_t)1 << 20);  // output buffer + zlib state
  if (materialize) perTask += rawSize;
  size_t byMem = kBudget / (perTask ? perTask : 1);
  if (byMem < 1) byMem = 1;
  return (unsigned)std::min<size_t>(hw, byMem);
}

// Threads for zopfli, bounded by its large per-block working memory.
unsigned zopfliThreads(unsigned hw) {
  const size_t kBudget = (size_t)280 << 20;
  size_t per = kZopfliBlock * kZopfliBytesPerInputByte;
  size_t byMem = std::max<size_t>(1, kBudget / per);
  return (unsigned)std::min<size_t>(hw, byMem);
}

// Bytes a rep adds outside IDAT (PLTE and tRNS chunks).
size_t overhead(const PixelRep& rep) {
  size_t o = 0;
  if (!rep.plte.empty()) o += rep.plte.size() + 12;
  if (!rep.trns.empty()) o += rep.trns.size() + 12;
  return o;
}

class Searcher {
 public:
  Searcher(const std::vector<PixelRep>& reps, const EncodeSettings& s) : reps_(reps), s_(s) {
    abortAbove_.store(kNone);
  }

  EncodeResult run() {
    const Effort e = s_.effort;
    size_t maxRaw = 0;
    for (const auto& r : reps_) maxRaw = std::max(maxRaw, r.rawSize());
    // Large images: trials run one after another, each using chunk-parallel
    // zlib; small images: independent trials run concurrently.
    const bool large = maxRaw > ((size_t)4 << 20);
    innerThreads_ = large ? s_.threads : 1;

    // ---- Stage 1: rank every (rep, filter) with two cheap real encodings:
    // Z_RLE (often the winner on photographic data) and a chain-capped LZ
    // pass (good on graphics). A pair's score is the smaller of the two.
    std::vector<Pair> pairs;
    for (size_t r = 0; r < reps_.size(); ++r) {
      for (FilterStrategy f : filterSet(e, reps_[r], large)) {
        if (f == FilterStrategy::Brute && !bruteAffordable(reps_[r])) continue;
        pairs.push_back({r, f});
      }
    }
    std::stable_sort(pairs.begin(), pairs.end(),
                     [&](const Pair& a, const Pair& b) { return rankOf(a) < rankOf(b); });
    struct Trial {
      Pair pair;
      DeflateSpec spec;
    };
    std::vector<Trial> t1;
    for (const auto& p : pairs) {
      t1.push_back({p, DeflateSpec::quick()});
      t1.push_back({p, DeflateSpec::zlib(9, Z_RLE)});
    }
    std::vector<size_t> sizes(t1.size(), kNone);
    std::vector<double> walls(t1.size(), 0.0);
    bool anyBrute = false;
    for (const auto& p : pairs) anyBrute |= p.filter == FilterStrategy::Brute;
    const unsigned threads = large ? 1u : trialThreads(s_.threads, maxRaw, anyBrute);
    stage1_ = true;
    parallelFor(t1.size(), threads, [&](size_t i) {
      Clock::time_point t0 = Clock::now();
      sizes[i] = trial(t1[i].pair, t1[i].spec, i, nullptr);
      walls[i] = secondsSince(t0);
    });
    stage1_ = false;
    IMIN_TRACE("[trace]   stage1 %zu trials %.3f\n", t1.size(), elapsed());

    // Score and rank the pairs.
    struct Scored {
      Pair pair;
      size_t score;
      size_t quickSize, rleSize;
      double quickWall;
      size_t order;
    };
    std::vector<Scored> scored;
    for (size_t k = 0; k < pairs.size(); ++k) {
      size_t a = sizes[2 * k], b = sizes[2 * k + 1];
      scored.push_back({pairs[k], std::min(a, b), a, b, walls[2 * k], k});
    }
    std::sort(scored.begin(), scored.end(), [](const Scored& a, const Scored& b) {
      if (a.score != b.score) return a.score < b.score;
      return a.order < b.order;
    });
    while (!scored.empty() && scored.back().score == kNone) scored.pop_back();
    if (e == Effort::Fast || scored.empty()) return take();

    // ---- Stage 2: finalists with full zlib level 9 (default and Z_FILTERED
    // strategies). Level 9 is skipped where run-length coding already beats
    // the quick LZ pass by more than 10% (photographic data, where LZ search
    // rarely wins and full level 9 can be pathologically slow), and each
    // trial runs under a time guard derived from its ranking speed.
    // Normal effort on large images keeps a single finalist to stay quick.
    const size_t wanted = e == Effort::Max ? 3 : (e == Effort::Normal && large) ? 1 : 2;
    const size_t finalists = std::min<size_t>(scored.size(), wanted);
    const double factor = e == Effort::Normal ? 6.0 : e == Effort::Extra ? 15.0 : 25.0;
    const double minGuard = e == Effort::Normal ? 0.75 : e == Effort::Extra ? 1.5 : 4.0;
    std::vector<Trial> t2;
    std::vector<double> guards;
    for (size_t k = 0; k < finalists; ++k) {
      const Scored& sc = scored[k];
      bool rleRegime = sc.rleSize != kNone && (sc.quickSize == kNone || (double)sc.rleSize < 0.9 * (double)sc.quickSize);
      if (rleRegime) continue;
      // Allow at least `factor` times the quick pass, and at least a floor
      // throughput (wall-clock; large images use all threads per trial).
      const double floorRate = (large ? 10e6 : 2.5e6) / (e == Effort::Normal ? 1.0 : e == Effort::Extra ? 2.0 : 4.0);
      const double bytes = (double)reps_[sc.pair.rep].rawSize();
      double guard = std::max({minGuard, factor * sc.quickWall, bytes / floorRate});
      if (k == 0 || e != Effort::Normal) {
        t2.push_back({sc.pair, DeflateSpec::zlib(9, Z_FILTERED)});
        guards.push_back(guard);
      }
      t2.push_back({sc.pair, DeflateSpec::zlib(9, Z_DEFAULT_STRATEGY)});
      guards.push_back(guard);
    }
    // A timeout means the data is pathological for that strategy: skip the
    // remaining trials of the same strategy.
    std::atomic<bool> timedOutDefault{false}, timedOutFiltered{false};
    if (!overBudget(0.5)) {
      parallelFor(t2.size(), threads, [&](size_t i) {
        std::atomic<bool>& flag = t2[i].spec.strategy == Z_FILTERED ? timedOutFiltered : timedOutDefault;
        if (flag.load()) return;
        Clock::time_point deadline = Clock::now() + std::chrono::duration_cast<Clock::duration>(
                                                        std::chrono::duration<double>(guards[i]));
        if (hardLimit()) {
          Clock::time_point end = s_.budget->start + std::chrono::duration_cast<Clock::duration>(
                                                         std::chrono::duration<double>(s_.budget->limitSeconds * 0.8));
          deadline = std::min(deadline, end);
        }
        bool to = false;
        trial(t2[i].pair, t2[i].spec, t1.size() + i, &deadline, &to);
        if (to) flag.store(true);
      });
    }
    IMIN_TRACE("[trace]   stage2 %zu trials %.3f\n", t2.size(), elapsed());
    if (e == Effort::Normal) return take();

    // ---- Stage 3: zopfli on the finalists close to the best score.
    std::vector<Pair> z;
    for (size_t k = 0; k < finalists && z.size() < (e == Effort::Max ? 3u : 2u); ++k) {
      if (k > 0 && (double)scored[k].score > (double)scored[0].score * 1.03) break;
      z.push_back(scored[k].pair);
    }
    runZopfli(z, e);
    IMIN_TRACE("[trace]   stage3 %zu pairs %.3f\n", z.size(), elapsed());
    return take();
  }

 private:
  static int rankOf(const Pair& p) {
    switch (p.filter) {
      case FilterStrategy::MinSum: return 0;
      case FilterStrategy::None: return 1;
      default: return 2;
    }
  }

  double elapsed() const { return s_.budget ? s_.budget->elapsed() : 0.0; }
  bool hardLimit() const { return s_.budget && s_.budget->limited(); }
  bool overBudget(double fraction) const {
    return hardLimit() && s_.budget->elapsed() > s_.budget->limitSeconds * fraction;
  }

  int bruteLevel(const PixelRep& rep) const { return rep.rawSize() > ((size_t)16 << 20) ? 5 : 9; }

  // Brute-force row filtering costs about five bounded trial deflates per row.
  bool bruteAffordable(const PixelRep& rep) const {
    if (rep.rawSize() > ((size_t)96 << 20)) return false;
    if (hardLimit()) {
      double est = (double)rep.rawSize() * 2.0e-7;  // ~5 MB/s, conservative
      if (est > s_.budget->remaining() * 0.3) return false;
    }
    return true;
  }

  std::shared_ptr<const std::vector<uint8_t>> bruteFiltered(size_t rep) {
    std::lock_guard<std::mutex> lock(bruteMu_);
    auto it = brute_.find(rep);
    if (it != brute_.end()) return it->second;
    auto buf = std::make_shared<const std::vector<uint8_t>>(
        filterImage(reps_[rep], FilterStrategy::Brute, bruteLevel(reps_[rep]), innerThreads_));
    brute_[rep] = buf;
    return buf;
  }

  std::vector<uint8_t> filtered(const Pair& p) {
    if (p.filter == FilterStrategy::Brute) return *bruteFiltered(p.rep);
    return filterImage(reps_[p.rep], p.filter);
  }

  ZlibResult compress(const Pair& p, const DeflateSpec& spec, bool countOnly, const std::atomic<size_t>* abortAbove,
                      const Clock::time_point* deadline) {
    const PixelRep& rep = reps_[p.rep];
    ZlibRequest req;
    req.rowLen = rep.stride + 1;
    req.rows = rep.height;
    req.spec = spec;
    req.threads = innerThreads_;
    req.abortAbove = abortAbove;
    req.overhead = overhead(rep);
    req.countOnly = countOnly;
    if (deadline) {
      req.hasDeadline = true;
      req.deadline = *deadline;
    }
    if (p.filter == FilterStrategy::Brute) {
      auto buf = bruteFiltered(p.rep);
      size_t rowLen = req.rowLen;
      req.makeProducer = [buf, rowLen]() {
        return RowProducer([buf, rowLen](size_t y, uint8_t* out) { memcpy(out, buf->data() + y * rowLen, rowLen); });
      };
    } else {
      FilterStrategy f = p.filter;
      req.makeProducer = [&rep, f]() {
        auto rf = std::make_shared<RowFilterer>(rep, f);
        return RowProducer([rf](size_t y, uint8_t* out) { rf->next(y, out); });
      };
    }
    return zlibCompress(req);
  }

  // Compresses one candidate; returns its total size (kNone if abandoned).
  size_t trial(const Pair& p, const DeflateSpec& spec, size_t order, const Clock::time_point* deadline,
               bool* timedOut = nullptr) {
    // Large images run trials sequentially: keeping the output costs little.
    ZlibResult r = compress(p, spec, false, &abortAbove_, deadline);
    if (r.aborted) {
      if (r.timedOut) IMIN_TRACE("[trace]   timeout %s %s\n", filterName(p.filter), spec.name().c_str());
      if (timedOut) *timedOut = r.timedOut;
      return kNone;
    }
    size_t zsize = r.size;
    offer(p, spec, std::move(r.data), order);
    return zsize + overhead(reps_[p.rep]);
  }

  void offer(const Pair& p, const DeflateSpec& spec, std::vector<uint8_t>&& data, size_t order) {
    std::lock_guard<std::mutex> lock(mu_);
    size_t sz = data.size() + overhead(reps_[p.rep]);
    bool better = !have_ || sz < bestTotal_ || (sz == bestTotal_ && order < bestOrder_);
    if (!better) return;
    have_ = true;
    bestOrder_ = order;
    bestTotal_ = sz;
    best_.rep = p.rep;
    best_.filter = p.filter;
    best_.spec = spec;
    best_.zdata = std::move(data);
    // Ranking trials keep going while within ~6% of the best so that the
    // runner-up ranking stays meaningful; later trials must beat the best.
    size_t slack = stage1_ ? sz / 16 + 256 : 0;
    abortAbove_.store(sz + slack);
  }

  // Extra runs one zopfli pass of up to 15 iterations within 10 s.
  //
  // Maximum is adaptive (40 s budget). Pass 1 is Extra's 15 iterations; when
  // even one iteration is expensive (large photos) only the best-ranked pair
  // is compressed instead of several. Pass 2 re-runs only the winning pair at
  // 50 iterations, and only when pass 1 actually beat zlib by at least 0.5%,
  // the image compresses to 50 KB or more, and the remaining budget fits it.
  // Small images and data where zopfli doesn't help skip the deep pass.
  void runZopfli(const std::vector<Pair>& z, Effort e) {
    if (z.empty()) return;
    double cap = e == Effort::Max ? 40.0 : 10.0;
    if (hardLimit()) cap = std::min(cap, s_.budget->remaining() * 0.8);
    if (cap <= 0.2) return;
    if (e != Effort::Max) {
      zopfliPass(z, 15, cap, false, 1000000);
      return;
    }
    const Clock::time_point start = Clock::now();
    const size_t before = have_ ? bestTotal_ : 0;
    int winner = zopfliPass(z, 15, cap, true, 1000000);
    if (winner < 0 || before == 0 || lastPassIterations_ < 15) return;  // no gain, or already time-limited
    const double gain = (double)(before - bestTotal_) / (double)before;
    const double remaining = cap - secondsSince(start);
    IMIN_TRACE("[trace]   zopfli pass 1 gain %.2f%%, %.1f s left\n", gain * 100, remaining);
    // The deep pass typically saves about another 1%; below ~50 KB that's a
    // few hundred bytes at most, not worth seconds of single-threaded zopfli.
    if (gain < 0.005 || bestTotal_ < 50 * 1024 || remaining < 0.5) return;
    zopfliPass({z[(size_t)winner]}, 50, remaining, false, 2000000);
  }

  // One zopfli pass over (pair, block) tasks with time-aware scheduling.
  // Zopfli's speed is very data dependent, so the measured block times drive
  // the iteration count of the blocks not yet started (blocks are independent
  // deflate pieces, so mixing iteration counts is valid); if even one
  // iteration cannot finish in time, the least promising pairs are dropped.
  // `bestPairIfExpensive` keeps only the first (best-ranked) pair when a
  // single iteration on it already takes over a quarter of the budget.
  // Returns the index of the pair that became the overall best, or -1.
  int zopfliPass(const std::vector<Pair>& z, int maxIterations, double cap, bool bestPairIfExpensive,
                 size_t orderBase) {
    lastPassIterations_ = 0;
    if (z.empty() || cap <= 0.2) return -1;
    const unsigned zt = zopfliThreads(s_.threads);
    // Relative cost of one block at `it` iterations (static model).
    auto rel = [](int it) { return kZopfliFixedCost + kZopfliIterCost * it; };

    std::vector<std::vector<uint8_t>> bufs(z.size());
    std::vector<std::vector<ZopfliPiece>> pieces(z.size());
    struct Task {
      size_t pair, block;
    };
    std::vector<Task> tasks;
    for (size_t k = 0; k < z.size(); ++k) {
      bufs[k] = filtered(z[k]);
      size_t nb = zopfliBlockCount(bufs[k].size());
      pieces[k].resize(nb);
      for (size_t b = 0; b < nb; ++b) tasks.push_back({k, b});
    }
    // Probe the real speed on this data (1 iteration on a few 64 KiB slices),
    // then choose the iteration count and the number of pairs to fit `cap`.
    const Clock::time_point probeStart = Clock::now();
    double rate1 = zopfliProbeSecondsPerByte(bufs[0].data(), bufs[0].size(), std::min(zt, 4u), zt);
    cap -= secondsSince(probeStart);
    auto total = [&](size_t npairs, int it) {
      double bytes = 0, blocks = 0;
      for (size_t k = 0; k < npairs; ++k) {
        bytes += (double)bufs[k].size();
        blocks += (double)zopfliBlockCount(bufs[k].size());
      }
      double eff = std::max(1.0, std::min((double)zt, blocks));
      double largest = std::min<double>((double)kZopfliBlock, bytes);
      return std::max(bytes / eff, largest) * rate1 * rel(it) / rel(1);
    };
    size_t npairs = z.size();
    while (npairs > 1 && total(npairs, 1) > cap) --npairs;
    if (bestPairIfExpensive && npairs > 1 && total(1, 1) > cap * 0.25) npairs = 1;
    if (total(npairs, 1) > cap * 1.25) {
      IMIN_TRACE("[trace]   zopfli skipped (probe %.3g s/B, est %.1f s)\n", rate1, total(npairs, 1));
      return -1;
    }
    int iterations = maxIterations;
    while (iterations > 1 && total(npairs, iterations) > cap) iterations = std::max(1, iterations * 2 / 3);
    IMIN_TRACE("[trace]   zopfli probe %.3g s/B: %zu pairs, %d iterations, est %.1f s\n", rate1, npairs, iterations,
               total(npairs, iterations));
    if (npairs < z.size()) {
      bufs.resize(npairs);
      pieces.resize(npairs);
      std::vector<Task> kept;
      for (const auto& t : tasks)
        if (t.pair < npairs) kept.push_back(t);
      tasks.swap(kept);
    }
    std::mutex mu;
    double normTime = 0;  // sum of block time / rel(iterations used)
    size_t doneTasks = 0;
    size_t notStarted = tasks.size();
    int minUsed = iterations;
    const size_t np = bufs.size();
    std::vector<bool> abandoned(np, false);
    std::vector<size_t> pending(np);  // blocks not yet started per pair
    for (size_t k = 0; k < np; ++k) pending[k] = pieces[k].size();
    const Clock::time_point stageStart = Clock::now();
    parallelFor(tasks.size(), zt, [&](size_t i) {
      const size_t k = tasks[i].pair;
      int it;
      {
        std::lock_guard<std::mutex> lock(mu);
        if (abandoned[k]) return;
        if (doneTasks > 0) {
          double el = secondsSince(stageStart);
          double perRel = normTime / (double)doneTasks;  // seconds per unit of rel()
          auto projected = [&](int its) { return el + perRel * rel(its) * (double)notStarted / (double)zt; };
          while (iterations > 1 && projected(iterations) > cap) iterations = std::max(1, iterations / 2);
          // Drop whole pairs (least promising first) while one iteration cannot fit.
          while (projected(1) > cap * 1.2) {
            size_t last = np;
            for (size_t j = np; j-- > 0;)
              if (!abandoned[j]) {
                last = j;
                break;
              }
            if (last == np) break;
            abandoned[last] = true;
            notStarted -= pending[last];
            pending[last] = 0;
            if (last == k) return;
          }
        }
        it = iterations;
        minUsed = std::min(minUsed, it);
        --pending[k];
        --notStarted;
      }
      Clock::time_point t0 = Clock::now();
      pieces[k][tasks[i].block] = zopfliCompressBlock(bufs[k].data(), bufs[k].size(), tasks[i].block, it);
      double dt = secondsSince(t0);
      std::lock_guard<std::mutex> lock(mu);
      normTime += dt / rel(it);
      ++doneTasks;
    });
    lastPassIterations_ = minUsed;
    int winner = -1;
    for (size_t k = 0; k < np; ++k) {
      if (abandoned[k]) {
        IMIN_TRACE("[trace]   zopfli abandoned pair %zu\n", k);
        continue;
      }
      std::vector<uint8_t> out = zopfliAssemble(bufs[k].data(), bufs[k].size(), pieces[k]);
      const size_t order = orderBase + k;
      offer(z[k], DeflateSpec::zopfli(minUsed), std::move(out), order);
      if (bestOrder_ == order) winner = (int)k;
    }
    return winner;
  }

  EncodeResult take() {
    if (!have_) throw EngineError(kExitInternal, "internal error: no candidate produced");
    IMIN_TRACE("[trace]   winner %s %s %zu\n", filterName(best_.filter), best_.spec.name().c_str(), bestTotal_);
    return std::move(best_);
  }

  const std::vector<PixelRep>& reps_;
  EncodeSettings s_;
  std::mutex mu_;
  bool have_ = false;
  size_t bestOrder_ = 0;
  size_t bestTotal_ = 0;
  EncodeResult best_;
  std::atomic<size_t> abortAbove_;
  std::atomic<bool> stage1_{false};
  int lastPassIterations_ = 0;  // iterations actually used by the last zopfli pass
  unsigned innerThreads_ = 1;
  std::mutex bruteMu_;
  std::map<size_t, std::shared_ptr<const std::vector<uint8_t>>> brute_;
};

}  // namespace

EncodeResult searchBestEncoding(const std::vector<PixelRep>& reps, const EncodeSettings& settings) {
  Searcher s(reps, settings);
  return s.run();
}

}  // namespace imin
