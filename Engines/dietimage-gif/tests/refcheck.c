/*
 * Part of Diet Image. Original implementation.
 *
 * refcheck.c - independent reference GIF decoder + compositor used by the
 * test suite (deliberately shares no code with the engine).
 *
 *   refcheck info <gif>                 summary line (frames, loop, delays, ...)
 *   refcheck raw <gif> <out.rgba> [imageio]
 *                                       all composited frames, RGBA8, transparent = 0,0,0,0;
 *                                       "imageio" applies ImageIO's alpha rule (see raw_cb)
 *   refcheck compare <a.gif> <b.gif> [tol2]
 *        exit 0 when frame count, delays, loop extension and every composited
 *        frame match (opaque pixels may differ by squared RGB distance <= tol2;
 *        transparency must match exactly), 1 otherwise, 2 on decode errors.
 *
 * Compositing model: transparent initial canvas, disposal 2 clears the frame
 * rectangle to transparent, disposal 3 restores the canvas as it was before
 * the frame, other values leave the frame in place; clipping to the screen.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    int x, y, w, h, disp, delay, tidx, gce, interlaced, ncol, local;
    uint8_t pal[256][3];
    uint8_t *px;
} RFrame;

typedef struct {
    int W, H, version, has_gct, gct_n, bg;
    uint8_t gct[256][3];
    int has_loop, loop;
    int nframes, cap;
    RFrame *f;
    int comments, appext, plaintext;
} RGif;

static uint8_t *slurp(const char *path, size_t *n)
{
    FILE *f = fopen(path, "rb");
    if (!f)
        return NULL;
    fseek(f, 0, SEEK_END);
    long l = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *d = malloc((size_t)l + 1);
    *n = fread(d, 1, (size_t)l, f);
    fclose(f);
    return d;
}

/* classic stack-based LZW decoder */
static int ref_lzw(const uint8_t *d, size_t n, int mcs, uint8_t *out, size_t npix)
{
    static uint16_t pre[4096];
    static uint8_t suf[4096], stack[4097];
    int clear = 1 << mcs, eoi = clear + 1, cs = mcs + 1, avail = eoi + 1, old = -1, firstc = 0;
    size_t bitpos = 0, p = 0;
    for (int i = 0; i < clear; i++) {
        pre[i] = 0;
        suf[i] = (uint8_t)i;
    }
    while (p < npix) {
        if (bitpos + (size_t)cs > n * 8)
            return -1;
        int code = 0;
        for (int k = 0; k < cs; k++, bitpos++)
            if (d[bitpos >> 3] & (1 << (bitpos & 7)))
                code |= 1 << k;
        if (code == clear) {
            cs = mcs + 1;
            avail = eoi + 1;
            old = -1;
            continue;
        }
        if (code == eoi)
            return -1;
        if (old < 0) {
            if (code >= clear)
                return -1;
            out[p++] = (uint8_t)code;
            old = firstc = code;
            continue;
        }
        int in = code, sp = 0;
        if (code >= avail) {
            if (code > avail)
                return -1;
            stack[sp++] = (uint8_t)firstc;
            code = old;
        }
        while (code > eoi) {
            stack[sp++] = suf[code];
            code = pre[code];
        }
        stack[sp++] = (uint8_t)code;
        firstc = code;
        while (sp > 0) {
            uint8_t v = stack[--sp];
            if (p < npix)
                out[p++] = v;
        }
        if (avail < 4096) {
            pre[avail] = (uint16_t)old;
            suf[avail] = (uint8_t)firstc;
            avail++;
            if ((avail & ((1 << cs) - 1)) == 0 && cs < 12)
                cs++;
        }
        old = in;
    }
    return 0;
}

static int skip_blocks(const uint8_t *d, size_t n, size_t *p, uint8_t **acc, size_t *alen)
{
    for (;;) {
        if (*p >= n)
            return -1;
        int l = d[(*p)++];
        if (!l)
            return 0;
        if (*p + (size_t)l > n)
            return -1;
        if (acc) {
            *acc = realloc(*acc, *alen + (size_t)l);
            memcpy(*acc + *alen, d + *p, (size_t)l);
            *alen += (size_t)l;
        }
        *p += (size_t)l;
    }
}

