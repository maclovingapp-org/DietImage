/*
 * Part of Diet Image. Original implementation.
 *
 * gif_optimize.c - the optimisation pipeline.
 *
 * Three output structures ("strategies") are produced from the input:
 *
 *  framediff   Re-derives every output frame from the exactly composited
 *              input canvases. Output frame i is cropped to the bounding box
 *              of the pixels that differ from what the viewer sees before
 *              frame i. Output disposals are 1 (leave in place) except when
 *              the next canvas makes previously opaque pixels transparent
 *              again; then the frame gets disposal 2 and its rectangle is
 *              grown to cover those pixels. Unchanged pixels inside the
 *              rectangle may be written as the transparent index to lengthen
 *              LZW runs.
 *  frames      Keeps the input frame rectangles and disposals and only
 *              re-encodes pixels, colour tables and LZW data.
 *  passthrough The input's own frames, tables and LZW streams re-framed
 *              (extensions stripped per options): a floor so lossless output
 *              is never larger than necessary.
 *
 * For each strategy every frame is turned into "keys" (one uint32 per pixel
 * of the output rectangle):
 *    0x00000000        must be transparent (transparent index)
 *    0x01RRGGBB        unchanged opaque pixel: may be transparent index or colour
 *    0xFFRRGGBB        must be drawn with this colour
 * Colour tables are then built from the key statistics (global table from the
 * union when it fits in 256 entries, per-frame local tables otherwise), each
 * frame is LZW-encoded with the alternatives allowed by the effort level, the
 * cheapest combination (global / local / hybrid) is assembled, and the result
 * is verified by decoding it again and comparing every composited frame with
 * the input.
 */
#include "gif_optimize.h"
#include "gif_compose.h"
#include "gif_encode.h"
#include "lzw.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { KIND_FRAMEDIFF = 0, KIND_FRAMES = 1, KIND_PASSTHROUGH = 2 };
enum { UNCH_AS_T = 0, UNCH_RUNS = 1, UNCH_COLOR = 2 };

/* Transparency-flag requirement per output frame (see compute_treq). */
enum { TF_FREE = 0, TF_ON = 1, TF_OFF = 2 };

#define KEY_T 0u
#define KEY_UNCH_TAG 0x01000000u

typedef struct {
    int x, y, w, h;
    int disp;
} PFrame;

typedef struct {
    int x0, y0, x1, y1; /* half-open */
} Box;

typedef struct {
    const GifFile *g;
    const OptOptions *o;
    int W, H;
    size_t area;
    int n;
    int tol2;
    uint32_t *keys;
    uint8_t *idx;
    uint8_t *pref;
    uint32_t *target;
    int32_t *terr;
    uint8_t *chosen_g;
    uint8_t *chosen_l;
    uint8_t *chosen_tmp;
    int *rowmap;
    int *ident;
    uint8_t *treq; /* TF_* per frame */
    int force_passthrough;
} Ctx;

int gif_lossy_tol2(int level)
{
    if (level <= 0)
        return 0;
    if (level > 100)
        level = 100;
    int t10 = 20 + 4 * level; /* tolerance = 2 + 0.4 * level (RGB distance) */
    return t10 * t10 / 100;
}

/* ------------------------------------------------------------------ */
/* Canvas helpers                                                      */

static int bbox_diff(const uint32_t *a, const uint32_t *b, int W, int H, Box *bx)
{
    int found = 0;
    bx->x0 = W;
    bx->y0 = H;
    bx->x1 = 0;
    bx->y1 = 0;
    for (int y = 0; y < H; y++) {
        const uint32_t *ra = a + (size_t)y * (size_t)W;
        const uint32_t *rb = b + (size_t)y * (size_t)W;
        int l = 0;
        while (l < W && ra[l] == rb[l])
            l++;
        if (l == W)
            continue;
        int r = W - 1;
        while (r > l && ra[r] == rb[r])
            r--;
        if (!found) {
            bx->y0 = y;
            found = 1;
        }
        bx->y1 = y + 1;
        if (l < bx->x0)
            bx->x0 = l;
        if (r + 1 > bx->x1)
            bx->x1 = r + 1;
    }
    return found;
}

/* Pixels that are opaque in prev but transparent in cur. */
static int bbox_uncover(const uint32_t *prev, const uint32_t *cur, int W, int H, Box *bx)
{
    int found = 0;
    bx->x0 = W;
    bx->y0 = H;
    bx->x1 = 0;
    bx->y1 = 0;
    for (int y = 0; y < H; y++) {
        const uint32_t *rp = prev + (size_t)y * (size_t)W;
        const uint32_t *rc = cur + (size_t)y * (size_t)W;
        for (int x = 0; x < W; x++) {
            if (rp[x] && !rc[x]) {
                if (!found) {
                    bx->y0 = y;
                    found = 1;
                }
                bx->y1 = y + 1;
                if (x < bx->x0)
                    bx->x0 = x;
                if (x + 1 > bx->x1)
                    bx->x1 = x + 1;
            }
        }
    }
    return found;
}

static void clear_rect(uint32_t *cv, int W, const PFrame *f)
{
    for (int y = f->y; y < f->y + f->h; y++)
        memset(cv + (size_t)y * (size_t)W + (size_t)f->x, 0, (size_t)f->w * sizeof *cv);
}

/* ------------------------------------------------------------------ */
/* Planning                                                            */

