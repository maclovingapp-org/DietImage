# Optimization Pipeline

`OptimizationPipeline.run(_:)` processes one file. The source is never
modified until a validated candidate is committed.

```
lstat + sniff (content) ─▶ inspect (ImageIO, container parsing) ─▶ skip rules
   ─▶ SHA-256 ─▶ known-optimal cache? ─▶ memory reservation ─▶ working copy
   ─▶ format-aware candidate plan ─▶ validate smallest-first ─▶ commit ─▶ re-read from disk
```

## 1. Analysis

* **Sniffing** (`FormatSniffer`) reads the first 4 KB: JPEG/PNG/GIF/WebP/TIFF
  magic numbers, ISO-BMFF `ftyp` brands for AVIF/HEIC, and an XML prolog check
  for SVG. Extensions are only used to pre-filter folder scans and to name
  outputs (`photo.png` that is really a JPEG is saved as `photo.min.jpg`).
* **Inspection** (`ImageInspector`) records dimensions, frames, alpha, depth,
  color model and profile, orientation, progressive/interlaced, loop count and
  frame delays, auxiliary images (HDR gain maps, depth), secondary images after a
  JPEG's EOI (MPF), external references in SVG, and which metadata categories
  are present (`MetadataClassifier`). Nothing is fully decoded.
* **Skip rules:** HEIC/AVIF under a lossless preset (no lossless optimizer),
  HEIC/AVIF sequences, JPEGs with gain maps/secondary images unless removal is
  allowed, SVGs with external references, and format conversion while replacing
  originals.

## 2. Candidate plans

| Format | Candidates (in order) | Notes |
|---|---|---|
| JPEG | `jpegtran` progressive (optimized scans), `jpegtran -revert -optimize` baseline, `cjpeg -quality Q` (lossy only) | Metadata: *keep all* → `-copy all`; *minimal* (all descriptive categories removed) → `-copy icc`/`none` plus a synthesized EXIF block with only orientation (and copyright/artist if kept); *selective* → ImageIO `CGImageDestinationCopyImageSource` with filtered `CGImageMetadata` (scan data verified unchanged) then `jpegtran -copy all`. MPF index removed when secondary images are dropped. Orientation "normalize" uses `-rotate/-flip … -perfect` and falls back to keeping the flag. |
| PNG | `dietimage-png optimize` (color-type/bit-depth reduction, filter search, zlib or Zopfli by effort), optional sRGB-tag variant, `dietimage-png quantize --quality MIN-MAX` (lossy only) | Chunk keep-list derived from the metadata policy; APNG uses a chunk-level filter that keeps frames byte-for-byte. |
| GIF | `dietimage-gif optimize` lossless, plus `--lossy L` when lossy | The engine self-verifies every composited frame before writing. |
| SVG | Structural minify (exact), precision-rounded minify (lossy only) | XML parsed with external entities disabled; DTD entities refused. |
| WebP | `strip` (container metadata), lossless `recode --exact` for lossless stills, lossy `recode` for stills when allowed | Animated WebP is only stripped. |
| HEIC / AVIF | ImageIO re-encode at the preset quality (lossy only) | Gain maps preserved (`kCGImageDestinationPreserveGainMap`); depth/matte auxiliary data copied. |
| TIFF | ImageIO rewrite of every page with LZW, Deflate and PackBits | Lossless only. |
| Conversion | WebP (libwebp), PNG (ImageIO + PNG engine), AVIF/HEIC/JPEG (ImageIO) | Only for Save Beside/Export. |

Effort (Fast / Normal / Extra / Maximum) is passed to the engines; it changes how
many strategies are tried, never the lossless contract.

## 3. Engine execution

`ProcessRunner` launches bundled executables with `Process`:

* arguments are a typed array (never a shell string); the environment is reduced
  to `PATH`, `LANG`, `LC_ALL`;
* `qualityOfService = .utility`;
* stdout/stderr are drained on background threads into bounded buffers (64 KB);
* a timeout (default 10 minutes per engine run) sends SIGTERM, then SIGKILL after
  2 seconds;
* Swift task cancellation sends SIGTERM immediately (measured < 250 ms to return);
* engines write to a temporary sibling and rename, so their outputs are never
  partial.

`EngineRegistry` validates each executable on first use: it must exist at
`Contents/Helpers/<name>`, resolve inside that folder, carry a valid code
signature (`SecStaticCodeCheckValidity`) and pass a `--version` self-test.

## 4. Validation (`CandidateValidator`)