static int load(const char *path, RGif *g)
{
    size_t n;
    uint8_t *d = slurp(path, &n);
    memset(g, 0, sizeof *g);
    g->loop = -1;
    if (!d || n < 13 || memcmp(d, "GIF8", 4))
        return -1;
    g->version = d[4] == '7' ? 87 : 89;
    g->W = d[6] | d[7] << 8;
    g->H = d[8] | d[9] << 8;
    g->bg = d[11];
    size_t p = 13;
    if (d[10] & 0x80) {
        g->has_gct = 1;
        g->gct_n = 2 << (d[10] & 7);
        memcpy(g->gct, d + p, (size_t)g->gct_n * 3);
        p += (size_t)g->gct_n * 3;
    }
    int gce = 0, disp = 0, delay = 0, tidx = -1;
    while (p < n && d[p] != 0x3B) {
        if (d[p] == 0x21) {
            int label = d[p + 1];
            p += 2;
            if (label == 0xF9) {
                int bl = d[p];
                gce = 1;
                disp = (d[p + 1] >> 2) & 7;
                delay = d[p + 2] | d[p + 3] << 8;
                tidx = (d[p + 1] & 1) ? d[p + 4] : -1;
                p += 1 + (size_t)bl;
                if (skip_blocks(d, n, &p, NULL, NULL))
                    break;
            } else if (label == 0xFF) {
                int is_loop = d[p] == 11 && (!memcmp(d + p + 1, "NETSCAPE2.0", 11) || !memcmp(d + p + 1, "ANIMEXTS1.0", 11));
                size_t q = p + 1 + d[p];
                int found = 0;
                if (is_loop && q + 3 < n && d[q] >= 3 && d[q + 1] == 1) {
                    found = 1;
                    if (!g->has_loop) {
                        g->has_loop = 1;
                        g->loop = d[q + 2] | d[q + 3] << 8;
                    }
                }
                if (!found)
                    g->appext++;
                if (skip_blocks(d, n, &p, NULL, NULL))
                    break;
            } else if (label == 0xFE) {
                g->comments++;
                if (skip_blocks(d, n, &p, NULL, NULL))
                    break;
            } else {
                if (label == 0x01) {
                    g->plaintext++;
                    gce = 0;
                }
                if (skip_blocks(d, n, &p, NULL, NULL))
                    break;
            }
        } else if (d[p] == 0x2C) {
            if (g->nframes == g->cap) {
                g->cap = g->cap ? g->cap * 2 : 8;
                g->f = realloc(g->f, (size_t)g->cap * sizeof *g->f);
            }
            RFrame *f = &g->f[g->nframes];
            memset(f, 0, sizeof *f);
            f->x = d[p + 1] | d[p + 2] << 8;
            f->y = d[p + 3] | d[p + 4] << 8;
            f->w = d[p + 5] | d[p + 6] << 8;
            f->h = d[p + 7] | d[p + 8] << 8;
            int pk = d[p + 9];
            p += 10;
            f->interlaced = (pk >> 6) & 1;
            if (pk & 0x80) {
                f->local = 1;
                f->ncol = 2 << (pk & 7);
                memcpy(f->pal, d + p, (size_t)f->ncol * 3);
                p += (size_t)f->ncol * 3;
            } else {
                f->ncol = g->gct_n;
                memcpy(f->pal, g->gct, sizeof f->pal);
            }
            f->gce = gce;
            f->disp = gce ? disp : 0;
            f->delay = gce ? delay : 0;
            f->tidx = gce ? tidx : -1;
            gce = 0;
            int mcs = d[p++];
            uint8_t *acc = NULL;
            size_t alen = 0;
            int trunc = skip_blocks(d, n, &p, &acc, &alen);
            size_t np = (size_t)f->w * f->h;
            uint8_t *seq = malloc(np + 1);
            if (ref_lzw(acc, alen, mcs, seq, np) != 0) {
                free(acc);
                free(seq);
                free(d);
                return -1;
            }
            free(acc);
            f->px = malloc(np + 1);
            if (f->interlaced) {
                int row = 0;
                static const int st[4] = {0, 4, 2, 1}, sp[4] = {8, 8, 4, 2};
                for (int ps = 0; ps < 4; ps++)
                    for (int r = st[ps]; r < f->h; r += sp[ps])
                        memcpy(f->px + (size_t)r * f->w, seq + (size_t)(row++) * f->w, (size_t)f->w);
            } else {
                memcpy(f->px, seq, np);
            }
            free(seq);
            g->nframes++;
            if (trunc)
                break;
        } else {
            break;
        }
    }
    free(d);
    return g->nframes > 0 ? 0 : -1;
}

