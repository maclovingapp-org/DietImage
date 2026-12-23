# Performance

Every number below was measured. Nothing here is an estimate, and anything that
was not measured is listed at the end.

## How it is measured

* `Scripts/measure_performance.sh [ordinary-count] [large-count]` measures the
  staged Release app (`Build/Products/Release/Diet Image.app`) launched with
  `-DietImageDiagnostics YES`. That flag starts a main-thread watchdog: every
  20 ms a background timer posts a block to the main queue and records how long
  the block waited. A wait over 50 ms counts as a **stall**. A single long stall
  queues several probes, so each stall is counted once. Without the flag the
  watchdog doesn't exist and nothing is sampled.
* Metrics go to the unified log (`subsystem com.macloving.dietimage`,
  category `performance`). CPU and resident memory come from `ps` once a
  second, and memory footprint comes from `footprint`.
* Datasets are generated locally by `Scripts/perf_dataset_main.swift` into
  `/private/tmp/dietimage-perf`:
  * **ordinary**: 1,000 files (500 JPEG photos and 500 PNG screenshots or
    graphics) in 10 folders, 77 MB. Other formats are covered by the mixed
    batch micro-benchmark and the integration tests.
  * **large**: 300 12-megapixel images in 3 folders, 1.70 GB (240 JPEG and
    60 PNG).
* `DietImageTests/PerformanceTests.swift` adds budgeted micro-benchmarks that
  run with the unit tests and print `PERF` lines.

### Test machine and conditions

| | |
|---|---|
| Mac | Apple M5 Pro, 18 cores, 48 GB, macOS 27.0 |
| Build | Release, arm64 (ad-hoc signed for the 27 Sep runs; Apple Development signed, hardened runtime, from 13 Oct) |
| Preset | Lossless (the default when measured; Balanced is the default now), Replace Safely, standard metadata policy |
| Load | Shared machine. Other projects were building and running tests during every run (1-minute load average 2–16). |

These results come from a high-end Mac under unrelated load, not from an
entry-level Mac. An 8 GB Mac was not available. On that class of machine, the
adaptive resource controller lowers concurrency (see
`AdaptiveResourceController` and `Docs/OptimizationPipeline.md`), so expect
longer batch times there. The main-thread figures depend far less on core count.

## Results (run of 27 Sep 2026, `results-20260927-154237.txt`)

| Target | Measured |
|---|---|
| Interactive in about 1 s | Launch to window: **355 ms** (412–473 ms across four other runs that day). One first-frame stall of 155–320 ms follows right after the window appears. |
| Idle CPU near zero | After launch: **0.2 % average, 0.3 % max** over 15 s. After a 1,000-image batch: 0.2 % average. After the 1.7 GB batch: 0.6 % average. |
| Idle memory | Footprint 89 MB after launch, 122 MB after 1,000 images, 149 MB after 1,300 images. |
| 1,000 insertions without freezing | 1,000 files scanned and inserted in **423 ms**. There is one stall of **183 ms** when the table first replaces the empty state. The other nine 100-row chunks caused no stall. |
| Smooth UI while optimizing | Ordinary batch: longest main-thread wait **14 ms**, **0** stalls over 50 ms in 608 probes. Large batch: longest **87 ms**, 13 stalls over 50 ms in 5.4 min. |
| Batch throughput (ordinary) | 1,000 images in **12.6 s** (about 80 images/s), saving 11.5 MB of 78.6 MB (14.6 %). App process peak 117 % CPU (engines run as separate processes). |
| Multi-GB folder | 300 12 MP images (1.78 GB) in **327 s**, saving 261 MB (14.6 %). The app stayed responsive (above), and idle CPU returned to 0.6 % after the batch. |
| Memory on the large set | Footprint after the batch: 149 MB. Peak resident size during the batch was 1.97 GB. That figure counts clean, file-backed pages of images being read and hashed, which macOS reclaims under pressure. |
| Cancel under 250 ms | `PerformanceTests.queuedCancellationResponseIsImmediate`: cancelling during an engine run returns in **2.2 ms** (8 ms in an earlier run). Engine processes are terminated by PID. |

### Micro-benchmarks (unit tests, Debug build)

| Test | Result | Budget |
|---|---|---|
| Summarize / filter / sort 1,000 rows | 0.15 / 0.67 / 0.85 ms | 50 / 50 / 100 ms |
| 1,000 incremental summary updates | 0.16 ms | 50 ms |
| Scan 3,000 files in 20 folders | 59 ms, 10 bounded batches | 3 s, batches ≤ 400 |
| Thumbnail cache, 40 images at 1200×900 | 1.1 MB cached | ≤ 2 MB |
| Mixed batch of 24 (JPEG/PNG/GIF/SVG) | 1.2 s (20 images/s) | 60 s |
| Known-optimal cache hit | 44 ms → 0.47 ms | faster than the uncached run |
| Cancel during an engine run | 2.2 ms | 250 ms |
| Prune 2,000 recovery records | 434 ms | 5 s |

## Problems found by measuring, and the fixes

