# dietimage-png

Command-line PNG optimization engine for Diet Image. Part of Diet Image; the
engine sources in this directory are original code. It uses two vendored
libraries, unmodified: **lodepng** (zlib license) for decoding and **zopfli**
(Apache-2.0, library files only) for the `extra`/`max` deflate backend, plus the
system **zlib**. The palette quantizer is an original implementation of
textbook algorithms (no pngquant/libimagequant/optipng/oxipng/zopflipng code).

## Files

| File | Purpose |
| --- | --- |
| `main.cpp` | CLI parsing, safe output writing (temp file + rename), signals, JSON |
| `common.h/.cpp` | Exit codes, `EngineError`, `Image`/`PixelBuffer`, thread helpers |
| `png_chunks.h/.cpp` | Container validation, chunk keep/strip policy, output assembly |
| `color_reduce.h/.cpp` | Lossless color type / bit depth / palette reduction |
| `filters.h/.cpp` | PNG filters and per-row filter strategies (incl. brute force) |
| `deflate_backends.h/.cpp` | zlib (single or chunk-parallel stream) and zopfli backends |
| `encoder_search.h/.cpp` | Effort ladder: search over reps x filters x deflate settings |
| `png_optimize.h/.cpp` | Pipeline: parse, decode, reduce / quantize, search, assemble |
| `quantize.h/.cpp` | Lossy palette quantizer |
| `build.sh` | Standalone build (same inputs as the Xcode target) |
| `test.sh`, `tests/` | Test suite, test image generator/comparator, ImageIO checker |

## Building

Xcode "command line tool" target inputs (exactly these):

* all `*.cpp` files in this directory (not `tests/`),
* `Vendor/lodepng/lodepng.cpp`,
* `Vendor/zopfli/src/zopfli/{blocksplitter,cache,deflate,gzip_container,hash,katajainen,lz77,squeeze,tree,util,zlib_container,zopfli_lib}.c`
  (not `zopfli_bin.c`),
* header search paths `Vendor/lodepng` and `Vendor/zopfli/src/zopfli`,
* C++17, `-O2`, link `-lz` (libz from the SDK).

**No preprocessor defines are required** (lodepng is used with its defaults).
Optional: `-DDIETIMAGE_TRACE` prints stage timings to stderr (development only).

Standalone: `bash build.sh` produces
`/private/tmp/claude-501/dietimage-png-build/dietimage-png`
(arm64, macOS 26.0 deployment target, `-O2`, our files with
`-Wall -Wextra -Wshadow`, which build warning-free). `bash build.sh --debug`
builds an ASan/UBSan variant (`dietimage-png-debug`).

## CLI

```
dietimage-png --version
dietimage-png optimize [options] <input.png> <output.png>
dietimage-png quantize [options] <input.png> <output.png>
```

`--version` prints `dietimage-png 1.0.0 (lodepng ed6fe58, zopfli 34db040)`.
Options may appear before or after the paths; `--opt value` and `--opt=value`
are both accepted; `--` ends option parsing.

| Option | Modes | Default | Meaning |
| --- | --- | --- | --- |
| `--effort fast\|normal\|extra\|max` | both | `normal` | Search effort (see below) |
| `--keep-chunks <list>` | both | `iCCP,sRGB,gAMA,cHRM,cICP,mDCv,cLLi,sBIT,pHYs` | Ancillary chunk types to keep (case-sensitive). `all` keeps every ancillary chunk, `none` or an empty string keeps none. |
| `--keep-text-keywords <list>` | both | none | Keep `tEXt`/`zTXt`/`iTXt` chunks whose keyword matches (case-insensitive) even if those types are not kept |
| `--clean-transparent` | both | off | May change RGB of fully transparent pixels. Without it, output pixels are bit-exact including RGB under alpha 0 (lossless mode, and the exact-palette path of `quantize`). |
| `--timeout-hint <seconds>` | both | none | Rough time budget; expensive stages are shortened or skipped to fit |
| `--json` | both | (always on) | One JSON line on stdout on success |
| `--quality MIN-MAX` | quantize | `65-85` | 0-100 each, MIN <= MAX |
| `--dither <0..1>` | quantize | `0.5` | Scale of the error diffusion (0 = none) |
| `--max-colors N` | quantize | `256` | 2-256 |