static void plan_framediff(Ctx *cx, PFrame *pf)
{
    const int W = cx->W, H = cx->H;
    const size_t bytes = cx->area * sizeof(uint32_t);
    Compositor comp;
    comp_init(&comp, W, H);
    uint32_t *prev = xcalloc(cx->area, sizeof *prev);
    uint32_t *base = xcalloc(cx->area, sizeof *base);

    for (int i = 0; i < cx->n; i++) {
        comp_draw(&comp, &cx->g->frames[i]);
        const uint32_t *cur = comp.cv;
        if (i == 0) {
            memset(base, 0, bytes);
        } else {
            Box nb;
            memcpy(base, prev, bytes);
            if (bbox_uncover(prev, cur, W, H, &nb)) {
                PFrame *q = &pf[i - 1];
                int x0 = q->x < nb.x0 ? q->x : nb.x0;
                int y0 = q->y < nb.y0 ? q->y : nb.y0;
                int x1 = q->x + q->w > nb.x1 ? q->x + q->w : nb.x1;
                int y1 = q->y + q->h > nb.y1 ? q->y + q->h : nb.y1;
                q->x = x0;
                q->y = y0;
                q->w = x1 - x0;
                q->h = y1 - y0;
                q->disp = 2;
                clear_rect(base, W, q);
            } else {
                pf[i - 1].disp = 1;
            }
        }
        Box d;
        if (bbox_diff(base, cur, W, H, &d)) {
            pf[i].x = d.x0;
            pf[i].y = d.y0;
            pf[i].w = d.x1 - d.x0;
            pf[i].h = d.y1 - d.y0;
        } else {
            pf[i].x = 0;
            pf[i].y = 0;
            pf[i].w = 1;
            pf[i].h = 1;
        }
        pf[i].disp = 1;
        memcpy(prev, cur, bytes);
    }
    comp_free(&comp);
    free(prev);
    free(base);
}

static void plan_frames(Ctx *cx, PFrame *pf)
{
    for (int i = 0; i < cx->n; i++) {
        const GifFrame *gf = &cx->g->frames[i];
        int x1 = gf->x + gf->w, y1 = gf->y + gf->h;
        if (x1 > cx->W)
            x1 = cx->W;
        if (y1 > cx->H)
            y1 = cx->H;
        if (gf->x >= x1 || gf->y >= y1) {
            pf[i].x = pf[i].y = pf[i].w = pf[i].h = 0;
        } else {
            pf[i].x = gf->x;
            pf[i].y = gf->y;
            pf[i].w = x1 - gf->x;
            pf[i].h = y1 - gf->y;
        }
        pf[i].disp = gf->disposal;
    }
}

/* Apple ImageIO returns a composited frame with an alpha channel only when
 * frame 0 or that frame itself carries a GCE transparency flag; otherwise
 * transparent canvas pixels come back as opaque black. Browsers ignore the
 * flag. To render identically everywhere, the output keeps the flag semantics
 * of every frame whose composited canvas contains transparent pixels:
 *   - input frame 0 flagged: output frame 0 must be flagged (others free);
 *   - otherwise: frame 0 must be unflagged, and each frame with a transparent
 *     canvas must be flagged exactly when the input frame was.
 * Frames whose canvas is fully opaque are unconstrained. */
static void compute_treq(Ctx *cx)
{
    const GifFile *g = cx->g;
    Compositor comp;
    comp_init(&comp, cx->W, cx->H);
    int any = 0;
    for (int i = 0; i < cx->n; i++) {
        cx->treq[i] = TF_FREE;
        comp_draw(&comp, &g->frames[i]);
        int has_t = 0;
        for (size_t p = 0; p < cx->area; p++) {
            if (!comp.cv[p]) {
                has_t = 1;
                break;
            }
        }
        if (has_t) {
            any = 1;
            if (g->frames[0].transparent < 0)
                cx->treq[i] = g->frames[i].transparent >= 0 ? TF_ON : TF_OFF;
        }
    }
    comp_free(&comp);
    if (any)
        cx->treq[0] = g->frames[0].transparent >= 0 ? TF_ON : TF_OFF;
    /* ImageIO reports no delay for a frame without a graphic control
     * extension, so such frames never gain one: no transparency flag. */
    for (int i = 0; i < cx->n; i++)
        if (!g->frames[i].has_gce)
            cx->treq[i] = TF_OFF;
}

static int imageio_alpha(const GifFile *g, int i)
{
    return g->frames[0].transparent >= 0 || g->frames[i].transparent >= 0;
}

/* ------------------------------------------------------------------ */
/* Key generation                                                      */

typedef struct {
    Ctx *cx;
    int kind;
    const PFrame *pf;
    Compositor comp;
    uint32_t *prev;
    uint32_t *base;
} KeySrc;

static void ks_begin(KeySrc *ks, Ctx *cx, int kind, const PFrame *pf)
{
    ks->cx = cx;
    ks->kind = kind;
    ks->pf = pf;
    ks->prev = NULL;
    ks->base = NULL;
    if (kind == KIND_FRAMEDIFF) {
        comp_init(&ks->comp, cx->W, cx->H);
        ks->prev = xcalloc(cx->area, sizeof *ks->prev);
        ks->base = xcalloc(cx->area, sizeof *ks->base);
    }
}

static void ks_end(KeySrc *ks)
{
    if (ks->kind == KIND_FRAMEDIFF) {
        comp_free(&ks->comp);
        free(ks->prev);
        free(ks->base);
    }
}

/* Fills cx->keys for frame i. Returns -1 on an internal inconsistency. */
static int ks_frame(KeySrc *ks, int i)
{
    Ctx *cx = ks->cx;
    const PFrame *f = &ks->pf[i];
    uint32_t *keys = cx->keys;
    size_t k = 0;

    if (ks->kind == KIND_FRAMES) {
        const GifFrame *gf = &cx->g->frames[i];
        for (int yy = 0; yy < f->h; yy++) {
            const uint8_t *src = gf->pixels + (size_t)(f->y - gf->y + yy) * (size_t)gf->w + (size_t)(f->x - gf->x);
            for (int xx = 0; xx < f->w; xx++) {
                int v = src[xx];
                keys[k++] = (v == gf->transparent) ? KEY_T : gf->palette[v];
            }
        }
        return 0;
    }

    const size_t bytes = cx->area * sizeof(uint32_t);
    comp_draw(&ks->comp, &cx->g->frames[i]);
    const uint32_t *cur = ks->comp.cv;
    if (i == 0) {
        memset(ks->base, 0, bytes);
    } else {
        memcpy(ks->base, ks->prev, bytes);
        if (ks->pf[i - 1].disp == 2)
            clear_rect(ks->base, cx->W, &ks->pf[i - 1]);
    }
    int bad = 0;
    for (int yy = 0; yy < f->h; yy++) {
        const size_t row = (size_t)(f->y + yy) * (size_t)cx->W + (size_t)f->x;
        const uint32_t *cr = cur + row;
        const uint32_t *br = ks->base + row;
        for (int xx = 0; xx < f->w; xx++) {
            uint32_t c = cr[xx], b = br[xx];
            if (c == 0) {
                if (b != 0)
                    bad = 1;
                keys[k++] = KEY_T;
            } else if (c == b) {
                keys[k++] = KEY_UNCH_TAG | (c & 0xFFFFFFu);
            } else {
                keys[k++] = c;
            }
        }
    }
    memcpy(ks->prev, cur, bytes);
    return bad ? -1 : 0;
}

