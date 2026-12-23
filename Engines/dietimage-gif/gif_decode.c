/*
 * Part of Diet Image. Original implementation.
 *
 * gif_decode.c - GIF87a/GIF89a block parser and frame decoder.
 *
 * Robustness rules:
 *  - The file must start with "GIF87a" or "GIF89a" and have a non-zero
 *    logical screen.
 *  - A missing trailer, or a file that ends (or contains garbage) after a
 *    complete image or inside a trailing extension, is accepted as long as at
 *    least one complete frame was decoded.
 *  - Truncation inside an image descriptor, colour table or image data, LZW
 *    streams that produce fewer pixels than the frame needs, invalid codes,
 *    frames without any colour table and pixel indices outside the colour
 *    table (other than the transparent index) are rejected.
 *  - A graphic control extension applies to the next graphic rendering
 *    block; plain text extensions are graphic rendering blocks, so they
 *    consume a pending GCE. They are dropped (no modern decoder renders them).
 */
#include "gif_decode.h"
#include "lzw.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static unsigned rd16(const uint8_t *p)
{
    return (unsigned)p[0] | ((unsigned)p[1] << 8);
}

static void load_palette(const uint8_t *p, int n, uint32_t *pal)
{
    for (int i = 0; i < n; i++)
        pal[i] = 0xFF000000u | ((uint32_t)p[3 * i] << 16) | ((uint32_t)p[3 * i + 1] << 8) |
                 (uint32_t)p[3 * i + 2];
}

void gif_interlace_rowmap(int h, int *map)
{
    static const int start[4] = {0, 4, 2, 1};
    static const int step[4] = {8, 8, 4, 2};
    int s = 0;
    for (int pass = 0; pass < 4; pass++)
        for (int r = start[pass]; r < h; r += step[pass])
            map[s++] = r;
}

/* Walks a sub-block chain starting at *pos. Appends payloads to `payload`
 * when non-NULL. Returns 0 when the zero-length terminator was consumed and
 * 1 when the data ended first (everything available is still appended). */
static int read_chain(const uint8_t *b, size_t len, size_t *pos, ByteBuf *payload)
{
    size_t p = *pos;
    for (;;) {
        if (p >= len) {
            *pos = p;
            return 1;
        }
        size_t n = b[p++];
        if (n == 0) {
            *pos = p;
            return 0;
        }
        if (p + n > len) {
            if (payload)
                bb_put(payload, b + p, len - p);
            *pos = len;
            return 1;
        }
        if (payload)
            bb_put(payload, b + p, n);
        p += n;
    }
}

void gif_free(GifFile *g)
{
    for (int i = 0; i < g->nframes; i++) {
        free(g->frames[i].pixels);
        free(g->frames[i].lzw);
    }
    free(g->frames);
    for (int i = 0; i < g->nexts; i++)
        free(g->exts[i].data);
    free(g->exts);
    memset(g, 0, sizeof *g);
    g->loop_count = -1;
}

static void add_ext(GifFile *g, int kind, const uint8_t *p, size_t n)
{
    g->exts = xrealloc(g->exts, (size_t)(g->nexts + 1) * sizeof *g->exts);
    GifExt *e = &g->exts[g->nexts++];
    e->kind = kind;
    e->len = n;
    e->data = xmalloc(n);
    memcpy(e->data, p, n);
}