Quantize-only options given to `optimize`, unknown options, bad values or a
wrong number of paths are usage errors. The output path must not be the input
file.

### Exit codes

| Code | Meaning |
| --- | --- |
| 0 | success (JSON line printed, output written) |
| 1 | internal error (includes out of memory) |
| 2 | usage error |
| 3 | input unsupported or failed to decode: not a PNG, truncated, corrupt (bad critical CRC, bad zlib data, missing IEND), unknown critical chunk, **animated PNG** (message contains `animated PNG`), unreadable input, more than 150 megapixels |
| 4 | `quantize` only: quality constraint not met (message contains `quality too low`) |
| 5 | output write failure (directory missing / not writable, disk full, rename failed) |
| 128+N | terminated by signal N (SIGINT 130, SIGTERM 143, SIGHUP 129); the temp file is removed |

On any failure nothing is written at the output path (an existing file there
is left untouched) and stderr gets one short line (`dietimage-png: error: ...`,
plus the usage text for usage errors; always < 4 KB).

### Output writing

The result is written to `<output dir>/.dietimage-png-XXXXXX` (mkstemp, mode
`0666 & ~umask`) and renamed over `<output>` at the very end. SIGINT/SIGTERM/SIGHUP
handlers unlink the temp file and `_exit(128+sig)`. The input is never modified.
The engine always writes its best candidate, even if larger than the input (the
app compares sizes).

### JSON (stdout, one line, key order stable)

```json
{"engine":"dietimage-png","mode":"optimize","effort":"normal","width":800,"height":600,
 "inputBytes":123,"outputBytes":100,"colorType":"palette","bitDepth":8,"filter":"minsum",
 "deflate":"zlib9-rle","chunksKept":["iCCP"],"chunksRemoved":["tEXt","tIME"],"exact":true,
 "elapsedMs":42}
```

| Key | Type | Meaning |
| --- | --- | --- |
| `engine` | string | always `dietimage-png` |
| `mode` | string | `optimize` or `quantize` |
| `effort` | string | effective effort |
| `width`, `height` | int | image size |
| `inputBytes`, `outputBytes` | int | file sizes |
| `colorType` | string | output color type: `gray`, `gray-alpha`, `rgb`, `rgba`, `palette` |
| `bitDepth` | int | output bit depth (1, 2, 4, 8, 16) |
| `filter` | string | filter strategy of the winner: `none`, `sub`, `up`, `average`, `paeth`, `minsum`, `entropy`, `bigrams`, `brute` |
| `deflate` | string | backend of the winner: `zlib<level>-<default\|filtered\|rle>[-c<chain>]` or `zopfli-i<iterations>` (for zopfli, the smallest per-block iteration count used) |
| `chunksKept` | string[] | ancillary chunk types copied to the output (first-seen order, unique) |
| `chunksRemoved` | string[] | ancillary chunk types dropped (incl. those dropped for a bad CRC). A type may appear in both lists when some instances were kept (e.g. text keywords). `tRNS` is pixel data and never listed. |
| `exact` | bool | `optimize`: always `true`. `quantize`: `true` if the image already had <= max-colors colors and was encoded exactly |
| `colors` | int | quantize only: number of distinct colors (= PLTE entries for palette output) |
| `quality` | int | quantize only: 0-100 (see quality formula) |
| `mse` | number | quantize only: weighted MSE (4 decimals) |
| `elapsedMs` | int | wall-clock time of the whole run |

## Chunk handling

* Critical chunks (IHDR, PLTE, IDAT, IEND) and tRNS are regenerated from the
  pixel data. Output is never interlaced.
* Kept ancillary chunks are copied byte-for-byte, except:
  * `sBIT` is re-encoded for the output color type (values clamped to the
    output sample depth); dropped if malformed.
  * `bKGD` is re-encoded for the output color type (palette index, gray or RGB
    value). While kept, the background color is treated as a color that must
    stay representable (it can prevent a gray or 8-bit reduction and occupies
    a palette entry if no pixel has that RGB). In `quantize` it is snapped to
    the nearest palette color.
* Always dropped: `hIST` (palette-dependent), `dSIG` (signature invalidated),
  `acTL/fcTL/fdAT` (animated files are refused anyway), and duplicates of
  single-instance chunks.
* An ancillary chunk with a bad CRC is dropped (reported in `chunksRemoved`), as
  common decoders do; a bad CRC on a critical chunk fails with exit 3.