/* ------------------------------------------------------------------ */
/* Colour statistics and tables                                        */

typedef struct {
    uint32_t *must;
    int nmust;
    uint32_t *unch;
    int nunch;
    int has00;
    int has01;
    int req; /* TF_* transparency-flag requirement of the output frame */
} FStats;

static void push_color(uint32_t **arr, int *n, int *cap, uint32_t c)
{
    if (*n == *cap) {
        *cap = *cap ? *cap * 2 : 64;
        *arr = xrealloc(*arr, (size_t)*cap * sizeof **arr);
    }
    (*arr)[(*n)++] = c;
}

static void compute_stats(const uint32_t *keys, size_t n, ColorMap *mm, ColorMap *um, FStats *st)
{
    const int off = st->req == TF_OFF;
    int capm = 0, capu = 0;
    cm_clear(mm);
    cm_clear(um);
    for (size_t i = 0; i < n; i++) {
        uint32_t key = keys[i];
        if (i && key == keys[i - 1])
            continue;
        unsigned kind = key >> 24;
        if (kind == 0) {
            st->has00 = 1;
        } else if (kind == 0xFF) {
            if (cm_put(mm, key, 0))
                push_color(&st->must, &st->nmust, &capm, key);
        } else if (off) {
            /* the frame may not use the transparent index: draw unchanged pixels */
            uint32_t col = key | 0xFF000000u;
            if (cm_put(mm, col, 0))
                push_color(&st->must, &st->nmust, &capm, col);
        } else {
            uint32_t col = key | 0xFF000000u;
            st->has01 = 1;
            if (cm_put(um, col, 0))
                push_color(&st->unch, &st->nunch, &capu, col);
        }
    }
}

typedef struct {
    int count;  /* opaque colours */
    int tindex; /* -1 or == count */
    int bits;
    uint32_t colors[256];
    ColorMap map;
} Palette;

static void pal_init(Palette *p)
{
    p->count = 0;
    p->tindex = -1;
    p->bits = 1;
    cm_init(&p->map, 256);
}

static void pal_free(Palette *p)
{
    cm_free(&p->map);
}

static int pal_add(Palette *p, uint32_t c)
{
    if (cm_get(&p->map, c) >= 0)
        return 0;
    if (p->count >= 256)
        return -1;
    cm_put(&p->map, c, p->count);
    p->colors[p->count++] = c;
    return 1;
}

static void pal_finish(Palette *p, int with_t)
{
    int total = p->count + (with_t ? 1 : 0);
    p->bits = bits_for_count(total);
    p->tindex = with_t ? p->count : -1;
    for (int i = p->count; i < (1 << p->bits); i++)
        p->colors[i] = 0xFF000000u;
}

static int pal_total(const Palette *p)
{
    return p->count + (p->tindex >= 0 ? 1 : 0);
}

static int build_local(const FStats *st, Palette *P)
{
    pal_init(P);
    if (st->req == TF_OFF && st->has00)
        return -1;
    const int need_t = (st->req == TF_ON || st->has00 || st->has01) ? 1 : 0;
    if (st->nmust + need_t <= 256) {
        for (int j = 0; j < st->nmust; j++)
            pal_add(P, st->must[j]);
        const int cap = 1 << bits_for_count(P->count + need_t);
        for (int j = 0; j < st->nunch && P->count + need_t < cap; j++)
            pal_add(P, st->unch[j]);
        pal_finish(P, need_t);
        return 0;
    }
    if (!st->has00 && st->req != TF_ON) {
        /* No transparent slot: draw unchanged pixels with their own colour. */
        for (int j = 0; j < st->nmust; j++)
            if (pal_add(P, st->must[j]) < 0)
                return -1;
        for (int j = 0; j < st->nunch; j++)
            if (pal_add(P, st->unch[j]) < 0)
                return -1;
        pal_finish(P, 0);
        return 0;
    }
    return -1;
}

static int build_global(const FStats *st, int n, Palette *G)
{
    pal_init(G);
    int need_t = 0;
    for (int i = 0; i < n; i++)
        if (st[i].req == TF_ON || st[i].has00 || st[i].has01)
            need_t = 1;
    for (int i = 0; i < n; i++)
        for (int j = 0; j < st[i].nmust; j++)
            if (pal_add(G, st[i].must[j]) < 0)
                return -1;
    if (G->count + need_t > 256)
        return -1;
    const int cap = 1 << bits_for_count(G->count + need_t);
    for (int i = 0; i < n && G->count + need_t < cap; i++)
        for (int j = 0; j < st[i].nunch && G->count + need_t < cap; j++)
            pal_add(G, st[i].unch[j]);
    pal_finish(G, need_t);
    return 0;
}

/* ------------------------------------------------------------------ */
/* Frame encoding                                                      */

typedef struct {
    int valid;
    int tindex;       /* transparent index actually used, -1 if none */
    int mcs;
    int bits;         /* local table bits */
    uint32_t *colors; /* local table (1 << bits entries), NULL for global */
    ByteBuf lzw;
    size_t cost;
} FEnc;

static void fe_free(FEnc *fe)
{
    bb_free(&fe->lzw);
    free(fe->colors);
    fe->colors = NULL;
    fe->valid = 0;
}

static void fe_set_meta(FEnc *fe, const Palette *P, int local, int mcs)
{
    fe->mcs = mcs;
    fe->bits = P->bits;
    fe->cost = 10 + 1 + gif_subblocks_size(fe->lzw.len);
    if (local) {
        size_t sz = (size_t)1 << P->bits;
        fe->colors = xmalloc(sz * sizeof *fe->colors);
        memcpy(fe->colors, P->colors, sz * sizeof *fe->colors);
        fe->cost += 3 * sz;
    }
}

static const int *frame_rows(Ctx *cx, int h, int interlace)
{
    if (!interlace)
        return cx->ident;
    gif_interlace_rowmap(h, cx->rowmap);
    return cx->rowmap;
}

