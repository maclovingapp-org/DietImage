/*
 * Part of Diet Image. Original implementation.
 *
 * gif_compose.c - RGBA compositor with GIF89a disposal handling.
 */
#include "gif_compose.h"

#include <stdlib.h>
#include <string.h>

void comp_init(Compositor *c, int w, int h)
{
    c->w = w;
    c->h = h;
    c->cv = xcalloc((size_t)w * (size_t)h, sizeof *c->cv);
    c->save = NULL;
    c->pend_disp = 0;
    c->px0 = c->py0 = c->px1 = c->py1 = 0;
}

void comp_free(Compositor *c)
{
    free(c->cv);
    free(c->save);
    c->cv = NULL;
    c->save = NULL;
}

void comp_draw(Compositor *c, const GifFrame *f)
{
    const size_t W = (size_t)c->w;
    const int rw = c->px1 - c->px0;

    if (c->pend_disp == 2) {
        for (int y = c->py0; y < c->py1; y++)
            memset(c->cv + (size_t)y * W + c->px0, 0, (size_t)rw * sizeof *c->cv);
    } else if (c->pend_disp == 3 && rw > 0 && c->save) {
        for (int y = c->py0; y < c->py1; y++)
            memcpy(c->cv + (size_t)y * W + (size_t)c->px0, c->save + (size_t)(y - c->py0) * (size_t)rw,
                   (size_t)rw * sizeof *c->cv);
    }

    int x0 = f->x, y0 = f->y;
    int x1 = f->x + f->w, y1 = f->y + f->h;
    if (x1 > c->w)
        x1 = c->w;
    if (y1 > c->h)
        y1 = c->h;
    if (x0 > x1)
        x0 = x1;
    if (y0 > y1)
        y0 = y1;
    const int cw = x1 - x0;

    if (f->disposal == 3 && cw > 0 && y1 > y0) {
        if (!c->save)
            c->save = xmalloc(W * (size_t)c->h * sizeof *c->save);
        for (int y = y0; y < y1; y++)
            memcpy(c->save + (size_t)(y - y0) * (size_t)cw, c->cv + (size_t)y * W + (size_t)x0, (size_t)cw * sizeof *c->cv);
    }

    const int t = f->transparent;
    for (int y = y0; cw > 0 && y < y1; y++) {
        const uint8_t *src = f->pixels + (size_t)(y - f->y) * (size_t)f->w + (size_t)(x0 - f->x);
        uint32_t *dst = c->cv + (size_t)y * W + x0;
        for (int x = 0; x < cw; x++) {
            int v = src[x];
            if (v == t)
                continue;
            dst[x] = f->palette[v];
        }
    }

    c->pend_disp = (f->disposal == 2 || f->disposal == 3) ? f->disposal : 0;
    c->px0 = x0;
    c->py0 = y0;
    c->px1 = x1;
    c->py1 = y1;
}
