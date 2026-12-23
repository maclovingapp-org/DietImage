# dietimage-gif

Part of Diet Image. Original implementation.

A command-line GIF optimizer written in C11 with no dependencies beyond libSystem.
It was implemented from the GIF89a specification and textbook LZW. No code was
taken from gifsicle, giflossy, giflib, ImageMagick or any other GPL/LGPL project.
Every lossless output is decoded again and checked against the input before it is
written.

## Files

| File | Purpose |
|---|---|
| `main.c` | CLI, argument parsing, atomic output, signals, JSON |
| `gif_common.[ch]` | exit codes, checked allocation, byte buffer, colour hash map |
| `lzw.[ch]` | GIF LZW decoder, lossless encoder (clear policies), lossy encoder |
| `gif_decode.[ch]` | GIF87a/89a parser, frame decoding, de-interlacing, resource guards |
| `gif_compose.[ch]` | RGBA compositor with GIF89a disposal semantics |
| `gif_encode.[ch]` | GIF stream writer |
| `gif_optimize.[ch]` | planning, colour tables, candidate encodings, self-verification |
| `build.sh` | standalone build into `/private/tmp/claude-501/dietimage-gif-build/dietimage-gif` |
| `test.sh` | automated test suite (see below) |
| `tests/` | test helpers only. **Do not add these to the Xcode target**, because each one has its own `main` |

The Xcode command-line-tool target needs only the 7 top-level `.c` files and their
headers, built with `-O2` in C11 mode. They compile without warnings under `-Wall -Wextra
-Wpedantic -Wshadow -Wstrict-prototypes -Wmissing-prototypes -Wshorten-64-to-32 -Wcomma
-Wconditional-uninitialized -Wunreachable-code -Wsign-conversion`.

## CLI

```
dietimage-gif --version                 -> "dietimage-gif 1.0.0", exit 0
dietimage-gif --help                    -> usage on stdout, exit 0
dietimage-gif optimize [options] <input.gif> <output.gif>
```

| Option | Meaning |
|---|---|
| `--effort fast\|normal\|extra\|max` | how many alternatives are tried (default `normal`) |
| `--lossy <0-100>` | 0 (default) is strictly lossless. Values above 0 enable lossy LZW |
| `--keep-comments` | keep comment extensions (default: strip) |
| `--keep-app-extensions` | keep XMP, ICC and other application extensions (default: strip). The looping extension is always kept |
| `--keep-interlace` | keep interlaced frames interlaced (default: write them non-interlaced, which does not change any pixel) |
| `--json` | on success, print one JSON line to stdout |

- Options may also be written as `--effort=max` or `--lossy=40`.
- Options may appear before or after the paths.
- `--` ends option parsing.

### Output handling

- The output is written to a temp file `.<name>.imgmin-XXXXXX` in the output's own
  directory and then `rename(2)`d into place. A partial output file never exists.
- The input is never modified. If the output path names the same file as the input,
  the tool exits with code 2.
- SIGINT, SIGTERM and SIGHUP unlink the temp file and exit immediately with status
  `128 + signal`.
- stderr gets one short line (`dietimage-gif: error: ...`), never more than 4 KB.
- Without `--json`, stdout gets a single human-readable summary line.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | success (output written, verified) |
| 1 | internal error (e.g. out of memory) |
| 2 | usage error: bad or missing arguments, output path equals input, input cannot be opened or read |
| 3 | unsupported, corrupt or truncated input, not a GIF, or resource limits exceeded |
| 5 | write failure (cannot create, write or rename the output) |
| 6 | self-verification failed for every candidate (nothing written) |

### JSON (one line, stable keys)

```json
{"engine":"dietimage-gif","mode":"lossless","width":400,"height":300,"frames":60,
 "loopCount":0,"hasLoopExtension":true,"inputBytes":2017764,"outputBytes":207103,
 "globalColors":256,"interlacedInput":false,"meanError":0.0000,"strategy":"framediff+global",
 "effort":"normal","lossy":0,"localColorTables":0,"verified":true,"elapsedMs":286.8,
 "version":"1.0.0"}
```