static int lzw_param_set(int effort, LzwParams *p)
{
    int n = 0;
    p[n++] = (LzwParams){LZW_CLEAR_WHEN_FULL, 0.0, 0};
    if (effort >= EFFORT_EXTRA)
        p[n++] = (LzwParams){LZW_DEFER_CLEAR, 0.85, 512};
    if (effort >= EFFORT_MAX) {
        p[n++] = (LzwParams){LZW_DEFER_CLEAR, 0.70, 512};
        p[n++] = (LzwParams){LZW_DEFER_CLEAR, 0.95, 256};
        p[n++] = (LzwParams){LZW_DEFER_CLEAR, 0.0, 0};
    }
    return n;
}

/* Maps keys to palette indices in stream (possibly interlaced) row order. */
static int build_idx(const uint32_t *keys, int w, int h, const int *rows, const Palette *P, int T, int opt,
                     uint8_t *idx, int *used_t)
{
    int prev = -1;
    size_t k = 0;
    int ut = 0;
    for (int s = 0; s < h; s++) {
        const uint32_t *row = keys + (size_t)rows[s] * (size_t)w;
        for (int x = 0; x < w; x++) {
            uint32_t key = row[x];
            unsigned kind = key >> 24;
            int v;
            if (kind == 0) {
                if (T < 0)
                    return -1;
                v = T;
            } else if (kind == 0xFF) {
                v = cm_get(&P->map, key);
                if (v < 0)
                    return -1;
            } else {
                int ci = cm_get(&P->map, key | 0xFF000000u);
                if (T < 0) {
                    if (ci < 0)
                        return -1;
                    v = ci;
                } else if (opt == UNCH_AS_T) {
                    v = T;
                } else if (opt == UNCH_COLOR) {
                    v = ci >= 0 ? ci : T;
                } else {
                    v = (ci >= 0 && ci == prev) ? ci : T;
                }
            }
            if (v == T)
                ut = 1;
            idx[k++] = (uint8_t)v;
            prev = v;
        }
    }
    *used_t = ut;
    return 0;
}

static void encode_lossless(Ctx *cx, const PFrame *f, const int *rows, const Palette *P, int local, int has01,
                            int req, FEnc *fe)
{
    const int T = req == TF_OFF ? -1 : P->tindex;
    const size_t n = (size_t)f->w * (size_t)f->h;
    const int effort = cx->o->effort;
    int opts[3], nopt = 0;
    opts[nopt++] = UNCH_AS_T;
    if (has01 && T >= 0) {
        if (effort >= EFFORT_NORMAL) {
            opts[nopt++] = UNCH_RUNS;
            opts[nopt++] = UNCH_COLOR;
        }
    }
    LzwParams params[8];
    const int npar = lzw_param_set(effort, params);
    const int mcs = P->bits < 2 ? 2 : P->bits;

    ByteBuf tmp;
    bb_init(&tmp);
    fe->valid = 0;
    for (int o = 0; o < nopt; o++) {
        int used_t = 0;
        if (build_idx(cx->keys, f->w, f->h, rows, P, T, opts[o], cx->idx, &used_t) != 0)
            continue;
        for (int p = 0; p < npar; p++) {
            tmp.len = 0;
            lzw_encode(cx->idx, n, mcs, &params[p], &tmp);
            if (!fe->valid || tmp.len < fe->lzw.len) {
                ByteBuf t = fe->lzw;
                fe->lzw = tmp;
                tmp = t;
                fe->valid = 1;
                fe->tindex = used_t ? T : -1;
            }
        }
    }
    bb_free(&tmp);
    if (fe->valid && req == TF_ON && fe->tindex < 0)
        fe->tindex = P->tindex; /* flag required even though unused */
    if (fe->valid)
        fe_set_meta(fe, P, local, mcs);
}

static int encode_lossy(Ctx *cx, const PFrame *f, const int *rows, const Palette *P, int local, int req,
                        const uint32_t *lc, uint8_t *chosen, FEnc *fe)
{
    const int w = f->w, h = f->h;
    const size_t n = (size_t)w * (size_t)h;
    const int T = req == TF_OFF ? -1 : P->tindex;
    const int tol2 = cx->tol2;
    static const int budgets[4] = {24, 96, 384, 1536};
    const int mcs = P->bits < 2 ? 2 : P->bits;
    ByteBuf tmp;
    bb_init(&tmp);
    int any_unch = 0;
    fe->valid = 0;

    /* Variant 0 prefers the transparent index for unchanged pixels, variant 1
     * prefers their own colour (mirrors the lossless alternatives). */
    for (int variant = 0; variant < 2; variant++) {
        if (variant == 1 && (!any_unch || cx->o->effort < EFFORT_NORMAL))
            break;
        size_t k = 0;
        for (int s = 0; s < h; s++) {
            const int r = rows[s];
            const uint32_t *krow = cx->keys + (size_t)r * (size_t)w;
            const uint32_t *crow = lc ? lc + (size_t)(f->y + r) * (size_t)cx->W + (size_t)f->x : NULL;
            for (int x = 0; x < w; x++) {
                uint32_t key = krow[x];
                unsigned kind = key >> 24;
                if (kind == 0) {
                    if (T < 0) {
                        bb_free(&tmp);
                        return -1;
                    }
                    cx->pref[k] = (uint8_t)T;
                    cx->target[k] = 0;
                    cx->terr[k] = 0;
                } else {
                    uint32_t col = key | 0xFF000000u;
                    int32_t te = -1;
                    if (T >= 0 && crow && crow[x]) {
                        int d = rgb_dist2(crow[x], col);
                        if (d <= tol2)
                            te = d;
                    }
                    cx->target[k] = col;
                    cx->terr[k] = te;
                    int ci = cm_get(&P->map, col);
                    if (kind != 0xFF && te >= 0) {
                        any_unch = 1;
                        cx->pref[k] = (uint8_t)((variant == 1 && ci >= 0) ? ci : T);
                    } else {
                        if (ci < 0) {
                            if (te < 0) {
                                bb_free(&tmp);
                                return -1;
                            }
                            ci = T;
                        }
                        cx->pref[k] = (uint8_t)ci;
                    }
                }
                k++;
            }
        }
        LzwLossyInput in = {n,
                            cx->pref,
                            cx->target,
                            cx->terr,
                            P->colors,
                            pal_total(P),
                            T,
                            tol2,
                            budgets[cx->o->effort & 3],
                            variant == 0 ? chosen : cx->chosen_tmp};
        tmp.len = 0;
        lzw_encode_lossy(&in, mcs, &tmp);
        if (!fe->valid || tmp.len < fe->lzw.len) {
            ByteBuf t = fe->lzw;
            fe->lzw = tmp;
            tmp = t;
            fe->valid = 1;
            if (variant == 1)
                memcpy(chosen, cx->chosen_tmp, n);
        }
    }
    bb_free(&tmp);
    fe->tindex = -1;
    if (T >= 0) {
        for (size_t i = 0; i < n; i++) {
            if (chosen[i] == T) {
                fe->tindex = T;
                break;
            }
        }
    }
    if (req == TF_ON && fe->tindex < 0)
        fe->tindex = P->tindex;
    fe_set_meta(fe, P, local, mcs);
    return 0;
}