* Placement follows the PNG spec: `cHRM gAMA iCCP sBIT sRGB cICP mDCv cLLi`
  before PLTE; `bKGD pHYs sPLT eXIf oFFs pCAL sCAL sTER` after PLTE and before
  IDAT; text/tIME keep their side of IDAT; unknown chunks keep their position
  relative to PLTE/IDAT.
* ICC constraint: while `iCCP` is kept, the output stays in the input's color
  family (a gray-type input with its gray profile stays gray/gray-alpha; an
  RGB/palette input with its RGB profile stays RGB/RGBA/palette even if all
  pixels are gray).

## Lossless optimization (`optimize`)

1. Validate the container, refuse APNG, decode with lodepng into canonical RGBA
   (8- or 16-bit). Interlaced input is supported.
2. Color reduction (always bit-exact, `tests` verify via RGBA16 comparison):
   * 16-bit -> 8-bit only if every sample (and a kept bKGD) has equal high/low bytes.
   * gray if all pixels have R=G=B (and the ICC constraint allows), at the smallest
     exact depth (1/2/4/8; a value is exact at depth d if it is a multiple of
     255/(2^d-1));
   * alpha: dropped if opaque; single-color `tRNS` key if alpha is binary, all
     transparent pixels share one RGB value and no opaque pixel uses it (with
     `--clean-transparent` an unused key color is chosen); otherwise a real
     alpha channel;
   * palette (1/2/4/8 bit) if <= 256 distinct RGBA colors; entries with alpha < 255
     first (short tRNS). Orderings: luminance (all efforts), first-appearance
     scan order (`extra`+), greedy nearest-neighbour chain (`max`).
   * Candidates are ranked by bits per pixel; `fast` tries 1 representation,
     `normal` 2, `extra` 3, `max` all. Candidate comparisons include the
     PLTE/tRNS chunk overhead.
3. With `--clean-transparent`, fully transparent pixels become (0,0,0,0).
4. Filter strategies: fixed none/sub/up/average/paeth, per-row `minsum`
   (smallest sum of |signed residual|), `entropy` (smallest Shannon entropy of the
   residual bytes), `bigrams` (fewest distinct byte pairs), and `brute` (per row,
   the filter whose trial deflate adds the fewest bytes to the stream so far,
   computed with `deflateCopy`; bounded match search; parallel over ~2 MiB row ranges).
5. Deflate backends (all output one valid zlib stream):
   * zlib: `Z_DEFAULT_STRATEGY`, `Z_FILTERED`, `Z_RLE`, windowBits 15, memLevel 9.
     Inputs above 4 MiB are compressed as ~2 MiB row chunks in parallel, each
     primed with the preceding 32 KiB as a preset dictionary and ended with a
     sync flush (pigz-style). The chunk layout depends only on the image, so
     results are identical on every machine.
   * zopfli: 512 KiB master blocks compressed in parallel (each still uses the
     preceding data as LZ77 window) and concatenated at bit level.

### Effort ladder

| Effort | Stage 1 (ranking) | Stage 2 | Stage 3 |
| --- | --- | --- | --- |
| `fast` | filters {none, minsum}, each with `Z_RLE` and a quick LZ pass | - | - |
| `normal` | 8 filters (6 on large truecolor, 4 on large palette/low-depth images), each with `Z_RLE` and the quick LZ pass | best 2 pairs (best 1 on images > 4 MiB raw): zlib level 9 `Z_FILTERED` (best pair) and `Z_DEFAULT_STRATEGY` | - |
| `extra` | as normal | best 2 pairs x {level 9 filtered, level 9 default} | zopfli on the best 1-2 pairs (<= 3% behind the best), up to 15 iterations |
| `max` | 9 filters incl. `brute` | best 3 pairs x {filtered, default} | adaptive, 40 s budget: pass 1 = zopfli on the best 1-3 pairs at up to 15 iterations (only the best pair when one iteration on it takes over 10 s); pass 2 = the winning pair again at up to 50 iterations, only if pass 1 beat zlib by at least 0.5% and the result is at least 50 KB |

"Quick LZ pass" = zlib level 6 with the match chain capped at 32 (`deflateTune`).
A pair's rank is min(RLE size, quick size). Safeguards (measured, not guessed):