| Key | Type | Meaning |
|---|---|---|
| `engine` | string | always `"dietimage-gif"` |
| `mode` | string | `"lossless"` or `"lossy"`: what the **written** file is. With `--lossy > 0` a lossless candidate can still win, if it is smaller |
| `width`, `height` | int | logical screen size |
| `frames` | int | number of frames (the same in input and output) |
| `loopCount` | int | NETSCAPE/ANIMEXTS loop count (0 = forever). **-1 when there is no looping extension** |
| `hasLoopExtension` | bool | whether a looping extension is present. It is present in the output exactly when it is present in the input |
| `inputBytes`, `outputBytes` | int | file sizes |
| `globalColors` | int | used entries in the output global colour table (0 means no global table) |
| `interlacedInput` | bool | whether any input frame was interlaced |
| `meanError` | number | mean absolute per-channel RGB error (0-255 scale) over every pixel of every composited frame. It is 0 in lossless mode |
| `strategy` | string | `framediff+global`, `framediff+local`, `framediff+hybrid`, `frames+global`, `frames+local`, `frames+hybrid` or `passthrough` |
| `effort` | string | effort used |
| `lossy` | int | requested lossy level |
| `localColorTables` | int | number of output frames that carry a local colour table |
| `verified` | bool | always `true` (unverified output is never written) |
| `elapsedMs` | number | wall time from start to the output being in place |
| `version` | string | engine version |

The output can occasionally be a few bytes larger than the input. This can happen when
de-interlacing an input whose interlaced row order compressed slightly better (the only
case seen in the tests: +19 bytes). The app should compare `outputBytes` with
`inputBytes` and keep the smaller file.

## How it works

### Parsing (`gif_decode.c`)

- Accepts `GIF87a` and `GIF89a`.
- Handles every block type:
  - image descriptors, with local tables and interlace
  - graphic control extensions (GCEs)
  - comment extensions
  - application extensions, including XMP with its magic trailer (kept byte-exact)
  - plain text extensions: dropped, since no modern decoder renders them. As the
    specification requires, they still consume a pending GCE
  - unknown extensions: dropped
- Sub-block chains are walked strictly.
- Accepted as long as at least one complete frame was decoded:
  - a missing trailer
  - a file that ends inside a trailing extension
  - garbage after complete image data
- Rejected with exit 3:
  - truncation inside an image descriptor, colour table or image data
  - an LZW stream that yields fewer pixels than the frame needs
  - invalid codes
  - a frame with no colour table at all
  - pixel indices outside the colour table (the transparent index is allowed)
  - a zero logical screen
- Resource guards (exit 3):
  - either dimension over 16384
  - canvas over 2^26 pixels
  - a single frame over 2^26 pixels
  - more than 20000 frames
  - `frames x canvas` or the sum of frame areas over 1e9
- Each frame keeps its decoded indices and its raw LZW bytes. Peak RSS for the
  800x600x60 test animation is 89 MB.

### LZW (`lzw.c`)

- Variable-width codes packed LSB-first, with clear and end codes. The minimum code
  size is `max(2, bits(table size))`.
- Code-width growth: the decoder adds an entry after every data code except the first
  one after a clear, and widens when its next free code reaches `1 << width` (up to 12
  bits). The encoder creates the same entries one code earlier, so it widens right
  after creating entry `1 << width`. It also performs this bookkeeping for the final
  string before writing the end code. This is verified against ImageIO and against an
  independent stack-based decoder.
- Clear policies:
  - `CLEAR_WHEN_FULL` (all efforts): a clear code as soon as all 4096 entries exist.
  - Deferred clear (effort `extra`/`max`, which the specification allows): keep coding
    with the frozen table, measure pixels per code in windows, and clear when the rate
    drops below a fraction of the best window. Several ratios are tried, plus "never
    clear". Decoding of never-clearing streams is also tested with `s_deferred_clear.gif`.