int gif_decode(const uint8_t *b, size_t len, GifFile *g, char *err, size_t errlen)
{
    ByteBuf tmp;
    bb_init(&tmp);
    int *rowmap = NULL;
    uint8_t *deint = NULL;
    int frames_cap = 0;
    uint64_t work_frames = 0;
    memset(g, 0, sizeof *g);
    g->loop_count = -1;

#define FAIL(msg)                                   \
    do {                                            \
        if (err && errlen)                          \
            snprintf(err, errlen, "%s", (msg));     \
        goto fail;                                  \
    } while (0)

    if (len < 6 || memcmp(b, "GIF", 3) != 0)
        FAIL("not a GIF file");
    if (memcmp(b + 3, "87a", 3) == 0)
        g->version = 87;
    else if (memcmp(b + 3, "89a", 3) == 0)
        g->version = 89;
    else
        FAIL("unsupported GIF version");
    if (len < 13)
        FAIL("truncated GIF header");

    g->width = (int)rd16(b + 6);
    g->height = (int)rd16(b + 8);
    unsigned packed = b[10];
    g->bg_index = b[11];
    g->aspect = b[12];
    if (g->width == 0 || g->height == 0)
        FAIL("zero logical screen size");
    if (g->width > GIF_MAX_DIM || g->height > GIF_MAX_DIM)
        FAIL("image dimensions too large");
    const uint64_t canvas_area = (uint64_t)g->width * (uint64_t)g->height;
    if (canvas_area > GIF_MAX_CANVAS_AREA)
        FAIL("image dimensions too large");

    size_t pos = 13;
    if (packed & 0x80) {
        int n = 2 << (packed & 7);
        if (pos + (size_t)n * 3 > len)
            FAIL("truncated global color table");
        load_palette(b + pos, n, g->gct);
        g->has_gct = 1;
        g->gct_size = n;
        pos += (size_t)n * 3;
    }

    int gce_pending = 0, gce_disp = 0, gce_delay = 0, gce_t = -1;
    int done = 0;

    while (!done) {
        if (pos >= len) {
            g->trailer_missing = 1;
            break;
        }
        uint8_t intro = b[pos];
        if (intro == 0x3B)
            break;

        if (intro == 0x21) {
            size_t start = pos;
            pos++;
            if (pos >= len) {
                if (!g->nframes)
                    FAIL("truncated file");
                g->trailer_missing = 1;
                break;
            }
            uint8_t label = b[pos++];
            int truncated = 0;
            if (label == 0xF9) {
                tmp.len = 0;
                truncated = read_chain(b, len, &pos, &tmp);
                if (!truncated && tmp.len >= 4) {
                    gce_pending = 1;
                    gce_disp = (tmp.data[0] >> 2) & 7;
                    gce_delay = (int)rd16(tmp.data + 1);
                    gce_t = (tmp.data[0] & 1) ? tmp.data[3] : -1;
                }
            } else if (label == 0xFF) {
                size_t q = pos;
                int idx = 0, is_loop_app = 0, loop_found = 0;
                unsigned loop_value = 0;
                int animexts = 0;
                for (;;) {
                    if (q >= len) {
                        truncated = 1;
                        break;
                    }
                    size_t n = b[q++];
                    if (n == 0)
                        break;
                    if (q + n > len) {
                        truncated = 1;
                        break;
                    }
                    if (idx == 0) {
                        if (n == 11 && memcmp(b + q, "NETSCAPE2.0", 11) == 0) {
                            is_loop_app = 1;
                        } else if (n == 11 && memcmp(b + q, "ANIMEXTS1.0", 11) == 0) {
                            is_loop_app = 1;
                            animexts = 1;
                        }
                    } else if (is_loop_app && !loop_found && n >= 3 && b[q] == 1) {
                        loop_found = 1;
                        loop_value = rd16(b + q + 1);
                    }
                    idx++;
                    q += n;
                }
                pos = truncated ? len : q;
                if (!truncated) {
                    if (is_loop_app && loop_found) {
                        if (!g->has_loop) {
                            g->has_loop = 1;
                            g->loop_count = (int)loop_value;
                            g->loop_animexts = animexts;
                        }
                    } else {
                        add_ext(g, GIF_EXT_APP, b + start, pos - start);
                    }
                }
            } else if (label == 0xFE) {
                truncated = read_chain(b, len, &pos, NULL);
                if (!truncated)
                    add_ext(g, GIF_EXT_COMMENT, b + start, pos - start);
            } else if (label == 0x01) {
                truncated = read_chain(b, len, &pos, NULL);
                gce_pending = 0;
                g->plain_text_blocks++;
            } else {
                truncated = read_chain(b, len, &pos, NULL);
                g->unknown_ext_blocks++;
            }
            if (truncated) {
                if (!g->nframes)
                    FAIL("truncated file");
                g->trailer_missing = 1;
                break;
            }
            continue;
        }

        if (intro == 0x2C) {
            pos++;
            if (pos + 9 > len)
                FAIL("truncated image descriptor");
            GifFrame fr;
            memset(&fr, 0, sizeof fr);
            fr.x = (int)rd16(b + pos);
            fr.y = (int)rd16(b + pos + 2);
            fr.w = (int)rd16(b + pos + 4);
            fr.h = (int)rd16(b + pos + 6);
            unsigned ip = b[pos + 8];
            pos += 9;
            fr.interlaced = (ip & 0x40) ? 1 : 0;
            if (ip & 0x80) {
                int n = 2 << (ip & 7);
                if (pos + (size_t)n * 3 > len)
                    FAIL("truncated local color table");
                load_palette(b + pos, n, fr.palette);
                fr.has_local = 1;
                fr.local_size = n;
                fr.ncolors = n;
                pos += (size_t)n * 3;
            } else if (g->has_gct) {
                memcpy(fr.palette, g->gct, sizeof fr.palette);
                fr.ncolors = g->gct_size;
            } else {
                FAIL("frame has no color table");
            }
            if (pos >= len)
                FAIL("truncated image data");
            fr.min_code_size = b[pos++];
            if (fr.min_code_size < 1 || fr.min_code_size > 8)
                FAIL("invalid LZW minimum code size");

            if (g->nframes >= GIF_MAX_FRAMES)
                FAIL("too many frames");
            const uint64_t farea = (uint64_t)fr.w * (uint64_t)fr.h;
            if (farea > GIF_MAX_FRAME_AREA)
                FAIL("frame dimensions too large");
            work_frames += farea;
            if (work_frames > GIF_MAX_WORK || (uint64_t)(g->nframes + 1) * canvas_area > GIF_MAX_WORK)
                FAIL("animation too large");

            tmp.len = 0;
            int chain_truncated = read_chain(b, len, &pos, &tmp);

            fr.has_gce = gce_pending;
            fr.disposal = gce_pending ? gce_disp : 0;
            fr.delay = gce_pending ? gce_delay : 0;
            fr.transparent = gce_pending ? gce_t : -1;
            gce_pending = 0;

            fr.pixels = xmalloc((size_t)farea);
            int rc = lzw_decode(tmp.data, tmp.len, fr.min_code_size, fr.pixels, (size_t)farea);
            if (rc != LZW_OK) {
                free(fr.pixels);
                if (rc == LZW_CORRUPT)
                    FAIL("corrupt LZW image data");
                FAIL("truncated image data");
            }
            if (fr.interlaced && fr.h > 1 && fr.w > 0) {
                rowmap = xrealloc(rowmap, (size_t)fr.h * sizeof *rowmap);
                deint = xrealloc(deint, (size_t)farea);
                gif_interlace_rowmap(fr.h, rowmap);
                for (int s = 0; s < fr.h; s++)
                    memcpy(deint + (size_t)rowmap[s] * (size_t)fr.w, fr.pixels + (size_t)s * (size_t)fr.w, (size_t)fr.w);
                memcpy(fr.pixels, deint, (size_t)farea);
            }
            for (size_t i = 0; i < (size_t)farea; i++) {
                int v = fr.pixels[i];
                if (v >= fr.ncolors && v != fr.transparent) {
                    free(fr.pixels);
                    FAIL("pixel index outside color table");
                }
            }
            fr.lzw = xmalloc(tmp.len);
            fr.lzw_len = tmp.len;
            if (tmp.len)
                memcpy(fr.lzw, tmp.data, tmp.len);
            if (fr.interlaced)
                g->any_interlaced = 1;
            if (g->nframes == frames_cap) {
                frames_cap = frames_cap ? frames_cap * 2 : 16;
                g->frames = xrealloc(g->frames, (size_t)frames_cap * sizeof *g->frames);
            }
            g->frames[g->nframes++] = fr;
            if (chain_truncated) {
                g->trailer_missing = 1;
                done = 1;
            }
            continue;
        }

        /* Unknown block introducer. */
        if (!g->nframes)
            FAIL("unexpected data in GIF stream");
        g->trailer_missing = 1;
        break;
    }

    if (g->nframes == 0)
        FAIL("GIF contains no image data");

    bb_free(&tmp);
    free(rowmap);
    free(deint);
    return 0;

fail:
#undef FAIL
    bb_free(&tmp);
    free(rowmap);
    free(deint);
    gif_free(g);
    return IMGMIN_EXIT_CORRUPT;
}
