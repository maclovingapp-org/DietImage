/*
 * Part of Diet Image. Original implementation.
 *
 * gif_common.h - shared helpers for the dietimage-gif engine: exit codes,
 * checked allocation, a growable byte buffer and a small colour hash map.
 */
#ifndef DIETIMAGE_GIF_COMMON_H
#define DIETIMAGE_GIF_COMMON_H

#include <stddef.h>
#include <stdint.h>

#define IMGMIN_VERSION "1.0.0"

enum {
    IMGMIN_EXIT_OK = 0,
    IMGMIN_EXIT_INTERNAL = 1,
    IMGMIN_EXIT_USAGE = 2,
    IMGMIN_EXIT_CORRUPT = 3,
    IMGMIN_EXIT_WRITE = 5,
    IMGMIN_EXIT_VERIFY = 6
};

/* Allocation helpers: on failure they run the OOM hook, print a short
 * message and terminate the process with exit code 1. */
void imgmin_set_oom_hook(void (*hook)(void));
void *xmalloc(size_t n);
void *xcalloc(size_t n, size_t size);
void *xrealloc(void *p, size_t n);

/* Growable byte buffer. */
typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
} ByteBuf;

void bb_init(ByteBuf *b);
void bb_free(ByteBuf *b);
void bb_grow(ByteBuf *b, size_t extra);
void bb_put(ByteBuf *b, const void *src, size_t n);
void bb_put_le16(ByteBuf *b, unsigned v);

static inline void bb_putc(ByteBuf *b, uint8_t c)
{
    if (b->len == b->cap)
        bb_grow(b, 1);
    b->data[b->len++] = c;
}

/* Open-addressing hash map from a non-zero 32-bit key (an opaque ARGB colour)
 * to an int32 value. Key 0 is reserved as the empty marker. */
typedef struct {
    uint32_t *keys;
    int32_t *vals;
    uint32_t cap;
    uint32_t count;
} ColorMap;

void cm_init(ColorMap *m, uint32_t expected);
void cm_free(ColorMap *m);
void cm_clear(ColorMap *m);
int32_t cm_get(const ColorMap *m, uint32_t key);   /* -1 when absent */
int cm_put(ColorMap *m, uint32_t key, int32_t val); /* 1 inserted, 0 existed */

/* Squared Euclidean RGB distance between two ARGB values (alpha ignored). */
static inline int rgb_dist2(uint32_t a, uint32_t b)
{
    int dr = (int)((a >> 16) & 0xFF) - (int)((b >> 16) & 0xFF);
    int dg = (int)((a >> 8) & 0xFF) - (int)((b >> 8) & 0xFF);
    int db = (int)(a & 0xFF) - (int)(b & 0xFF);
    return dr * dr + dg * dg + db * db;
}

/* Smallest b >= 1 such that (1 << b) >= n. */
int bits_for_count(int n);

#endif