- Lossy LZW: see below.

### Colour tables

- Colours are handled as RGB, so unused and duplicate entries disappear, and indices
  are remapped.
- Tables are the smallest power of two (at least 2 entries).
- When all frames' colours (plus a transparent slot if needed) fit in 256 entries,
  a global table is built.
- Every frame is encoded with the global table and with its own minimal local table.
  The engine then picks the cheapest of:
  - all-local (no global table)
  - global with per-frame local overrides (`hybrid`), which becomes plain `global`
    when no frame overrides
- An "opaque" variant without a transparent slot is also tried whenever the slot would
  cost an extra index bit (for example 16 colours plus transparency needing 5 bits).
  Unchanged pixels are then drawn with their own colour.

### Frame-difference optimization (`framediff` strategy)

The frames are replayed with the exact compositor. For each frame `i`, `C_i` is the
displayed canvas. `B_i` is what the viewer sees before frame `i` of the output is drawn:

- `B_0` is a transparent canvas.
- Otherwise `B_i` is `C_{i-1}`, with the previous output frame's rectangle cleared if
  that frame has disposal 2.

The steps are:

1. If `C_i` makes pixels transparent that were opaque in `C_{i-1}`, a later frame cannot
   draw that change. So output frame `i-1` gets disposal 2, and its rectangle is grown
   to cover those pixels. Otherwise it gets disposal 1 (or 0 when it has no GCE).
2. Output frame `i` is cropped to the bounding box of `B_i != C_i`. An unchanged frame
   becomes a 1x1 frame, because frame count and delays must be preserved.
3. Each pixel in the box is classified as:
   - must be transparent (then `B_i` is transparent there too)
   - must be drawn with a given colour
   - unchanged, which can be written as the transparent index or as its own colour
4. Encodings of the unchanged pixels are tried:
   - all transparent
   - own colour only when it continues the previous index's run (`normal` and up)
   - own colour whenever it is in the table (`normal` and up)

   The smallest LZW result wins.

### Other strategies

- `frames`: keeps the input rectangles (clipped to the screen) and disposals, and
  re-encodes pixels, tables and LZW.
- `passthrough`: re-frames the input's own frames, tables and LZW streams, with
  extensions stripped according to the options. It costs nothing to build and acts as a
  floor, so lossless output is not larger than the input except in the de-interlacing
  case above.
- Files with degenerate frames only use `passthrough`, because decoders disagree about
  them. Degenerate means zero width or height, or lying entirely off-screen.

### Metadata rules

These hold for all strategies:

- Frame count, delays and GCE presence per frame are preserved exactly.
- The loop count, and whether a looping extension exists at all, are preserved exactly.
  The loop extension keeps its NETSCAPE2.0 or ANIMEXTS1.0 identifier.
- Canvas size is preserved.
- The aspect-ratio byte is zeroed.
- The background index is remapped to the same colour when it is present in the new
  global table, otherwise it becomes 0. It has no effect on rendering (see below).
- The header is written as GIF87a only when the output needs no extension.

### Candidate selection and self-verification

- Effort `normal` and higher build every candidate up front. `fast` builds `framediff`
  and `passthrough`, and builds the others only if those fail.
- Candidates are verified smallest first. Verification:
  1. decodes the candidate with the engine's own decoder
  2. checks frame count, per-frame delay, GCE presence, loop extension and count
  3. composites input and output side by side and compares every pixel of every frame:
     exact in lossless mode, within the error budget with exact transparency in lossy
     mode
  4. checks the ImageIO transparency-flag rule described below
- The first candidate that verifies is written. If nothing verifies, the lossless
  strategies are tried. If they fail too, the tool exits 6 and writes nothing.

