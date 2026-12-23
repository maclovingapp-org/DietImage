/*
 * Part of Diet Image. Original implementation.
 *
 * gif_decode.h - GIF87a/GIF89a parser. Produces the logical screen, colour
 * tables, per-frame control data and fully decoded (de-interlaced) indices.
 */
#ifndef DIETIMAGE_GIF_DECODE_H
#define DIETIMAGE_GIF_DECODE_H

#include "gif_common.h"

/* Resource guards (inputs beyond these are rejected with exit code 3). */
#define GIF_MAX_DIM 16384
#define GIF_MAX_CANVAS_AREA (1ull << 26)   /* 67M pixels */
#define GIF_MAX_FRAME_AREA (1ull << 26)
#define GIF_MAX_FRAMES 20000
#define GIF_MAX_WORK 1000000000ull         /* frames * canvas area, and sum of frame areas */

typedef struct {
    int x, y, w, h;         /* image descriptor (may extend beyond the canvas) */
    int interlaced;
    int has_gce;            /* a graphic control extension applied to this frame */
    int disposal;           /* raw disposal method 0..7 (0 if no GCE) */
    int delay;              /* centiseconds (0 if no GCE) */
    int transparent;        /* transparent index or -1 */
    int has_local;
    int local_size;         /* number of entries in the local colour table */
    int ncolors;            /* entries in the effective colour table */
    int min_code_size;
    uint32_t palette[256];  /* effective colour table as opaque ARGB */
    uint8_t *pixels;        /* w*h indices in display row order */
    uint8_t *lzw;           /* the frame's raw LZW code stream (sub-block payloads) */
    size_t lzw_len;
} GifFrame;

enum { GIF_EXT_COMMENT = 1, GIF_EXT_APP = 2 };

typedef struct {
    int kind;
    uint8_t *data;          /* complete raw block: 0x21, label, sub-blocks, terminator */
    size_t len;
} GifExt;

typedef struct {
    int version;            /* 87 or 89 */
    int width, height;
    int has_gct;
    int gct_size;
    uint32_t gct[256];
    int bg_index;
    int aspect;
    int has_loop;           /* NETSCAPE2.0 / ANIMEXTS1.0 looping extension present */
    int loop_count;         /* 0 = infinite; -1 when absent */
    int loop_animexts;
    GifFrame *frames;
    int nframes;
    GifExt *exts;           /* comments and non-loop application extensions */
    int nexts;
    int any_interlaced;
    int trailer_missing;
    int plain_text_blocks;  /* dropped; they consume a pending GCE */
    int unknown_ext_blocks; /* dropped */
} GifFile;

/* Returns 0 on success or IMGMIN_EXIT_CORRUPT with a short message in err. */
int gif_decode(const uint8_t *buf, size_t len, GifFile *g, char *err, size_t errlen);
void gif_free(GifFile *g);

/* map[stream_row] = display row for an interlaced image of height h. */
void gif_interlace_rowmap(int h, int *map);

#endif