* Level-9 LZ trials are skipped when `Z_RLE` already beats the quick LZ pass by
  more than 10% (typical of photographs, where LZ search rarely wins and
  level 9 can be pathologically slow: we measured 1.2 MB/s on a filtered 12 MP
  photo). Each level-9 trial also has a time guard of
  `max(min, k x quick-pass time, raw bytes / floor rate)`; a timeout skips the
  remaining trials of the same strategy.
* Trials whose output exceeds the current best are aborted early (during
  ranking, those more than ~6% behind).
* Zopfli: a 1-iteration probe on a few 64 KiB slices measures the real speed on
  this data; iterations and the number of pairs are chosen to fit a time target
  (`extra` ~10 s, `max` ~40 s, reduced by `--timeout-hint`), zopfli is skipped if
  even 1 iteration cannot fit, and during the run the measured block times
  lower the iteration count of blocks not yet started.

## Lossy quantization (`quantize`)

1. Decode; 16-bit input is converted to 8-bit with rounding.
2. With `--clean-transparent`, fully transparent pixels become (0,0,0,0).
3. **Exact path**: if the image has <= `--max-colors` distinct RGBA colors, it is
   encoded losslessly (`"exact":true`, quality 100, mse 0).
4. **Color space**: premultiplied RGBA, each coordinate scaled by sqrt(w) with
   weights w = (R 0.60, G 1.00, B 0.45, A 1.00), so Euclidean distance is the
   weighted squared error. All fully transparent pixels map to the origin (their
   RGB is not preserved on the lossy path) and a fixed fully transparent palette
   entry is reserved when the image has alpha-0 pixels.
5. **Histogram**: exact RGBA colors in an open-addressing table; if it exceeds a
   limit (2^14 fast, 2^16 normal, 2^17 extra, 2^18 max bins), the key precision is
   reduced (RGB bits first, alpha more slowly). Bins keep exact sums, so bin means
   are exact and intra-bin variance is accounted for in the MSE.
6. **Median cut** (variance based): repeatedly split the box with the largest
   weighted SSE along its highest-variance axis, at the position minimising the
   total SSE of both halves. The split history is recorded, so the palette for
   any size K is read off without recomputation.
7. **K-means (Lloyd) refinement** on the histogram (weighted), with
   triangle-inequality pruned nearest-neighbour search (per-entry sorted neighbour
   lists) and re-seeding of empty clusters. Near-opaque clusters (alpha >= 254)
   are snapped to opaque.
8. **Palette size search**: evaluate K = max-colors; if its quality < MIN, exit 4.
   If it is >= MAX, binary-search the smallest K whose quality >= MAX. The final K
   gets more k-means iterations (3/8/12/20 by effort).
9. **Remap**: nearest palette entry. With `--dither` > 0, serpentine
   Floyd-Steinberg error diffusion in the weighted premultiplied space, error
   scaled by `--dither`, clamped per channel, not applied in perfectly flat areas
   (pixel equal to its 4 neighbours) or to fully transparent pixels, halved across
   strong edges; opaque pixels never receive alpha error.
10. The quantized image goes through the same lossless reduction and filter/deflate
    search (palette-first ordering, alpha < 255 entries first; images up to 512x512
    also try non-palette color types when smaller). A kept gray ICC profile keeps
    gray output.

**Quality formula** (documented contract):

```
mse     = sum over pixels of (0.60 dR^2 + 1.00 dG^2 + 0.45 dB^2 + 1.00 dA^2) / (N * 2.05)
          (d = difference of premultiplied 0..255 values, undithered nearest-color remap)
PSNR    = 10 * log10(255^2 / mse)
quality = clamp((PSNR - 20) * 4, 0, 100), reported as an integer (floor)
```

So 20 dB -> 0, 45 dB -> 100. `mse` and `quality` describe the palette itself
(undithered remap), as dithering trades MSE for perceived smoothness. For
opaque images `mse` is the weighted per-channel RGB MSE. The MIN/MAX checks use
the integer quality. Typical real photos at 256 colors land at 70-85.

## Performance (measured)

Machine: Apple M5 Pro (18 cores; engine caps itself at 8 threads), macOS 26,
while the machine was busy with other work (load average 12-20), so an idle
machine is faster. Wall-clock `elapsedMs`.

Synthetic `large.png` (3000x2000 RGB, gradients + noise, 15.1 MB input), from `test.sh`:

| Mode | Effort | Time | Output |
| --- | --- | --- | --- |
| optimize | fast | 0.25-0.36 s | 9,599,327 B (minsum, zlib9-rle) |
| optimize | normal | 0.63-0.84 s | 9,599,327 B |
| optimize | extra | 6.1-8.8 s | 9,584,232 B (zopfli-i15) |
| optimize | max | 19-33 s | 9,584,169 B (zopfli-i33..50) |
| optimize | max, `--timeout-hint 4` | 2.3-3.6 s | valid, lossless |
| quantize | fast | 0.57-0.69 s | 2,394,145 B, 256 colors, quality 67 |
| quantize | normal | 1.35-1.6 s | 2,347,443 B, 256 colors, quality 67 |

Time ranges are across repeated runs under varying machine load.

Real photographs (converted to PNG with `sips` for testing only):

| Image | Mode / effort | Time | Result |
| --- | --- | --- | --- |
| 3464x3464 (12 MP) smooth landscape, 12.4 MB | quantize normal | 1.2-1.9 s | 1.80 MB, 140 colors, quality 85 (reached MAX) |
| same | quantize fast | 0.7 s | 1.99 MB |
| same | optimize fast / normal / extra / max | 0.6-1.0 / 1.7-2.8 / 2.4-2.8 / 5.7 s | 9.45 MB (Z_RLE wins; zopfli correctly skipped as too slow on this data) |
| 4096x2160 aerial photo, 8.6 MB | quantize normal | 1.2-1.5 s | 2.84 MB, 256 colors, quality 70 |
| same | optimize fast / normal / extra / max | 0.3 / 2.1-2.7 / 5.3-7.1 / 45 s | 7.31 / 7.05 / 7.05 / 6.93 MB |
| 1440x900 screenshot (63 colors) | optimize fast / normal / extra / max | 0.03 / 0.08 / 2.2 / 8.4 s | 212.7 / 212.7 / 195.7 / 194.1 KB (from 558 KB) |

Peak memory (RSS) on the 12 MP photo: ~160 MB for optimize fast/normal, ~140 MB
for quantize normal, ~260-400 MB for extra/max (zopfli working memory, bounded
by limiting zopfli threads).

## Tests

`bash test.sh` (or `bash test.sh --quick` to skip the slow extra/max timings)
builds the engine, `tests/testtool.cpp` (lodepng-based generator/comparator) and
`tests/imageio_check.swift` (Apple ImageIO decoder check), generates
deterministic images into `/private/tmp/claude-501/dietimage-png-test/in`
(RGB, RGBA, gray, gray+alpha, palette 1/2/4/8, 16-bit (true and reducible),
gray 1/2/4, interlaced, metadata-rich file with iCCP/gAMA/cHRM/sBIT/bKGD/pHYs/
eXIf/tEXt/zTXt/iTXt/tIME/unknown chunk, sRGB file, gray and RGB ICC files, a
bad-CRC ancillary chunk, transparent pixels with random RGB, tRNS key cases,
3000x2000 photo-like image, 1440x900 screenshot, 1x1 / 1000x1 / 1x1000 images,
fully transparent image, APNG, truncated, bad CRC, bad zlib data, non-PNG and
empty files) and checks:

* lossless outputs decode (lodepng, RGBA16) to identical pixels, at every effort;
* expected reductions (16->8 only when exact, gray, palette, tRNS key, ICC
  constraints, bKGD constraints);
* chunk keep/strip/order behaviour, keyword filter, sBIT/bKGD re-encoding, JSON lists;
* exit codes 2/3/4/5, stderr messages and size, no output (and an existing
  output untouched) on failure, no temp files left, SIGTERM handling, inputs
  unchanged;
* quantize: palette <= 256 and <= `--max-colors`, JSON consistency, quality
  range and correlation with an independent PSNR, fewer colors for lower
  targets, exact path, alpha preservation, refusal when MIN cannot be met;
* ImageIO decodes every output (pixel-identical rendering for lossless outputs
  with the same color chunks);
* timings for fast/normal/extra/max on the large image.

Last run: 591 checks passed, 0 failed (the count varies slightly with the
color type chosen for tiny images). The engine was also run under
ASan/UBSan (`build.sh --debug`) over all test images and 300 mutated
(fuzzed) PNGs with no findings (only exit codes 0 and 3).