/* Composites frame by frame; calls cb with the canvas after each frame. */
typedef int (*FrameCb)(void *ctx, int i, const uint8_t *rgba);

static int composite(const RGif *g, FrameCb cb, void *ctx)
{
    size_t sz = (size_t)g->W * g->H * 4;
    uint8_t *cv = calloc(1, sz), *snap = malloc(sz);
    int pdisp = 0, px0 = 0, py0 = 0, px1 = 0, py1 = 0;
    for (int i = 0; i < g->nframes; i++) {
        const RFrame *f = &g->f[i];
        if (pdisp == 2) {
            for (int y = py0; y < py1; y++)
                for (int x = px0; x < px1; x++)
                    memset(cv + ((size_t)y * g->W + x) * 4, 0, 4);
        } else if (pdisp == 3) {
            memcpy(cv, snap, sz);
        }
        if (f->disp == 3)
            memcpy(snap, cv, sz);
        int x0 = f->x, y0 = f->y, x1 = f->x + f->w, y1 = f->y + f->h;
        if (x1 > g->W)
            x1 = g->W;
        if (y1 > g->H)
            y1 = g->H;
        for (int y = y0; y < y1; y++)
            for (int x = x0; x < x1; x++) {
                int v = f->px[(size_t)(y - f->y) * f->w + (x - f->x)];
                if (v == f->tidx)
                    continue;
                uint8_t *o = cv + ((size_t)y * g->W + x) * 4;
                o[0] = f->pal[v][0];
                o[1] = f->pal[v][1];
                o[2] = f->pal[v][2];
                o[3] = 255;
            }
        pdisp = f->disp;
        px0 = x0 < x1 ? x0 : x1;
        py0 = y0 < y1 ? y0 : y1;
        px1 = x1;
        py1 = y1;
        if (cb(ctx, i, cv)) {
            free(cv);
            free(snap);
            return 1;
        }
    }
    free(cv);
    free(snap);
    return 0;
}

typedef struct {
    FILE *f;
    size_t sz;
    const RGif *g;
    int imageio;
    uint8_t *tmp;
} RawCtx;

/* In "imageio" mode the output models Apple ImageIO: a composited frame keeps
 * its alpha channel only if frame 0 or the frame itself has a GCE
 * transparency flag; otherwise transparent pixels come out opaque black. */
static int raw_cb(void *ctx, int i, const uint8_t *rgba)
{
    RawCtx *r = ctx;
    if (r->imageio && r->g->f[0].tidx < 0 && r->g->f[i].tidx < 0) {
        memcpy(r->tmp, rgba, r->sz);
        for (size_t p = 3; p < r->sz; p += 4)
            r->tmp[p] = 255;
        fwrite(r->tmp, 1, r->sz, r->f);
        return 0;
    }
    fwrite(rgba, 1, r->sz, r->f);
    return 0;
}

typedef struct {
    const RGif *b;
    size_t sz;
    uint8_t *frames; /* all composited frames of a */
    int tol2;
    long long diffs;
    int maxd2;
} CmpCtx;

static int store_cb(void *ctx, int i, const uint8_t *rgba)
{
    CmpCtx *c = ctx;
    memcpy(c->frames + (size_t)i * c->sz, rgba, c->sz);
    return 0;
}