static void apply_chosen(Ctx *cx, const PFrame *f, const int *rows, const uint8_t *chosen, const Palette *P,
                         uint32_t *lc)
{
    size_t k = 0;
    for (int s = 0; s < f->h; s++) {
        uint32_t *row = lc + (size_t)(f->y + rows[s]) * (size_t)cx->W + (size_t)f->x;
        for (int x = 0; x < f->w; x++) {
            int v = chosen[k++];
            if (v != P->tindex)
                row[x] = P->colors[v];
        }
    }
}

/* ------------------------------------------------------------------ */
/* Strategy driver                                                     */

typedef struct {
    ByteBuf gif;
    char name[48];
    int global_colors;
    int local_tables;
    int lossy;
} Candidate;

/* Palette without a transparent slot holding every colour the frame(s) may
 * need to draw (unchanged pixels are drawn with their own colour). */
static int build_opaque(const FStats *st, int n, Palette *P)
{
    pal_init(P);
    for (int i = 0; i < n; i++)
        if (st[i].has00 || st[i].req == TF_ON)
            return -1;
    for (int i = 0; i < n; i++) {
        for (int j = 0; j < st[i].nmust; j++)
            if (pal_add(P, st[i].must[j]) < 0)
                return -1;
        for (int j = 0; j < st[i].nunch; j++)
            if (pal_add(P, st[i].unch[j]) < 0)
                return -1;
    }
    pal_finish(P, 0);
    return 0;
}

static const GifExt **kept_extensions(Ctx *cx, int *nk)
{
    const GifFile *g = cx->g;
    const GifExt **kept = xcalloc((size_t)g->nexts + 1, sizeof *kept);
    *nk = 0;
    for (int j = 0; j < g->nexts; j++) {
        const GifExt *x = &g->exts[j];
        if ((x->kind == GIF_EXT_COMMENT && cx->o->keep_comments) || (x->kind == GIF_EXT_APP && cx->o->keep_app_ext))
            kept[(*nk)++] = x;
    }
    return kept;
}

#define MAX_GCANDS 2