### Lossy mode (`--lossy N`, 1-100)

- Error budget: the RGB Euclidean distance between a written colour and the true
  colour of that pixel is at most `2 + 0.4 x N`:
  - N=20 gives 10
  - N=60 gives 26
  - N=100 gives 42

  The integer form is `tol2 = (20 + 4N)^2 / 100`.
- The encoder keeps the dictionary as a trie. For each string it searches depth-first
  for the **longest** dictionary string whose characters are all acceptable for the
  upcoming pixels. A character is acceptable when it is one of:
  - the exact index
  - another palette colour within the budget
  - the transparent index, where the pixel already on screen is within the budget
- The exact continuation is explored first, so a match is never shorter than the
  lossless one. A per-effort budget of 24, 96, 384 or 1536 alternative branches bounds
  the search. Precomputed neighbour lists make alternative starting indices cheap.
- The speculative KwKwK entry is handled, so at zero tolerance the output is
  byte-identical to the lossless encoder.
- Transparency is never approximated:
  - transparent pixels stay transparent
  - opaque pixels never become transparent. They can only keep an opaque pixel that is
    already on screen and within budget
- Errors do not accumulate. The encoder tracks the actual output canvas, and every
  comparison is made against the true target.
- There is no error diffusion. It would fight the long-match search.
- Lossless candidates compete in the same round, so `--lossy` never produces a larger
  file than lossless mode. `meanError` reports the achieved error.

## Compositing model and Apple ImageIO findings

The engine's compositor and the independent test compositor (`tests/refcheck.c`) use
the model modern decoders use:

- the canvas starts fully transparent (the background colour is not painted)
- transparent-index pixels leave the canvas untouched
- disposal 0/1 leave the frame in place
- disposal 2 clears the frame rectangle to **transparent**
- disposal 3 restores the rectangle to its state before the frame
- disposal values 4-7 behave like 0
- frames are clipped to the logical screen

The test suite compares this model with `CGImageSourceCreateImageAtIndex` on every
fixture. The model matches ImageIO byte for byte, but only with the ImageIO rules below
added (all confirmed by experiment):

1. **Alpha channel depends on transparency flags.** ImageIO returns a composited frame
   with alpha only if frame 0 or that frame itself has a GCE transparency flag. If
   neither does, the transparent canvas pixels come back as opaque black. Examples are
   a partial first frame, or areas cleared by disposal 2.
   - The flag's index does not need to be used by any pixel.
   - The engine preserves these flag semantics. For every frame whose canvas contains
     transparency:
     - if input frame 0 was flagged, output frame 0 is flagged
     - otherwise, frame 0 and each such frame are flagged exactly when the input frame
       was
   - Frames without a flag therefore cannot use the transparent index, and the
     strategies adapt. Verification enforces the rule.
2. **Restore-to-background is transparent.** Disposal 2 clears to transparent, and the
   background colour index is ignored, both for the initial canvas and for disposal 2.
3. **Loop count reporting.** `kCGImagePropertyGIFLoopCount` reports "number of plays",
   not the raw NETSCAPE value:
   - NETSCAPE 0 is reported as 0
   - NETSCAPE 3 is reported as 4
   - no extension is reported as 1

   The engine keeps the raw value, so ImageIO reports the same for input and output.
4. **ANIMEXTS1.0 is ignored by ImageIO** (a file using it reports loop count 1). The
   engine keeps the ANIMEXTS1.0 identifier rather than rewriting it to NETSCAPE2.0,
   which would change ImageIO's answer.
5. **Missing trailer.** For a file without the `0x3B` trailer, ImageIO reports no loop
   count and no delays. The output always has a trailer, so this is the one expected
   metadata difference. The tests waive it for `s_missing_trailer.gif`.
6. **Zero-sized frames.** ImageIO stops decoding at a frame with zero width or height,
   and reports only the frames before it. Such files are only re-framed
   (`passthrough`), so ImageIO shows the same thing for input and output.