static int cmp_cb(void *ctx, int i, const uint8_t *rgba)
{
    CmpCtx *c = ctx;
    const uint8_t *a = c->frames + (size_t)i * c->sz;
    for (size_t p = 0; p < c->sz; p += 4) {
        if (a[p + 3] != rgba[p + 3]) {
            if (c->diffs < 5)
                fprintf(stderr, "frame %d pixel %zu: alpha %d vs %d\n", i, p / 4, a[p + 3], rgba[p + 3]);
            c->diffs++;
            continue;
        }
        if (!a[p + 3])
            continue;
        int dr = a[p] - rgba[p], dg = a[p + 1] - rgba[p + 1], db = a[p + 2] - rgba[p + 2];
        int d2 = dr * dr + dg * dg + db * db;
        if (d2 > c->maxd2)
            c->maxd2 = d2;
        if (d2 > c->tol2) {
            if (c->diffs < 5)
                fprintf(stderr, "frame %d pixel %zu: color distance^2 %d\n", i, p / 4, d2);
            c->diffs++;
        }
    }
    return 0;
}

int main(int argc, char **argv)
{
    if (argc < 3) {
        fprintf(stderr, "usage: refcheck info|raw|compare ...\n");
        return 2;
    }
    RGif a;
    if (load(argv[2], &a) != 0) {
        fprintf(stderr, "refcheck: cannot decode %s\n", argv[2]);
        return 2;
    }
    if (!strcmp(argv[1], "info")) {
        int il = 0, locals = 0;
        for (int i = 0; i < a.nframes; i++) {
            il += a.f[i].interlaced;
            locals += a.f[i].local;
        }
        printf("version=%d size=%dx%d frames=%d loop=%s%d comments=%d appext=%d plaintext=%d interlaced=%d "
               "locals=%d gct=%d delays=",
               a.version, a.W, a.H, a.nframes, a.has_loop ? "" : "none:", a.loop, a.comments, a.appext,
               a.plaintext, il, locals, a.has_gct ? a.gct_n : 0);
        for (int i = 0; i < a.nframes; i++)
            printf("%s%d", i ? "," : "", a.f[i].delay);
        printf(" disposals=");
        for (int i = 0; i < a.nframes; i++)
            printf("%d", a.f[i].disp);
        printf("\n");
        return 0;
    }
    if (!strcmp(argv[1], "raw") && argc >= 4) {
        FILE *f = fopen(argv[3], "wb");
        if (!f)
            return 2;
        RawCtx rc = {f, (size_t)a.W * a.H * 4, &a, argc >= 5 && !strcmp(argv[4], "imageio"), NULL};
        rc.tmp = malloc(rc.sz);
        composite(&a, raw_cb, &rc);
        fclose(f);
        printf("%d %d %d\n", a.nframes, a.W, a.H);
        return 0;
    }
    if (!strcmp(argv[1], "compare") && argc >= 4) {
        RGif b;
        if (load(argv[3], &b) != 0) {
            fprintf(stderr, "refcheck: cannot decode %s\n", argv[3]);
            return 2;
        }
        int bad = 0;
        if (a.W != b.W || a.H != b.H) {
            fprintf(stderr, "size differs\n");
            return 1;
        }
        if (a.nframes != b.nframes) {
            fprintf(stderr, "frame count differs: %d vs %d\n", a.nframes, b.nframes);
            return 1;
        }
        if (a.has_loop != b.has_loop || a.loop != b.loop) {
            fprintf(stderr, "loop differs\n");
            bad = 1;
        }
        for (int i = 0; i < a.nframes; i++)
            if (a.f[i].delay != b.f[i].delay) {
                fprintf(stderr, "delay of frame %d differs\n", i);
                bad = 1;
            }
        CmpCtx c = {&b, (size_t)a.W * a.H * 4, NULL, argc >= 5 ? atoi(argv[4]) : 0, 0, 0};
        c.frames = malloc(c.sz * (size_t)a.nframes);
        composite(&a, store_cb, &c);
        composite(&b, cmp_cb, &c);
        if (c.diffs) {
            fprintf(stderr, "%lld pixel differences\n", c.diffs);
            bad = 1;
        }
        printf("frames=%d maxd2=%d %s\n", a.nframes, c.maxd2, bad ? "DIFFERENT" : "IDENTICAL");
        return bad;
    }
    fprintf(stderr, "bad command\n");
    return 2;
}