static int run_strategy(Ctx *cx, int kind, int lossy, Candidate *cand)
{
    const GifFile *g = cx->g;
    const int n = cx->n;
    const int effort = cx->o->effort;
    int ok = 1;
    PFrame *pf = xcalloc((size_t)n, sizeof *pf);
    FStats *st = xcalloc((size_t)n, sizeof *st);
    FEnc *eg[MAX_GCANDS];
    for (int c = 0; c < MAX_GCANDS; c++)
        eg[c] = xcalloc((size_t)n, sizeof *eg[c]);
    FEnc *el = xcalloc((size_t)n, sizeof *el);
    int *use_local = xcalloc((size_t)n, sizeof *use_local);
    EncFrame *ef = NULL;
    const GifExt **kept = NULL;
    uint32_t *lc = NULL;
    Palette G[MAX_GCANDS];
    int ng = 0;
    ColorMap mm, um;
    KeySrc ks;

    memset(cand, 0, sizeof *cand);
    bb_init(&cand->gif);
    cx->tol2 = lossy ? gif_lossy_tol2(cx->o->lossy) : 0;

    if (kind == KIND_FRAMEDIFF)
        plan_framediff(cx, pf);
    else
        plan_frames(cx, pf);
    /* disposal 2 needs a graphic control extension the input frame lacks */
    for (int i = 0; i < n && ok; i++)
        if (kind == KIND_FRAMEDIFF && pf[i].disp == 2 && !g->frames[i].has_gce)
            ok = 0;
    if (!ok)
        goto done;

    /* Pass 1: colour statistics. */
    cm_init(&mm, 512);
    cm_init(&um, 512);
    ks_begin(&ks, cx, kind, pf);
    for (int i = 0; i < n && ok; i++) {
        st[i].req = cx->treq[i];
        if (ks_frame(&ks, i) != 0)
            ok = 0;
        else
            compute_stats(cx->keys, (size_t)pf[i].w * (size_t)pf[i].h, &mm, &um, &st[i]);
    }
    ks_end(&ks);
    cm_free(&mm);
    cm_free(&um);
    if (!ok)
        goto done;

    for (int i = 0; i < n && ok; i++) {
        Palette L;
        if (build_local(&st[i], &L) != 0)
            ok = 0;
        pal_free(&L);
    }
    if (!ok)
        goto done;

    /* Global table candidates: with a transparent slot (primary) and, when it
     * needs fewer index bits, an opaque one. */
    if (build_global(st, n, &G[ng]) == 0)
        ng++;
    else
        pal_free(&G[ng]);
    if (!lossy && effort >= EFFORT_NORMAL) {
        if (build_opaque(st, n, &G[ng]) == 0 && (ng == 0 || G[ng].bits < G[0].bits))
            ng++;
        else
            pal_free(&G[ng]);
    }
    const int try_l = !(effort == EFFORT_FAST && ng > 0);

    if (lossy && kind == KIND_FRAMEDIFF)
        lc = xcalloc(cx->area, sizeof *lc);

    /* Pass 2: encode. */
    ks_begin(&ks, cx, kind, pf);
    for (int i = 0; i < n && ok; i++) {
        if (ks_frame(&ks, i) != 0) {
            ok = 0;
            break;
        }
        const PFrame *f = &pf[i];
        const int il = cx->o->keep_interlace && g->frames[i].interlaced;
        const int *rows = frame_rows(cx, f->h, il);
        Palette L;
        int have_l = 0;
        if (try_l) {
            build_local(&st[i], &L);
            have_l = 1;
        }
        if (!lossy) {
            for (int c = 0; c < ng; c++) {
                encode_lossless(cx, f, rows, &G[c], 0, st[i].has01, st[i].req, &eg[c][i]);
                if (!eg[c][i].valid)
                    ok = 0;
            }
            if (have_l) {
                encode_lossless(cx, f, rows, &L, 1, st[i].has01, st[i].req, &el[i]);
                if (!el[i].valid)
                    ok = 0;
                if (ok && effort >= EFFORT_NORMAL) {
                    Palette L2;
                    if (build_opaque(&st[i], 1, &L2) == 0 && L2.bits < L.bits) {
                        FEnc alt;
                        memset(&alt, 0, sizeof alt);
                        encode_lossless(cx, f, rows, &L2, 1, st[i].has01, st[i].req, &alt);
                        if (alt.valid && alt.cost < el[i].cost) {
                            fe_free(&el[i]);
                            el[i] = alt;
                        } else {
                            fe_free(&alt);
                        }
                    }
                    pal_free(&L2);
                }
            }
        } else {
            int rg = ng > 0 ? encode_lossy(cx, f, rows, &G[0], 0, st[i].req, lc, cx->chosen_g, &eg[0][i]) : -1;
            int rl = have_l ? encode_lossy(cx, f, rows, &L, 1, st[i].req, lc, cx->chosen_l, &el[i]) : -1;
            if (rg != 0 && rl != 0) {
                ok = 0;
            } else {
                int pick_g = (rg == 0) && (rl != 0 || eg[0][i].cost <= el[i].cost);
                if (pick_g)
                    fe_free(&el[i]);
                else
                    fe_free(&eg[0][i]);
                if (lc) {
                    apply_chosen(cx, f, rows, pick_g ? cx->chosen_g : cx->chosen_l, pick_g ? &G[0] : &L, lc);
                    if (f->disp == 2)
                        clear_rect(lc, cx->W, f);
                }
            }
        }
        if (have_l)
            pal_free(&L);
    }
    ks_end(&ks);
    if (!ok)
        goto done;

    /* Choose all-local, or global table candidate c with per-frame local
     * overrides (hybrid). */
    int best_c = -1;
    if (!lossy) {
        size_t best = SIZE_MAX;
        if (try_l) {
            best = 0;
            for (int i = 0; i < n; i++)
                best += el[i].cost;
        }
        for (int c = 0; c < ng; c++) {
            size_t total = (size_t)3 << G[c].bits;
            for (int i = 0; i < n; i++)
                total += (try_l && el[i].cost < eg[c][i].cost) ? el[i].cost : eg[c][i].cost;
            if (total < best) {
                best = total;
                best_c = c;
            }
        }
        for (int i = 0; i < n; i++)
            use_local[i] = best_c < 0 ? 1 : (try_l && el[i].cost < eg[best_c][i].cost);
    } else {
        best_c = ng > 0 ? 0 : -1;
        for (int i = 0; i < n; i++)
            use_local[i] = best_c < 0 || !eg[0][i].valid;
    }

    /* Assemble. */
    {
        int any_g = 0, nloc = 0;
        for (int i = 0; i < n; i++) {
            if (use_local[i])
                nloc++;
            else
                any_g = 1;
        }
        const Palette *GP = any_g ? &G[best_c] : NULL;
        ef = xcalloc((size_t)n, sizeof *ef);
        for (int i = 0; i < n; i++) {
            const FEnc *fe = use_local[i] ? &el[i] : &eg[best_c][i];
            const GifFrame *gf = &g->frames[i];
            EncFrame *e = &ef[i];
            e->x = pf[i].x;
            e->y = pf[i].y;
            e->w = pf[i].w;
            e->h = pf[i].h;
            int disp = pf[i].disp;
            if (kind == KIND_FRAMEDIFF && disp == 1 && !gf->has_gce && fe->tindex < 0)
                disp = 0;
            e->disposal = disp;
            e->tindex = fe->tindex;
            e->delay = gf->has_gce ? gf->delay : 0;
            e->write_gce = gf->has_gce || fe->tindex >= 0 || disp != 0;
            e->interlace = cx->o->keep_interlace && gf->interlaced;
            if (use_local[i]) {
                e->local_bits = fe->bits;
                e->local_colors = fe->colors;
                e->local_count = 1 << fe->bits;
            }
            e->mcs = fe->mcs;
            e->lzw = fe->lzw.data;
            e->lzw_len = fe->lzw.len;
        }
        int nk = 0;
        kept = kept_extensions(cx, &nk);
        int bg = 0;
        if (GP && g->has_gct && g->bg_index < g->gct_size) {
            int bi = cm_get(&GP->map, g->gct[g->bg_index]);
            bg = bi >= 0 ? bi : 0;
        }
        EncGif out = {
            .width = cx->W,
            .height = cx->H,
            .gct_bits = GP ? GP->bits : 0,
            .gct = GP ? GP->colors : NULL,
            .gct_count = GP ? (1 << GP->bits) : 0,
            .bg_index = bg,
            .has_loop = g->has_loop,
            .loop_count = g->loop_count,
            .loop_animexts = g->loop_animexts,
            .exts = kept,
            .nexts = nk,
            .frames = ef,
            .nframes = n,
        };
        gif_write(&out, &cand->gif);
        snprintf(cand->name, sizeof cand->name, "%s+%s", kind == KIND_FRAMEDIFF ? "framediff" : "frames",
                 nloc == 0 ? "global" : (!any_g ? "local" : "hybrid"));
        cand->global_colors = GP ? pal_total(GP) : 0;
        cand->local_tables = nloc;
        cand->lossy = lossy;
    }

done:
    for (int i = 0; i < n; i++) {
        free(st[i].must);
        free(st[i].unch);
        for (int c = 0; c < MAX_GCANDS; c++)
            fe_free(&eg[c][i]);
        fe_free(&el[i]);
    }
    for (int c = 0; c < ng; c++)
        pal_free(&G[c]);
    free(pf);
    free(st);
    for (int c = 0; c < MAX_GCANDS; c++)
        free(eg[c]);
    free(el);
    free(use_local);
    free(ef);
    free(kept);
    free(lc);
    if (!ok)
        bb_free(&cand->gif);
    return ok ? 0 : -1;
}