7. **Delays.** `DelayTime` clamps delays of 0 and 1 centisecond to 0.1 s, while
   `UnclampedDelayTime` has the raw value. Frames without a GCE report no delay at all.
   This is why the engine never adds a GCE to a frame that had none.
8. ImageIO's own encoder writes a `GIF87a` signature even when the file has extensions.
   That is harmless and was noticed in the fixtures.

## Test suite

`bash test.sh` runs everything, about 60 s. `bash test.sh --quick` skips the
800x600x60, sanitizer, fuzzing and signal tests. The script builds the engine, then
these helpers:

- `tests/gengif.c`: deterministic fixture generator with its own independent GIF writer
  and LZW coder. It has three modes: literal "uncompressed" LZW, greedy LZW, and never
  clearing.
- `tests/refcheck.c`: independent stack-based decoder and compositor with `info`, `raw`
  (optionally applying the ImageIO alpha rule) and `compare` commands.
- `tests/imageio_tool.swift`: ImageIO helper. It compares frame count, `DelayTime`,
  `UnclampedDelayTime`, `LoopCount` and every composited frame, and generates
  ImageIO-encoded fixtures with `CGImageDestination`.
- `tests/lzw_selftest.c`: 1800 LZW round trips covering every clear policy, code sizes
  2-8, and the lossy constraints.
- `tests/mutate.c`: input mutator for fuzzing.

### Fixtures

40 valid fixtures and 9 invalid ones:

- Static images:
  - GIF87a (2 colours, literal LZW) and GIF89a
  - 4 and 16 colours, one with 100-byte sub-blocks
  - a 256-entry global table with 5 colours used
  - duplicate table entries
  - transparency
  - interlaced with an odd height
  - a 1x1 image
  - minimum code size 8 used for a 2-colour image
  - a never-clearing LZW stream
  - a missing trailer
- Animations:
  - each disposal method: 0, 1, 2 (holes become transparent) and 3 (including disposal
    3 on the first frame)
  - a partial first frame with a non-zero background index
  - restore-to-background creating transparency
  - 25 frames of random rectangles, disposals, transparency and local tables
  - a mostly static 200x150x30 animation of full frames
  - loop counts 0, 3 and absent, plus the ANIMEXTS1.0 identifier
  - delays 0, 1, 2, 5, 10, 50, 100 and 1000
  - frames without GCE
  - identical frames
  - an interlaced animation with offsets
  - local tables only
  - 4 frames x 256 unique colours (the union exceeds 256)
  - comments, XMP, an unknown application extension and a plain text extension
  - a frame that extends past the canvas
  - a zero-sized frame
  - a mostly static animation without GCEs
  - 400x300x60 (2 MB)
- ImageIO-encoded:
  - a UI animation with loop 0 and loop 3
  - an alpha sprite
  - a 400x300x60 gradient animation
  - a static image
- Invalid: truncated inside the first frame, mid-file and inside the header;
  not a GIF (PNG); empty; header only; corrupt LZW; short pixel data; bad version.

### Checks

- The reference compositor matches ImageIO on every fixture, with the ImageIO alpha
  rule applied.
- For every valid fixture and every `--effort`:
  - exit 0 and a valid JSON line
  - `refcheck compare` reports identical output
  - `imageio_tool compare` reports identical output
  - the input is not modified
- Lossy 20, 60 and 100: the error budget holds and transparency is exact, checked with
  both refcheck and ImageIO.
- Comment and app-extension stripping and keeping, including payload bytes.
- Loop and ANIMEXTS handling, and the JSON loop fields.
- Default de-interlacing versus `--keep-interlace`.
- GIF87a output.
- Every exit code:
  - 3 for each invalid fixture, with no output created
  - 2 for usage errors and for output == input
  - 5 for a missing directory, a read-only directory, and an output path that is a
    directory