Candidates are sorted by size and validated smallest-first; the first valid one
wins, and the remaining ones are reported as "Another candidate was smaller".

For every candidate:

* the sniffed format must match the promised format; JPEG structure must parse
  to EOI; PNG chunks must have valid CRCs; ImageIO must report a complete image;
* frame count, per-frame delays (±1.5 ms) and loop count must match;
* metadata categories that the policy removes (and that were present) must be
  gone; an embedded color profile must survive unless the verified sRGB
  replacement was chosen; the orientation flag must be kept unless pixels were
  rotated;
* **lossless raster**: every frame is rendered into the same premultiplied RGBA
  bitmap (16-bit when the image has alpha or deep color) in the source's color
  space and must match exactly (tolerance 1/255 only when the candidate uses a
  different but equivalent color representation);
* **lossless JPEG entropy rewrites**: `dietimage-jpegcheck` must report
  bit-identical quantized DCT coefficients, quantization tables and sampling;
  for rotated files the inverse transform is applied first;
* **JPEG XL from JPEG** (conversion, or recompressing a JPEG XL that holds JPEG
  reconstruction data): `dietimage-jxl` rebuilds the JPEG from the new file and
  it must equal the input JPEG byte for byte, so the DCT coefficients are
  unchanged by construction;
* **lossy**: SSIM on luminance (8×8 blocks, computed at a viewing scale — half
  size for images above 512 px, long side ≤ 1024 px) must reach the preset's
  threshold (Balanced 0.98, Smallest 0.95, Custom default 0.96), and mean alpha
  difference must stay ≤ 4/255;
* **SVG**: both documents are rendered with AppKit's SVG renderer; structural
  changes must stay within 2/255 per channel, lossy precision within mean 1.5/255
  and the similarity threshold.

Anything larger than the source is rejected unless the user asked for a format
conversion. If candidates were produced but none was smaller and valid, the item
is **Already optimal** and the source is untouched (and this measured fact is
cached by content hash, settings and engine versions).

## Target file size and output format

With a file-size limit (`OptimizationSettings.targetBytes`), `TargetSizeEngine`
replaces the preset's candidates for images over the limit:

1. The image is rendered upright (EXIF orientation applied, because WebP and
   JPEG XL written from pixels carry no orientation flag) and encoded once in
   the form the encoder reads (PPM for MozJPEG cjpeg, RGBA for libwebp, PNG for
   libjxl and the PNG quantizer).
2. Lossless is tried first where it can win (PNG; WebP or JPEG XL from
   graphics; JPEG to JPEG XL is a lossless transcode). Then the highest quality
   that fits is found by binary search between 30 and 95 (PNG: 32 to 256
   palette colors), about seven encodes. For JPEG the size includes the
   metadata the policy keeps.
3. Only if the lowest quality is still too large are the dimensions reduced:
   the largest size at which a moderate quality (75, PNG 128 colors) fits is
   found (an estimate from the pixel count, then a few bisection steps), and
   step 2 runs again at that size.

The validator still decodes every result, checks the metadata policy and
measures similarity (against the original scaled the same way when resized),
but the similarity threshold doesn't apply: the size is what was asked for.
With several formats (Automatic), the result kept is full size first, then the
highest similarity, then the smallest. Images already under the limit get only
lossless optimization. A color profile is embedded only when the source has a
non-sRGB profile (an sRGB profile costs about 3 KB).

Automatic without a size limit produces the source format's candidates plus
conversions to JPG (no transparency), WebP, JPEG XL and PNG (graphics), and
the normal smallest-valid rule picks one. Format changes never replace
originals; choosing one in the app switches Replace Original to Save Beside.

## 5. Concurrency and resources

* `OptimizationCoordinator` (actor) runs at most `ResourcePolicy.maxConcurrentJobs`
  jobs; the queue store launches the next waiting item in queue order whenever
  a slot frees up.
* `ResourcePolicyCalculator` derives the limit from processor count (≤ 4), Low
  Power Mode (halve), thermal state (fair −1, serious 1, critical pause),
  memory-pressure notifications (warning halve, critical 1), background state
  (−1) and an optional manual limit. `AdaptiveResourceController` listens to
  notifications and a memory-pressure dispatch source — there is no polling.
* `MemoryBudget` (15% of RAM; ~1.2 GB on 8 GB Macs) makes each job reserve its
  estimated peak decode memory before decoding; oversized jobs run one at a time.
* Folder scans are pull-based: the scanner only walks further when the queue
  asks for the next batch of 250 files (backpressure), and at most N scans run at
  once (Settings ▸ Advanced).
