/*
 * Part of Diet Image. Original implementation.
 *
 * lzw.h - GIF-flavoured variable-length-code LZW (GIF89a appendix F):
 * LSB-first bit packing, clear/end-of-information codes, code width growth
 * up to 12 bits, 4096-entry dictionary.
 */
#ifndef DIETIMAGE_LZW_H
#define DIETIMAGE_LZW_H

#include "gif_common.h"

enum { LZW_OK = 0, LZW_CORRUPT = 1, LZW_TRUNCATED = 2 };

enum {
    LZW_CLEAR_WHEN_FULL = 0, /* emit a clear code as soon as the table is full */
    LZW_DEFER_CLEAR = 1      /* keep using the frozen table; clear adaptively */
};

typedef struct {
    int policy;
    double ratio;     /* deferred: clear when a window's pixels/code falls below
                         best*ratio; 0 means never clear once full */
    unsigned window;  /* deferred: codes per measurement window (0 = 512) */
} LzwParams;

/* Lossless encoding of `n` palette indices (each < 1<<mcs) as a raw LZW code
 * stream (without GIF sub-block framing), appended to `out`. */
void lzw_encode(const uint8_t *px, size_t n, int mcs, const LzwParams *params, ByteBuf *out);

/* Lossy LZW input. For each pixel i:
 *   pref[i]   preferred (exact) palette index
 *   target[i] wanted ARGB colour, 0 when the pixel must stay transparent
 *   terr[i]   error (squared RGB distance) if the transparent index is emitted
 *             instead (i.e. the pixel beneath is kept), or -1 if that is not
 *             acceptable. For transparent targets this is 0.
 * Any palette index whose colour is within tol2 of the target is acceptable
 * for an opaque target. The chosen index per pixel is written to chosen[i]. */
typedef struct {
    size_t n;
    const uint8_t *pref;
    const uint32_t *target;
    const int32_t *terr;
    const uint32_t *pal;
    int npal;          /* palette entries in use (incl. the transparent slot) */
    int tindex;
    int tol2;
    int search_budget; /* dictionary nodes visited per emitted code */
    uint8_t *chosen;
} LzwLossyInput;

void lzw_encode_lossy(const LzwLossyInput *in, int mcs, ByteBuf *out);

/* Decodes a raw LZW stream into exactly `npix` indices. Returns LZW_OK when
 * all pixels were produced (a missing end code or trailing data is tolerated),
 * LZW_TRUNCATED when the stream ended (or hit an end code) early, and
 * LZW_CORRUPT on an invalid code. mcs must be in 1..8. */
int lzw_decode(const uint8_t *data, size_t len, int mcs, uint8_t *out, size_t npix);

#endif