- Atomic replacement and no leftover temp files.
- Timing, with a bound of 2 s at normal effort.
- 800x600x60 speed, peak RSS and correctness.
- An ASan+UBSan sweep over all fixtures.
- 600 mutated inputs under the sanitizers. Every accepted output must verify against
  its input with refcheck.
- SIGTERM and SIGINT during a long run: exit 143 and 130, no output, and no temp file.

**Latest result: 1160 passed, 0 failed.**

## Measured results

Apple Silicon, `-O2`, effort `normal` unless noted. Times are from the JSON
`elapsedMs`.

### Lossless

| Fixture | Input | Output | Saved | ms | Strategy |
|---|---:|---:|---:|---:|---|
| a_large_400x300x60 (greedy LZW, full frames) | 2,017,764 | 207,103 | 89.7% | 287 | framediff+global |
| a_mostly_static 200x150x30 (literal LZW) | 804,225 | 16,777 | 97.9% | 27 | framediff+global |
| a_nogce_static 96x64x6 | 24,945 | 1,600 | 93.6% | 1 | framediff+global |
| a_mixed (random rects, disposals, LCTs) | 45,806 | 21,277 | 53.5% | 3 | frames+local |
| io_large_400x300x60 (ImageIO-encoded) | 66,512 | 65,868 | 1.0% | 38 | framediff+hybrid |
| io_ui_loop0 (ImageIO-encoded) | 4,672 | 4,137 | 11.5% | 3 | framediff+global |
| io_static (ImageIO-encoded) | 900 | 520 | 42.2% | 1 | framediff+local |
| s_oversized_gct (256-entry GCT, 5 used) | 6,919 | 655 | 90.5% | 1 | framediff+local |
| s87_2c (literal LZW) | 1,308 | 186 | 85.8% | 0.4 | framediff+local |
| a_extensions (comments/XMP stripped) | 2,073 | 1,434 | 30.8% | 0.5 | framediff+global |
| a_identical (5 identical frames) | 875 | 303 | 65.4% | 0.4 | framediff+global |
| s_deferred_clear (already optimal) | 18,291 | 18,291 | 0.0% | 3 | passthrough |
| a_interlaced (de-interlaced) | 2,248 | 2,267 | -0.8% | 1 | framediff+global |
| **All 40 fixtures** | 3,055,940 | 398,592 | 87.0% | | |

The large savings on the generated fixtures come from inputs written with naive or
full-frame encoders. Files that already come out of a good encoder (the ImageIO ones)
gain 1-42%.

### Effort on the 400x300x60 animation

| Effort | Output | Time |
|---|---:|---:|
| fast | 225,894 | 76 ms |
| normal | 207,103 | 287 ms |
| extra | 206,306 | 413 ms |
| max | 206,096 | 944 ms |

On the 800x600x60 animation (6,267,060 bytes), normal effort produces 306,013 bytes
in 0.99 s with 89 MB peak RSS. Lossy 60 on the same file gives 192,587 bytes in 2.6 s.

### Lossy

Each cell shows output bytes and `meanError`.

| Fixture | Lossless | lossy 20 | lossy 60 | lossy 100 |
|---|---:|---:|---:|---:|
| a_large_400x300x60 | 207,103 | 165,996 (2.00) | 155,774 (4.47) | 148,103 (7.57) |
| io_large_400x300x60 | 65,868 | 43,843 (1.32) | 30,347 (4.86) | 24,990 (7.74) |
| io_ui_loop0 | 4,137 | 3,842 (0.05) | 3,894 (0.01) | 3,443 (0.30) |
| a_many_colors | 25,610 | 25,563 (0.01) | 24,386 (0.76) | 20,597 (5.33) |
| a_mixed | 21,277 | 21,277 (lossless won) | 21,261 (0.53) | 20,621 (1.58) |

Lossy on 400x300x60 takes about 0.75 s at normal effort.