/* Passthrough: the input's own frames, colour tables and LZW data, re-framed
 * without stripped extensions. Guarantees lossless output is never larger
 * than the input's image data. Not used when interlaced frames would have to
 * be de-interlaced. */
static int run_passthrough(Ctx *cx, Candidate *cand)
{
    const GifFile *g = cx->g;
    const int n = cx->n;
    memset(cand, 0, sizeof *cand);
    bb_init(&cand->gif);
    if (g->any_interlaced && !cx->o->keep_interlace && !cx->force_passthrough)
        return -1;
    EncFrame *ef = xcalloc((size_t)n, sizeof *ef);
    int nloc = 0;
    for (int i = 0; i < n; i++) {
        const GifFrame *gf = &g->frames[i];
        EncFrame *e = &ef[i];
        e->x = gf->x;
        e->y = gf->y;
        e->w = gf->w;
        e->h = gf->h;
        e->write_gce = gf->has_gce;
        e->disposal = gf->disposal;
        e->delay = gf->delay;
        e->tindex = gf->transparent;
        e->interlace = gf->interlaced;
        if (gf->has_local) {
            e->local_bits = bits_for_count(gf->local_size);
            e->local_colors = gf->palette;
            e->local_count = gf->local_size;
            nloc++;
        }
        e->mcs = gf->min_code_size;
        e->lzw = gf->lzw;
        e->lzw_len = gf->lzw_len;
    }
    int nk = 0;
    const GifExt **kept = kept_extensions(cx, &nk);
    EncGif out = {
        .width = cx->W,
        .height = cx->H,
        .gct_bits = g->has_gct ? bits_for_count(g->gct_size) : 0,
        .gct = g->gct,
        .gct_count = g->has_gct ? g->gct_size : 0,
        .bg_index = g->bg_index,
        .has_loop = g->has_loop,
        .loop_count = g->loop_count,
        .loop_animexts = g->loop_animexts,
        .exts = kept,
        .nexts = nk,
        .frames = ef,
        .nframes = n,
    };
    gif_write(&out, &cand->gif);
    snprintf(cand->name, sizeof cand->name, "passthrough");
    cand->global_colors = g->has_gct ? g->gct_size : 0;
    cand->local_tables = nloc;
    cand->lossy = 0;
    free(ef);
    free(kept);
    return 0;
}

static int run_candidate(Ctx *cx, int kind, int lossy, Candidate *cand)
{
    if (kind == KIND_PASSTHROUGH)
        return run_passthrough(cx, cand);
    return run_strategy(cx, kind, lossy, cand);
}

/* ------------------------------------------------------------------ */
/* Self-verification                                                   */

static int verify(Ctx *cx, const ByteBuf *out, int tol2, double *mean_err, char *why, size_t wl)
{
    const GifFile *g = cx->g;
    GifFile og;
    char e2[96];
    if (gif_decode(out->data, out->len, &og, e2, sizeof e2) != 0) {
        snprintf(why, wl, "output does not decode (%s)", e2);
        return 0;
    }
    int ok = 1;
    if (og.width != g->width || og.height != g->height) {
        snprintf(why, wl, "screen size differs");
        ok = 0;
    } else if (og.nframes != g->nframes) {
        snprintf(why, wl, "frame count differs");
        ok = 0;
    } else if (og.has_loop != g->has_loop || (g->has_loop && og.loop_count != g->loop_count)) {
        snprintf(why, wl, "loop count differs");
        ok = 0;
    } else {
        for (int i = 0; i < g->nframes; i++) {
            int a = g->frames[i].has_gce ? g->frames[i].delay : 0;
            int b = og.frames[i].has_gce ? og.frames[i].delay : 0;
            if (a != b || g->frames[i].has_gce != og.frames[i].has_gce) {
                snprintf(why, wl, "delay of frame %d differs", i);
                ok = 0;
                break;
            }
        }
    }
    if (ok) {
        Compositor ca, cb;
        comp_init(&ca, cx->W, cx->H);
        comp_init(&cb, cx->W, cx->H);
        double err_sum = 0.0;
        for (int i = 0; i < g->nframes && ok; i++) {
            comp_draw(&ca, &g->frames[i]);
            comp_draw(&cb, &og.frames[i]);
            const uint32_t *pa = ca.cv, *pb = cb.cv;
            if (imageio_alpha(g, i) != imageio_alpha(&og, i)) {
                int has_t = 0;
                for (size_t p = 0; p < cx->area && !has_t; p++)
                    has_t = pa[p] == 0;
                if (has_t) {
                    snprintf(why, wl, "frame %d transparency flag semantics differ", i);
                    ok = 0;
                    break;
                }
            }
            for (size_t p = 0; p < cx->area; p++) {
                uint32_t x = pa[p], y = pb[p];
                if (x == y)
                    continue;
                if (!x || !y || tol2 == 0 || rgb_dist2(x, y) > tol2) {
                    snprintf(why, wl, "frame %d pixel %zu differs", i, p);
                    ok = 0;
                    break;
                }
                int dr = (int)((x >> 16) & 0xFF) - (int)((y >> 16) & 0xFF);
                int dg = (int)((x >> 8) & 0xFF) - (int)((y >> 8) & 0xFF);
                int db = (int)(x & 0xFF) - (int)(y & 0xFF);
                err_sum += (double)((dr < 0 ? -dr : dr) + (dg < 0 ? -dg : dg) + (db < 0 ? -db : db));
            }
        }
        comp_free(&ca);
        comp_free(&cb);
        *mean_err = ok ? err_sum / (3.0 * (double)g->nframes * (double)cx->area) : 0.0;
    }
    gif_free(&og);
    return ok;
}

/* ------------------------------------------------------------------ */
/* Entry point                                                         */