| Symptom (measured) | Cause | Fix |
|---|---|---|
| Main thread 90 % busy during a batch, and idle CPU spikes | Menu commands and the main window observed every queue item and the full summary, so every state change re-rendered them | O(1) menu validation, ID-based selection lookup, and a summary published at most about 6 times a second (`QueueStore.publishSummarySoon`). Busy time fell from 90.6 % to 15.8 %. |
| Main thread saturated while inserting items | A restored Recovery window re-rendered a table of 3,000+ records on every store update | Recovery and Help windows are no longer restored at launch (`restorationBehavior(.disabled)`) |
| Row-height recalculation dominated table updates | Cells changed height when image dimensions arrived, so AppKit re-measured rows | Every queue cell has a fixed 40 pt height |
| 1.7 GB batch took 689 s, then CPU stayed at 96 % after it | Recovery-store retention listed the batch folder once per removed record (quadratic). It also blocked the recovery actor, and so new captures, for minutes. | O(1) `rmdir(2)` per record. Pruning 2,000 records now takes 434 ms, and the same batch takes 327 s. |
| Recovery index rewrite slowed with each commit | The single JSON index was rewritten on every change | One small JSON file per record |

## Round 2 (13 Oct 2026): signed build, Balanced default

Measured with `Scripts/measure_performance.sh 1000 0` on the same Mac (1-minute
load average 8 to 20 from other projects). The app used the stored user
settings: the Balanced preset with Effort set to **Maximum**, which is far
slower per image than Normal. For comparison, the bundled CLI processed the same
1,000 images in 17 s at Normal effort and 474 s at Maximum (Balanced, Replace
Safely), so the batch time below is dominated by the chosen effort, not the app.

| | Before (signed, Balanced) | After this round |
|---|---|---|
| Launch to window | 270–518 ms | 335 ms |
| Idle CPU after launch | 0–0.5 % | 0.3 % |
| 1,000 images, Maximum effort | 535 s | 357 s |
| Longest main-thread stall during the batch | 4,937 ms | 29 ms |
| Stalls over 50 ms during the batch | 264 | 0 |
| Idle CPU after the batch | n/a | 0 % |
| Footprint after the batch | n/a | 115 MB |

The multi-second stalls came from Core Foundation re-acquiring an App Nap
assertion (a synchronous RunningBoard call) each time the run loop resumed
work between UI updates; under system load each call blocked the main thread,
which also schedules jobs. A batch now holds one user-initiated activity.

10,000 images (10 copies of the dataset) inserted with occasional stalls of
55 to 296 ms while chunks were added; with 9,900 rows queued the main thread
stayed in its event wait (app CPU 0.3 %, 266 MB resident). Scrolling and
filtering at that size were not measured (the screen was locked).

## Round 3 (21 Oct 2026): performance cores, more jobs

Measured with the bundled command-line tool (`dietimage optimize -p balanced
-r -q`) on a fresh copy of the ordinary dataset (1,000 images), 1.0.1 build 3
against the current build, one run each, back to back on the same Mac (1-minute
load average 5 to 57 from other projects during the runs).

| Effort | 1.0.1 | Current | Output size |
|---|---|---|---|
| Normal | 21.3 s | **7.2 s** | 68,256 KB in both |
| Maximum | 238.2 s | **43.6 s** | 68,256 KB in both |

What changed:

* Batches ran at utility QoS, which macOS schedules mostly on the efficiency
  cores. Interactive batches (and the command-line tool) now run at
  user-initiated QoS, and the engine processes inherit it.
* Up to 16 jobs run at once (was 4): all cores but two, still capped by the
  memory budget.
* Each engine gets `cores / jobs` threads (`DIETIMAGE_THREADS`, at most 8),
  so the PNG filter search and libjxl don't oversubscribe the CPU.

The load during the Maximum runs was high and uneven, so treat the ratio as
approximate. The app itself was not re-measured with `measure_performance.sh`
this round.

## Output formats compared (25 Oct 2026)

Automatic format, measured with the command-line tool on generated test images
(`perf_dataset_main.swift`), not on camera photos:

* **Balanced preset, 40 images** (20 JPEG photos, 10 PNG screenshots, 10 PNG
  icons): JPEG XL was kept for all 20 photos (a lossless transcode, about 21%
  smaller than the JPEG, for example 154 kB → 121 kB); the lossy WebP and JPEG
  candidates fell below the 0.98 similarity threshold on these noisy photos.
  PNG stayed smallest for all 20 screenshots and icons.
* **60 KB target, 25 JPEG photos** (20 at 2–3 MP, 5 at 12 MP): mean similarity
  at the size was JPEG XL 0.985, JPEG 0.982, WebP 0.980. JPEG XL kept the most
  quality for 20 images, WebP for the 5 largest.
* **Time**: two 12 MP images fitted to 500 KB in 5 to 9 s (one format each);
  Automatic (four formats) took 35 s for the same pair at 100 KB.

Which format wins depends on the image, which is why Automatic measures each
one instead of applying a fixed rule.

## Not measured

* An 8 GB or entry-level Mac, or a machine without unrelated load.
* Scrolling frame rate itself. Smoothness is inferred from main-thread
  responsiveness (the watchdog above), not from frame timing.
* Energy impact over time, and network or external volumes.
* Cancel latency end to end in the running app. The 2.2 ms figure comes from
  the pipeline, measured in the unit test.
