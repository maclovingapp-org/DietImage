# Format Capabilities

This table is generated from `FormatCapability.all` (the same data that drives the
in-app labels) with `dietimage formats`. A unit test (`CapabilityTests`)
fails if this document and the app disagree.

| Format | Lossless | Lossy | Animation | Alpha | Wide gamut | Selective metadata | Convert to | Safe replace |
|---|---|---|---|---|---|---|---|---|
| JPEG | Yes | Yes | n/a | n/a | Yes | Yes | WebP, AVIF, HEIC, PNG, JPEG XL | Yes |
| PNG | Yes | Yes | Limited | Yes | Yes | Yes | WebP, AVIF, HEIC, JPEG, JPEG XL | Yes |
| GIF | Yes | Yes | Yes | Limited | n/a | Limited | PNG, WebP, JPEG XL, JPEG | Yes |
| SVG | Yes | Limited | Limited | Yes | Limited | Yes | No | Yes |
| WebP | Yes | Limited | Yes | Yes | Yes | Limited | JPEG, PNG, JPEG XL | Yes |
| AVIF | No | Limited | No | Yes | Yes | Limited | JPEG, PNG, WebP, JPEG XL | Yes |
| HEIC | No | Limited | No | Yes | Yes | Limited | JPEG, PNG, WebP, JPEG XL | Yes |
| TIFF | Yes | No | Limited | Yes | Yes | Yes | PNG, WebP, AVIF, HEIC, JPEG, JPEG XL | Yes |
| JPEG XL | Yes | Yes | No | Yes | Yes | Limited | JPEG, PNG, WebP | Yes |

"Limited" and "No" entries carry an explanation in the app. They are summarized here:

| Format | Notes |
|---|---|
| JPEG | Lossless mode rewrites entropy coding only (optimized Huffman tables, progressive scan optimization). The contract is verified as **bit-identical DCT coefficients and quantization tables** with `dietimage-jpegcheck`. Apple's decoder may render a baseline and a progressive file with identical coefficients with small upsampling differences; that is decoder behavior, not data loss. Files carrying HDR gain maps or appended secondary images (MPF) are skipped unless "Remove HDR gain maps and extra images" is enabled. CMYK JPEGs are only optimized losslessly. |
| PNG | Lossless output is verified pixel-identical (premultiplied, 16-bit comparison). Color chunks (iCCP, sRGB, gAMA, cHRM, cICP, mDCv, cLLi, sBIT) are always kept; a standard sRGB profile is replaced by the 1-byte sRGB chunk only when "Remove redundant sRGB profiles" is chosen and rendering is verified. Animated PNG keeps every frame byte-for-byte; only metadata chunks are removed. Lossy mode uses Diet Image's own palette quantizer. |
| GIF | Lossless optimization re-encodes LZW, shrinks color tables and crops unchanged animation regions; every composited frame, delay and loop count is verified. Lossy mode uses a lossy LZW match with exact transparency. Comments and application extensions (XMP) are kept or removed as a group. |
| SVG | Structural minification (comments, editor namespaces, metadata, whitespace, number and color shortening) is rendering-verified. Lossy mode rounds coordinates to the chosen precision and must pass the similarity threshold. SVGs that reference external files/URLs, declare XML entities, or are malformed are not modified. Paths with arc commands are kept verbatim. |
| WebP | Metadata (EXIF/XMP) is removed as whole chunks; ICC profiles are kept. Lossless still images are recompressed with libwebp's lossless encoder (`exact` mode, pixel-verified). Lossy recompression is opt-in and for still images only; animated WebP is never re-encoded. |
| AVIF | No lossless recompressor exists in public macOS APIs or bundled engines, so Lossless skips AVIF. Balanced/Smallest re-encode still images with ImageIO; image sequences are skipped. |
| HEIC | As AVIF. HDR gain maps are preserved via `kCGImageDestinationPreserveGainMap` and depth/matte auxiliary images are copied. |
| TIFF | Every page is recompressed with LZW, Deflate or PackBits and verified pixel-identical. No lossy TIFF compression is applied. |
| JPEG XL | Lossless recompression with libjxl 0.12.0 (`dietimage-jxl`). A JPEG XL that holds JPEG reconstruction data is re-transcoded from the rebuilt JPEG, and the new file must rebuild that JPEG byte for byte; other files are re-encoded losslessly and verified pixel-identical. Lossy re-encoding (Butteraugli distance from the quality setting) is opt-in and must pass the similarity threshold. Converting a JPEG to JPEG XL is a lossless transcode (typically about 20% smaller) that is verified by rebuilding the JPEG; metadata is filtered by the policy before transcoding. Other formats convert through a lossless intermediate. Animated files and files with extra channels (depth, spot colors) are skipped. Exif and XMP boxes are kept only when the policy keeps all metadata. macOS reads JPEG XL natively, but older systems and some apps may not. |

## Conversion

Conversion is only offered with **Save Beside** or **Export to Folder**, so originals always keep
their format. Conversion to AVIF, HEIC and JPEG is lossy by nature; conversion to WebP is lossless unless a lossy preset is active; conversion to PNG is lossless.
A converted file is kept even if it is larger, because the user explicitly requested the format.

## Lossless contract summary

| Format | What "lossless" is verified against |
|---|---|
| JPEG (entropy rewrite) | Identical quantized DCT coefficients, quantization tables, sampling and dimensions |
| JPEG (pixel rotation) | Pixel comparison after applying the original orientation |
| PNG, TIFF, WebP (lossless), GIF | Decoded pixels identical (GIF: every composited frame), frame count, timing and loop count |
| SVG | Rendered output identical within 2/255 per channel (anti-aliasing tolerance) |