int gif_optimize(const GifFile *g, const OptOptions *o, OptResult *r, char *err, size_t errlen)
{
    Ctx cx;
    memset(&cx, 0, sizeof cx);
    cx.g = g;
    cx.o = o;
    cx.W = g->width;
    cx.H = g->height;
    cx.area = (size_t)g->width * (size_t)g->height;
    cx.n = g->nframes;
    cx.keys = xmalloc(cx.area * sizeof *cx.keys);
    cx.idx = xmalloc(cx.area);
    cx.pref = xmalloc(cx.area);
    cx.target = xmalloc(cx.area * sizeof *cx.target);
    cx.terr = xmalloc(cx.area * sizeof *cx.terr);
    cx.chosen_g = xmalloc(cx.area);
    cx.chosen_l = xmalloc(cx.area);
    cx.chosen_tmp = xmalloc(cx.area);
    cx.rowmap = xmalloc((size_t)cx.H * sizeof *cx.rowmap);
    cx.ident = xmalloc((size_t)cx.H * sizeof *cx.ident);
    cx.treq = xcalloc((size_t)cx.n, 1);
    for (int i = 0; i < cx.H; i++)
        cx.ident[i] = i;
    compute_treq(&cx);

    memset(r, 0, sizeof *r);
    bb_init(&r->gif);

    /* Candidate rounds: with --lossy > 0 the first round holds the lossy
     * strategies plus lossless competitors (so lossy output is never larger
     * than lossless); the last round holds the lossless strategies and is also
     * the fallback when nothing in the lossy round verified. Within a round,
     * candidates are built (all up front from --effort normal on; at fast only
     * framediff and passthrough, the rest on demand), then verified smallest
     * first; the first candidate that verifies is written. */
    typedef struct {
        int kind;
        int lossy;
    } Plan;
    Plan rounds[2][5];
    int nplans[2] = {0, 0};
    int nrounds = 0;
    /* Degenerate frames (zero area, or entirely outside the logical screen)
     * are handled inconsistently by decoders (ImageIO stops at a zero-sized
     * frame), so such files are only re-framed, never restructured. */
    int degenerate = 0;
    for (int i = 0; i < cx.n; i++) {
        const GifFrame *f = &g->frames[i];
        if (f->w == 0 || f->h == 0 || f->x >= cx.W || f->y >= cx.H)
            degenerate = 1;
    }
    cx.force_passthrough = degenerate;
    if (degenerate) {
        rounds[nrounds][nplans[nrounds]++] = (Plan){KIND_PASSTHROUGH, 0};
        nrounds++;
    } else {
        if (o->lossy > 0) {
            rounds[nrounds][nplans[nrounds]++] = (Plan){KIND_FRAMEDIFF, 1};
            rounds[nrounds][nplans[nrounds]++] = (Plan){KIND_FRAMES, 1};
            rounds[nrounds][nplans[nrounds]++] = (Plan){KIND_PASSTHROUGH, 0};
            /* lossless encodings compete too, so --lossy never loses to lossless */
            rounds[nrounds][nplans[nrounds]++] = (Plan){KIND_FRAMEDIFF, 0};
            rounds[nrounds][nplans[nrounds]++] = (Plan){KIND_FRAMES, 0};
            nrounds++;
        }
        rounds[nrounds][nplans[nrounds]++] = (Plan){KIND_FRAMEDIFF, 0};
        rounds[nrounds][nplans[nrounds]++] = (Plan){KIND_FRAMES, 0};
        rounds[nrounds][nplans[nrounds]++] = (Plan){KIND_PASSTHROUGH, 0};
        nrounds++;
    }

    const int eager = o->effort >= EFFORT_NORMAL;
    char why[160] = "";
    int result = IMGMIN_EXIT_VERIFY;

    for (int ri = 0; ri < nrounds && result != IMGMIN_EXIT_OK; ri++) {
        const Plan *plans = rounds[ri];
        const int np = nplans[ri];
        Candidate cand[5];
        int have[5] = {0, 0, 0, 0, 0}, built[5] = {0, 0, 0, 0, 0};
        /* The passthrough candidate costs no encoding, so it is always built. */
        for (int k = 0; k < np; k++) {
            if (eager || k == 0 || plans[k].kind == KIND_PASSTHROUGH) {
                have[k] = run_candidate(&cx, plans[k].kind, plans[k].lossy, &cand[k]) == 0;
                built[k] = 1;
            }
        }
        for (;;) {
            int any_encoded = 0;
            for (int j = 0; j < np; j++)
                if (have[j] && plans[j].kind != KIND_PASSTHROUGH)
                    any_encoded = 1;
            if (!any_encoded) {
                int b = -1;
                for (int j = 0; j < np && b < 0; j++)
                    if (!built[j])
                        b = j;
                if (b >= 0) {
                    have[b] = run_candidate(&cx, plans[b].kind, plans[b].lossy, &cand[b]) == 0;
                    built[b] = 1;
                    continue;
                }
            }
            int k = -1;
            for (int j = 0; j < np; j++)
                if (have[j] && (k < 0 || cand[j].gif.len < cand[k].gif.len))
                    k = j;
            if (k < 0)
                break;
            double mean_err = 0.0;
            const int tol2 = cand[k].lossy ? gif_lossy_tol2(o->lossy) : 0;
            if (verify(&cx, &cand[k].gif, tol2, &mean_err, why, sizeof why)) {
                r->gif = cand[k].gif;
                bb_init(&cand[k].gif);
                snprintf(r->strategy, sizeof r->strategy, "%s", cand[k].name);
                r->global_colors = cand[k].global_colors;
                r->local_tables = cand[k].local_tables;
                r->mean_error = mean_err;
                r->lossy_applied = cand[k].lossy;
                result = IMGMIN_EXIT_OK;
                break;
            }
            bb_free(&cand[k].gif);
            have[k] = 0;
        }
        for (int k = 0; k < np; k++)
            if (built[k] && have[k])
                bb_free(&cand[k].gif);
    }

    if (result != IMGMIN_EXIT_OK && err && errlen)
        snprintf(err, errlen, "self-verification failed%s%s", why[0] ? ": " : "", why);

    free(cx.keys);
    free(cx.idx);
    free(cx.pref);
    free(cx.target);
    free(cx.terr);
    free(cx.chosen_g);
    free(cx.chosen_l);
    free(cx.chosen_tmp);
    free(cx.rowmap);
    free(cx.ident);
    free(cx.treq);
    return result;
}
