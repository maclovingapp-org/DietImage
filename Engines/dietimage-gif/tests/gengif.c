/*
 * Part of Diet Image. Original implementation.
 *
 * gengif.c - deterministic GIF fixture generator for the dietimage-gif test
 * suite. It contains its own small GIF writer and LZW coder (independent of
 * the engine sources) with three coding modes:
 *   LIT   "uncompressed" LZW: literal codes only, clear before the code width
 *         would grow (valid, large - like naive encoders)
 *   REAL  greedy LZW, clear when the table is full
 *   NOCLR greedy LZW that never clears (exercises deferred-clear decoding)
 *
 * usage: gengif <outdir> [--huge]
 */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { LIT = 0, REAL = 1, NOCLR = 2 };

typedef struct {
    uint8_t *d;
    size_t n, cap;
} Buf;

static void put(Buf *b, const void *p, size_t n)
{
    if (b->n + n > b->cap) {
        size_t c = b->cap ? b->cap : 1024;
        while (c < b->n + n)
            c *= 2;
        b->d = realloc(b->d, c);
        if (!b->d) {
            fprintf(stderr, "oom\n");
            exit(1);
        }
        b->cap = c;
    }
    memcpy(b->d + b->n, p, n);
    b->n += n;
}
static void put8(Buf *b, int v)
{
    uint8_t c = (uint8_t)v;
    put(b, &c, 1);
}
static void put16(Buf *b, int v)
{
    put8(b, v & 255);
    put8(b, (v >> 8) & 255);
}

static uint32_t rs = 1;
static void seed(uint32_t s) { rs = s ? s : 1; }
static uint32_t rnd(void)
{
    rs ^= rs << 13;
    rs ^= rs >> 17;
    rs ^= rs << 5;
    return rs;
}

/* ---- bit packing ---- */
typedef struct {
    Buf *o;
    uint32_t acc;
    int nb;
} Bits;
static void bits_put(Bits *b, int code, int width)
{
    b->acc |= (uint32_t)code << b->nb;
    b->nb += width;
    while (b->nb >= 8) {
        put8(b->o, (int)(b->acc & 255));
        b->acc >>= 8;
        b->nb -= 8;
    }
}
static void bits_flush(Bits *b)
{
    if (b->nb)
        put8(b->o, (int)(b->acc & 255));
    b->acc = 0;
    b->nb = 0;
}

/* ---- independent LZW coder ---- */
static void lzw(Buf *raw, const uint8_t *px, size_t n, int m, int mode)
{
    Bits b = {raw, 0, 0};
    const int clear = 1 << m, eoi = clear + 1;
    if (mode == LIT) {
        const int per = (1 << m) - 2;
        int cnt = 0;
        bits_put(&b, clear, m + 1);
        for (size_t i = 0; i < n; i++) {
            if (cnt == per) {
                bits_put(&b, clear, m + 1);
                cnt = 0;
            }
            bits_put(&b, px[i], m + 1);
            cnt++;
        }
        bits_put(&b, eoi, m + 1);
        bits_flush(&b);
        return;
    }
    /* child/sibling trie, linear sibling search */
    static int child[4096], sib[4096];
    static uint8_t ch[4096];
    int width = m + 1, avail = eoi + 1;
    for (int i = 0; i < 4096; i++)
        child[i] = -1;
    bits_put(&b, clear, width);
    if (n == 0) {
        bits_put(&b, eoi, width);
        bits_flush(&b);
        return;
    }
    int cur = px[0];
    for (size_t i = 1; i < n; i++) {
        int c = px[i];
        int k = child[cur];
        while (k >= 0 && ch[k] != c)
            k = sib[k];
        if (k >= 0) {
            cur = k;
            continue;
        }
        bits_put(&b, cur, width);
        if (avail < 4096) {
            ch[avail] = (uint8_t)c;
            child[avail] = -1;
            sib[avail] = child[cur];
            child[cur] = avail;
            /* the decoder will widen once its table reaches 1<<width; it
             * lags one entry behind us */
            if (avail == (1 << width) && width < 12)
                width++;
            avail++;
        } else if (mode == REAL) {
            bits_put(&b, clear, width);
            width = m + 1;
            avail = eoi + 1;
            for (int j = 0; j < 4096; j++)
                child[j] = -1;
        }
        cur = c;
    }
    bits_put(&b, cur, width);
    if (avail < 4096 && avail == (1 << width) && width < 12)
        width++;
    bits_put(&b, eoi, width);
    bits_flush(&b);
}

/* ---- GIF writer ---- */
static void gif_begin(Buf *b, int v89, int W, int H, int gct_bits, const uint32_t *gct, int bg)
{
    put(b, v89 ? "GIF89a" : "GIF87a", 6);
    put16(b, W);
    put16(b, H);
    if (gct_bits) {
        put8(b, 0x80 | ((gct_bits - 1) << 4) | (gct_bits - 1));
        put8(b, bg);
        put8(b, 0);
        for (int i = 0; i < (1 << gct_bits); i++) {
            put8(b, (int)((gct[i] >> 16) & 255));
            put8(b, (int)((gct[i] >> 8) & 255));
            put8(b, (int)(gct[i] & 255));
        }
    } else {
        put8(b, 0x70);
        put8(b, 0);
        put8(b, 0);
    }
}
static void gif_loop(Buf *b, const char *id, int loops)
{
    put8(b, 0x21);
    put8(b, 0xFF);
    put8(b, 11);
    put(b, id, 11);
    put8(b, 3);
    put8(b, 1);
    put16(b, loops);
    put8(b, 0);
}
static void subblocks(Buf *b, const uint8_t *d, size_t n, int maxsb)
{
    while (n) {
        size_t k = n > (size_t)maxsb ? (size_t)maxsb : n;
        put8(b, (int)k);
        put(b, d, k);
        d += k;
        n -= k;
    }
    put8(b, 0);
}
static void gif_comment(Buf *b, const char *s)
{
    put8(b, 0x21);
    put8(b, 0xFE);
    subblocks(b, (const uint8_t *)s, strlen(s), 255);
}
static void gif_app(Buf *b, const char *id11, const char *data)
{
    put8(b, 0x21);
    put8(b, 0xFF);
    put8(b, 11);
    put(b, id11, 11);
    subblocks(b, (const uint8_t *)data, strlen(data), 255);
}
static void gif_xmp(Buf *b, const char *xml)
{
    put8(b, 0x21);
    put8(b, 0xFF);
    put8(b, 11);
    put(b, "XMP DataXMP", 11);
    put(b, xml, strlen(xml));
    put8(b, 1);
    for (int v = 255; v >= 0; v--)
        put8(b, v);
    put8(b, 0); /* 258-byte magic trailer ends with 0x00 0x00 */
}
static void gif_plaintext(Buf *b, const char *text)
{
    put8(b, 0x21);
    put8(b, 0x01);
    put8(b, 12);
    put16(b, 0);
    put16(b, 0);
    put16(b, 64);
    put16(b, 16);
    put8(b, 8);
    put8(b, 16);
    put8(b, 1);
    put8(b, 0);
    subblocks(b, (const uint8_t *)text, strlen(text), 255);
}

typedef struct {
    int x, y, w, h;
    int gce, disp, delay, tidx; /* tidx -1: none */
    int interlace;
    int lct_bits;
    const uint32_t *lct;
    const uint8_t *px; /* w*h, display order */
    int mode;
    int mcs; /* 0: automatic */
    int sb;  /* max sub-block size, 0: 255 */
} FrameSpec;

static void gif_frame(Buf *b, const FrameSpec *f, int table_bits)
{
    if (f->gce) {
        put8(b, 0x21);
        put8(b, 0xF9);
        put8(b, 4);
        put8(b, (f->disp << 2) | (f->tidx >= 0 ? 1 : 0));
        put16(b, f->delay);
        put8(b, f->tidx >= 0 ? f->tidx : 0);
        put8(b, 0);
    }
    put8(b, 0x2C);
    put16(b, f->x);
    put16(b, f->y);
    put16(b, f->w);
    put16(b, f->h);
    int packed = 0;
    if (f->lct_bits)
        packed |= 0x80 | (f->lct_bits - 1);
    if (f->interlace)
        packed |= 0x40;
    put8(b, packed);
    if (f->lct_bits) {
        for (int i = 0; i < (1 << f->lct_bits); i++) {
            put8(b, (int)((f->lct[i] >> 16) & 255));
            put8(b, (int)((f->lct[i] >> 8) & 255));
            put8(b, (int)(f->lct[i] & 255));
        }
        table_bits = f->lct_bits;
    }
    int m = f->mcs ? f->mcs : (table_bits < 2 ? 2 : table_bits);
    put8(b, m);
    size_t n = (size_t)f->w * f->h;
    uint8_t *stream = malloc(n ? n : 1);
    if (f->interlace) {
        static const int st[4] = {0, 4, 2, 1}, sp[4] = {8, 8, 4, 2};
        size_t k = 0;
        for (int p = 0; p < 4; p++)
            for (int r = st[p]; r < f->h; r += sp[p]) {
                memcpy(stream + k, f->px + (size_t)r * f->w, (size_t)f->w);
                k += (size_t)f->w;
            }
    } else if (n) {
        memcpy(stream, f->px, n);
    }
    Buf raw = {0};
    lzw(&raw, stream, n, m, f->mode);
    subblocks(b, raw.d, raw.n, f->sb ? f->sb : 255);
    free(raw.d);
    free(stream);
}

static void gif_end(Buf *b) { put8(b, 0x3B); }

static const char *g_dir;
static void save(const char *name, const Buf *b)
{
    char path[1024];
    snprintf(path, sizeof path, "%s/%s", g_dir, name);
    FILE *f = fopen(path, "wb");
    if (!f || fwrite(b->d, 1, b->n, f) != b->n) {
        fprintf(stderr, "cannot write %s\n", path);
        exit(1);
    }
    fclose(f);
}

static void rand_palette(uint32_t *pal, int n, uint32_t s)
{
    seed(s);
    for (int i = 0; i < n; i++) {
        uint32_t c;
        int dup;
        do {
            c = rnd() & 0xFFFFFF;
            dup = 0;
            for (int j = 0; j < i; j++)
                if (pal[j] == c)
                    dup = 1;
        } while (dup);
        pal[i] = c;
    }
}

static FrameSpec fs(int x, int y, int w, int h, const uint8_t *px)
{
    FrameSpec f;
    memset(&f, 0, sizeof f);
    f.x = x;
    f.y = y;
    f.w = w;
    f.h = h;
    f.px = px;
    f.tidx = -1;
    f.mode = REAL;
    return f;
}

/* ---------------- static images ---------------- */

static void make_statics(void)
{
    Buf b = {0};
    uint32_t pal[256];

    /* GIF87a, 2 colours, literal LZW */
    {
        int W = 61, H = 37;
        uint8_t *px = malloc(W * H);
        for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++)
                px[y * W + x] = (uint8_t)(((x / 3) + (y / 3)) & 1);
        pal[0] = 0x000000;
        pal[1] = 0xFFFFFF;
        b.n = 0;
        gif_begin(&b, 0, W, H, 1, pal, 0);
        FrameSpec f = fs(0, 0, W, H, px);
        f.mode = LIT;
        gif_frame(&b, &f, 1);
        gif_end(&b);
        save("s87_2c.gif", &b);
        free(px);
    }
    /* GIF89a, 4 colours with GCE */
    {
        int W = 64, H = 64;
        uint8_t *px = malloc(W * H);
        for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++)
                px[y * W + x] = (uint8_t)((x / 8 + y / 16) % 4);
        rand_palette(pal, 4, 11);
        b.n = 0;
        gif_begin(&b, 1, W, H, 2, pal, 0);
        FrameSpec f = fs(0, 0, W, H, px);
        f.gce = 1;
        gif_frame(&b, &f, 2);
        gif_end(&b);
        save("s89_4c.gif", &b);
        free(px);
    }
    /* 16 colours, blocks with noise, small sub-blocks */
    {
        int W = 100, H = 80;
        uint8_t *px = malloc(W * H);
        seed(5);
        for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++)
                px[y * W + x] = (uint8_t)(((x / 10) + (y / 10) * 3 + (rnd() % 7 == 0)) % 16);
        rand_palette(pal, 16, 12);
        b.n = 0;
        gif_begin(&b, 1, W, H, 4, pal, 0);
        FrameSpec f = fs(0, 0, W, H, px);
        f.sb = 100;
        gif_frame(&b, &f, 4);
        gif_end(&b);
        save("s_16c.gif", &b);
        /* same image without trailer */
        b.n--;
        save("s_missing_trailer.gif", &b);
        free(px);
    }
    /* 256-entry global table, 5 colours used */
    {
        int W = 90, H = 60;
        static const uint8_t used[5] = {3, 77, 150, 200, 255};
        uint8_t *px = malloc(W * H);
        for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++)
                px[y * W + x] = used[((x / 9) ^ (y / 7)) % 5];
        rand_palette(pal, 256, 13);
        b.n = 0;
        gif_begin(&b, 1, W, H, 8, pal, 0);
        FrameSpec f = fs(0, 0, W, H, px);
        f.mode = LIT;
        gif_frame(&b, &f, 8);
        gif_end(&b);
        save("s_oversized_gct.gif", &b);
        free(px);
    }
    /* transparency */
    {
        int W = 80, H = 80;
        uint8_t *px = malloc(W * H);
        for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++) {
                double d = sqrt((x - 40.0) * (x - 40.0) + (y - 40.0) * (y - 40.0));
                px[y * W + x] = d > 30 ? 3 : (uint8_t)((int)(d / 6) % 8 == 3 ? 4 : (int)(d / 6) % 8);
            }
        rand_palette(pal, 8, 14);
        b.n = 0;
        gif_begin(&b, 1, W, H, 3, pal, 3);
        FrameSpec f = fs(0, 0, W, H, px);
        f.gce = 1;
        f.tidx = 3;
        gif_frame(&b, &f, 3);
        gif_end(&b);
        save("s_transparent.gif", &b);
        free(px);
    }
    /* interlaced, odd height */
    {
        int W = 97, H = 71;
        uint8_t *px = malloc(W * H);
        for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++)
                px[y * W + x] = (uint8_t)(((x * 16) / W + y / 9) % 16);
        rand_palette(pal, 16, 15);
        b.n = 0;
        gif_begin(&b, 1, W, H, 4, pal, 0);
        FrameSpec f = fs(0, 0, W, H, px);
        f.interlace = 1;
        gif_frame(&b, &f, 4);
        gif_end(&b);
        save("s_interlaced.gif", &b);
        free(px);
    }
    /* 1x1 */
    {
        uint8_t px[1] = {1};
        pal[0] = 0x102030;
        pal[1] = 0xA0B0C0;
        b.n = 0;
        gif_begin(&b, 1, 1, 1, 1, pal, 0);
        FrameSpec f = fs(0, 0, 1, 1, px);
        gif_frame(&b, &f, 1);
        gif_end(&b);
        save("s_1x1.gif", &b);
    }
    /* duplicate colours in the table, both used */
    {
        int W = 40, H = 30;
        uint8_t *px = malloc(W * H);
        for (int i = 0; i < W * H; i++)
            px[i] = (uint8_t)(i % 4);
        pal[0] = 0xFF0000;
        pal[1] = 0x00FF00;
        pal[2] = 0xFF0000;
        pal[3] = 0x00FF00;
        b.n = 0;
        gif_begin(&b, 1, W, H, 2, pal, 0);
        FrameSpec f = fs(0, 0, W, H, px);
        gif_frame(&b, &f, 2);
        gif_end(&b);
        save("s_dupcolors.gif", &b);
        free(px);
    }
    /* never-clearing LZW stream (deferred clear), 4 colours noise */
    {
        int W = 256, H = 256;
        uint8_t *px = malloc(W * H);
        seed(77);
        for (int i = 0; i < W * H; i++)
            px[i] = (uint8_t)(rnd() % 4);
        rand_palette(pal, 4, 16);
        b.n = 0;
        gif_begin(&b, 1, W, H, 2, pal, 0);
        FrameSpec f = fs(0, 0, W, H, px);
        f.mode = NOCLR;
        gif_frame(&b, &f, 2);
        gif_end(&b);
        save("s_deferred_clear.gif", &b);
        free(px);
    }
    /* 2 colours coded with min code size 8 */
    {
        int W = 50, H = 50;
        uint8_t *px = malloc(W * H);
        for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++)
                px[y * W + x] = (uint8_t)((x * y / 7) & 1);
        pal[0] = 0x224466;
        pal[1] = 0xEEDDCC;
        b.n = 0;
        gif_begin(&b, 1, W, H, 1, pal, 0);
        FrameSpec f = fs(0, 0, W, H, px);
        f.mcs = 8;
        gif_frame(&b, &f, 1);
        gif_end(&b);
        save("s_bigmcs.gif", &b);
        free(px);
    }
    free(b.d);
}

/* ---------------- animations ---------------- */

static void sprite(uint8_t *px, int w, int h, int base, int tidx, int phase)
{
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            int corner = (x < 3 && y < 3) || (x >= w - 3 && y >= h - 3);
            px[y * w + x] = corner ? (uint8_t)tidx : (uint8_t)(base + ((x + y + phase) / 4) % 4);
        }
}

static void make_disposal_anims(void)
{
    uint32_t pal[16];
    rand_palette(pal, 16, 21);
    const int W = 120, H = 90;
    uint8_t *bgpx = malloc(W * H);
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++)
            bgpx[y * W + x] = (uint8_t)(8 + ((x / 15 + y / 15) % 4));
    uint8_t sp[20 * 16];
    for (int d = 0; d < 4; d++) {
        Buf b = {0};
        gif_begin(&b, 1, W, H, 4, pal, 5);
        gif_loop(&b, "NETSCAPE2.0", 0);
        FrameSpec f = fs(0, 0, W, H, bgpx);
        f.gce = 1;
        f.delay = 8;
        f.disp = d == 2 ? 1 : d; /* background stays */
        gif_frame(&b, &f, 4);
        for (int k = 0; k < 7; k++) {
            sprite(sp, 20, 16, 1, 0, k);
            FrameSpec s = fs(10 + 12 * k, 5 + 9 * k, 20, 16, sp);
            s.gce = 1;
            s.delay = 8;
            s.disp = d;
            s.tidx = 0;
            gif_frame(&b, &s, 4);
        }
        gif_end(&b);
        char name[64];
        snprintf(name, sizeof name, "a_disp%d.gif", d);
        save(name, &b);
        free(b.d);
    }
    /* partial first frame; sprites with restore-to-background: areas become
     * transparent again; bg index points at a distinct colour */
    {
        Buf b = {0};
        gif_begin(&b, 1, W, H, 4, pal, 7);
        gif_loop(&b, "NETSCAPE2.0", 0);
        uint8_t *part = malloc(60 * 40);
        for (int i = 0; i < 60 * 40; i++)
            part[i] = (uint8_t)(9 + (i / 7) % 3);
        FrameSpec f = fs(30, 20, 60, 40, part);
        f.gce = 1;
        f.delay = 10;
        f.disp = 2;
        gif_frame(&b, &f, 4);
        for (int k = 0; k < 6; k++) {
            sprite(sp, 20, 16, 1, 0, k);
            FrameSpec s = fs(5 + 15 * k, 10 + 10 * k, 20, 16, sp);
            s.gce = 1;
            s.delay = 10;
            s.disp = (k % 2) ? 2 : 1;
            s.tidx = 0;
            gif_frame(&b, &s, 4);
        }
        gif_end(&b);
        save("a_disp2_partial.gif", &b);
        free(b.d);
        free(part);
    }
    /* first frame smaller than the canvas, non-zero background index */
    {
        Buf b = {0};
        gif_begin(&b, 1, 80, 60, 4, pal, 2);
        uint8_t *p1 = malloc(40 * 30);
        for (int i = 0; i < 40 * 30; i++)
            p1[i] = (uint8_t)(4 + i % 3);
        FrameSpec f = fs(20, 15, 40, 30, p1);
        f.gce = 1;
        f.delay = 20;
        gif_frame(&b, &f, 4);
        uint8_t p2[100];
        for (int i = 0; i < 100; i++)
            p2[i] = (uint8_t)(12 + i % 2);
        FrameSpec g2 = fs(0, 0, 10, 10, p2);
        g2.gce = 1;
        g2.delay = 20;
        gif_frame(&b, &g2, 4);
        gif_end(&b);
        save("a_bg_first_partial.gif", &b);
        free(b.d);
        free(p1);
    }
    free(bgpx);
}

static void make_mixed(void)
{
    const int W = 150, H = 100;
    uint32_t gpal[32], lpal[32];
    rand_palette(gpal, 32, 31);
    Buf b = {0};
    gif_begin(&b, 1, W, H, 5, gpal, 0);
    gif_loop(&b, "NETSCAPE2.0", 0);
    uint8_t *px = malloc(W * H);
    seed(1234);
    for (int k = 0; k < 25; k++) {
        int w = k == 0 ? W : 10 + (int)(rnd() % 90);
        int h = k == 0 ? H : 10 + (int)(rnd() % 60);
        int x = k == 0 ? 0 : (int)(rnd() % (W - w + 1));
        int y = k == 0 ? 0 : (int)(rnd() % (H - h + 1));
        int tidx = (k % 3 == 1) ? (int)(rnd() % 32) : -1;
        int base = (int)(rnd() % 20);
        for (int yy = 0; yy < h; yy++)
            for (int xx = 0; xx < w; xx++) {
                int v = (base + xx / 5 + yy / 3) % 32;
                if (tidx >= 0 && ((xx / 4 + yy / 4) % 3 == 0))
                    v = tidx;
                else if (tidx >= 0 && v == tidx)
                    v = (v + 1) % 32;
                px[yy * w + xx] = (uint8_t)v;
            }
        FrameSpec f = fs(x, y, w, h, px);
        f.gce = 1;
        f.delay = 3 + k % 5;
        f.disp = (int)(rnd() % 4);
        f.tidx = tidx;
        if (k % 4 == 2) {
            rand_palette(lpal, 32, 500 + k);
            f.lct_bits = 5;
            f.lct = lpal;
        }
        f.mode = (k % 2) ? REAL : LIT;
        gif_frame(&b, &f, 5);
    }
    gif_end(&b);
    save("a_mixed.gif", &b);
    free(b.d);
    free(px);
}

static void make_mostly_static(void)
{
    const int W = 200, H = 150, N = 30;
    uint32_t pal[64];
    rand_palette(pal, 64, 41);
    Buf b = {0};
    gif_begin(&b, 1, W, H, 6, pal, 0);
    gif_loop(&b, "NETSCAPE2.0", 0);
    uint8_t *px = malloc(W * H);
    for (int k = 0; k < N; k++) {
        for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++)
                px[y * W + x] = (uint8_t)(((x / 8) * 7 + (y / 6) * 3) % 48);
        int bx = 10 + k * 5, by = 60 + (int)(20 * sin(k * 0.4));
        for (int y = 0; y < 16; y++)
            for (int x = 0; x < 16; x++)
                px[(by + y) * W + bx + x] = (uint8_t)(48 + (x + y + k) % 8);
        for (int y = 5; y < 15; y++)
            for (int x = 170; x < 195; x++)
                px[y * W + x] = (uint8_t)(56 + (k + x / 5) % 8);
        FrameSpec f = fs(0, 0, W, H, px);
        f.gce = 1;
        f.delay = 5;
        f.mode = LIT;
        gif_frame(&b, &f, 6);
    }
    gif_end(&b);
    save("a_mostly_static.gif", &b);
    free(b.d);
    free(px);
}

static void small_anim(const char *name, const char *loop_id, int loops, const int *delays, int nframes,
                       int with_gce)
{
    const int W = 48, H = 32;
    uint32_t pal[8];
    rand_palette(pal, 8, 51);
    Buf b = {0};
    gif_begin(&b, 1, W, H, 3, pal, 0);
    if (loop_id)
        gif_loop(&b, loop_id, loops);
    uint8_t px[48 * 32];
    for (int k = 0; k < nframes; k++) {
        for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++)
                px[y * W + x] = (uint8_t)(((x + k * 3) / 6 + y / 8) % 8);
        FrameSpec f = fs(0, 0, W, H, px);
        f.gce = with_gce;
        f.delay = delays ? delays[k] : 10;
        gif_frame(&b, &f, 3);
    }
    gif_end(&b);
    save(name, &b);
    free(b.d);
}

static void make_loops_delays(void)
{
    small_anim("a_loop0.gif", "NETSCAPE2.0", 0, NULL, 3, 1);
    small_anim("a_loop3.gif", "NETSCAPE2.0", 3, NULL, 3, 1);
    small_anim("a_noloop.gif", NULL, 0, NULL, 3, 1);
    small_anim("a_animexts.gif", "ANIMEXTS1.0", 2, NULL, 3, 1);
    static const int delays[8] = {0, 1, 2, 5, 10, 50, 100, 1000};
    small_anim("a_delays.gif", "NETSCAPE2.0", 0, delays, 8, 1);
    small_anim("a_nogce.gif", "NETSCAPE2.0", 0, NULL, 4, 0);
    static const int same[5] = {20, 20, 20, 20, 20};
    /* identical frames: build separately */
    {
        const int W = 40, H = 40;
        uint32_t pal[4];
        rand_palette(pal, 4, 61);
        Buf b = {0};
        gif_begin(&b, 1, W, H, 2, pal, 0);
        gif_loop(&b, "NETSCAPE2.0", 0);
        uint8_t px[40 * 40];
        for (int i = 0; i < W * H; i++)
            px[i] = (uint8_t)((i / 13) % 4);
        for (int k = 0; k < 5; k++) {
            FrameSpec f = fs(0, 0, W, H, px);
            f.gce = 1;
            f.delay = same[k];
            gif_frame(&b, &f, 2);
        }
        gif_end(&b);
        save("a_identical.gif", &b);
        free(b.d);
    }
}

static void make_extensions(void)
{
    const int W = 64, H = 48;
    uint32_t pal[8];
    rand_palette(pal, 8, 71);
    Buf b = {0};
    gif_begin(&b, 1, W, H, 3, pal, 0);
    gif_comment(&b, "IMGMIN-COMMENT-ONE: created by the dietimage test generator");
    gif_loop(&b, "NETSCAPE2.0", 0);
    gif_xmp(&b, "<?xpacket begin='' id='W5M0MpCehiHzreSzNTczkc9d'?><x:xmpmeta xmlns:x='adobe:ns:meta/'>"
                "<rdf:RDF xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'/></x:xmpmeta>"
                "<?xpacket end='w'?>");
    gif_app(&b, "IMGMTEST1.0", "IMGMIN-APPDATA-PAYLOAD 0123456789");
    gif_plaintext(&b, "plain text block");
    uint8_t px[64 * 48];
    for (int k = 0; k < 3; k++) {
        for (int i = 0; i < W * H; i++)
            px[i] = (uint8_t)(((i % W) / 8 + (i / W) / 8 + k) % 8);
        FrameSpec f = fs(0, 0, W, H, px);
        f.gce = 1;
        f.delay = 15;
        gif_frame(&b, &f, 3);
        if (k == 0)
            gif_comment(&b, "IMGMIN-COMMENT-TWO between frames");
    }
    gif_end(&b);
    save("a_extensions.gif", &b);
    free(b.d);
}

static void make_many_colors(void)
{
    const int W = 64, H = 64;
    uint32_t lpal[256];
    Buf b = {0};
    gif_begin(&b, 1, W, H, 0, NULL, 0);
    gif_loop(&b, "NETSCAPE2.0", 0);
    uint8_t px[64 * 64];
    for (int k = 0; k < 4; k++) {
        rand_palette(lpal, 256, 900 + k);
        seed(300 + k);
        for (int i = 0; i < W * H; i++)
            px[i] = (uint8_t)(i < 256 ? i : rnd() % 256);
        FrameSpec f = fs(0, 0, W, H, px);
        f.gce = 1;
        f.delay = 10;
        f.lct_bits = 8;
        f.lct = lpal;
        gif_frame(&b, &f, 8);
    }
    gif_end(&b);
    save("a_many_colors.gif", &b);
    free(b.d);
}

static void make_local_tables(void)
{
    const int W = 100, H = 60;
    uint32_t lpal[32];
    Buf b = {0};
    gif_begin(&b, 1, W, H, 0, NULL, 0);
    gif_loop(&b, "NETSCAPE2.0", 0);
    uint8_t *px = malloc(W * H);
    for (int k = 0; k < 6; k++) {
        rand_palette(lpal, 32, 800 + k);
        for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++)
                px[y * W + x] = (uint8_t)((x / 10 + (y / 10) * 5 + k) % 20); /* 20 of 32 used */
        FrameSpec f = fs(0, 0, W, H, px);
        f.gce = 1;
        f.delay = 10;
        f.lct_bits = 5;
        f.lct = lpal;
        gif_frame(&b, &f, 5);
    }
    gif_end(&b);
    save("a_local_tables.gif", &b);
    free(b.d);
    free(px);
}

static void make_interlaced_anim(void)
{
    const int W = 90, H = 70;
    uint32_t pal[16];
    rand_palette(pal, 16, 91);
    Buf b = {0};
    gif_begin(&b, 1, W, H, 4, pal, 0);
    gif_loop(&b, "NETSCAPE2.0", 0);
    uint8_t *px = malloc(W * H);
    for (int k = 0; k < 5; k++) {
        int w = k == 0 ? W : 30 + k * 5, h = k == 0 ? H : 21 + k * 3;
        for (int i = 0; i < w * h; i++)
            px[i] = (uint8_t)((i % w / 6 + i / w / 5 + k) % 16);
        FrameSpec f = fs(k == 0 ? 0 : k * 9, k == 0 ? 0 : k * 7, w, h, px);
        f.gce = 1;
        f.delay = 12;
        f.interlace = 1;
        gif_frame(&b, &f, 4);
    }
    gif_end(&b);
    save("a_interlaced.gif", &b);
    free(b.d);
    free(px);
}

static void make_transparent_holes(void)
{
    const int W = 100, H = 100;
    uint32_t pal[16];
    rand_palette(pal, 16, 101);
    Buf b = {0};
    gif_begin(&b, 1, W, H, 4, pal, 0);
    gif_loop(&b, "NETSCAPE2.0", 0);
    uint8_t *px = malloc(W * H);
    /* 0: full canvas with a transparent disc, disposal 2 */
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++)
            px[y * W + x] = ((x - 50) * (x - 50) + (y - 50) * (y - 50) < 400) ? 15 : (uint8_t)(1 + (x / 10) % 5);
    FrameSpec f = fs(0, 0, W, H, px);
    f.gce = 1;
    f.delay = 10;
    f.disp = 2;
    f.tidx = 15;
    gif_frame(&b, &f, 4);
    /* 1: partial opaque with transparent stripes, restore previous */
    for (int y = 0; y < 50; y++)
        for (int x = 0; x < 50; x++)
            px[y * 50 + x] = (y / 5) % 2 ? 15 : (uint8_t)(6 + x / 10);
    f = fs(25, 25, 50, 50, px);
    f.gce = 1;
    f.delay = 10;
    f.disp = 3;
    f.tidx = 15;
    gif_frame(&b, &f, 4);
    /* 2: small sprite, keep */
    for (int i = 0; i < 20 * 20; i++)
        px[i] = (uint8_t)(11 + i % 3);
    f = fs(70, 5, 20, 20, px);
    f.gce = 1;
    f.delay = 10;
    f.disp = 1;
    gif_frame(&b, &f, 4);
    /* 3: full canvas, transparent except a band, restore background */
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++)
            px[y * W + x] = (y >= 40 && y < 60) ? (uint8_t)(1 + x % 4) : 15;
    f = fs(0, 0, W, H, px);
    f.gce = 1;
    f.delay = 10;
    f.disp = 2;
    f.tidx = 15;
    gif_frame(&b, &f, 4);
    /* 4: partial */
    for (int i = 0; i < 30 * 30; i++)
        px[i] = (uint8_t)(7 + (i / 30) % 4);
    f = fs(60, 60, 30, 30, px);
    f.gce = 1;
    f.delay = 10;
    f.disp = 0;
    gif_frame(&b, &f, 4);
    gif_end(&b);
    save("a_transparent_holes.gif", &b);
    free(b.d);
    free(px);
}


static void make_edge_frames(void)
{
    uint32_t pal[8];
    rand_palette(pal, 8, 121);
    /* second frame extends beyond the logical screen (clipped) */
    {
        Buf b = {0};
        gif_begin(&b, 1, 60, 40, 3, pal, 0);
        gif_loop(&b, "NETSCAPE2.0", 0);
        uint8_t px[60 * 40];
        for (int i = 0; i < 60 * 40; i++)
            px[i] = (uint8_t)((i % 60) / 10 % 4);
        FrameSpec f = fs(0, 0, 60, 40, px);
        f.gce = 1;
        f.delay = 10;
        gif_frame(&b, &f, 3);
        for (int i = 0; i < 20 * 20; i++)
            px[i] = (uint8_t)(4 + (i / 20) % 3);
        f = fs(50, 30, 20, 20, px);
        f.gce = 1;
        f.delay = 10;
        gif_frame(&b, &f, 3);
        gif_end(&b);
        save("a_oob_frame.gif", &b);
        free(b.d);
    }
    /* a zero-sized frame between two normal frames */
    {
        Buf b = {0};
        gif_begin(&b, 1, 30, 20, 3, pal, 0);
        gif_loop(&b, "NETSCAPE2.0", 0);
        uint8_t px[30 * 20];
        for (int i = 0; i < 30 * 20; i++)
            px[i] = (uint8_t)((i / 7) % 5);
        FrameSpec f = fs(0, 0, 30, 20, px);
        f.gce = 1;
        f.delay = 10;
        gif_frame(&b, &f, 3);
        f = fs(5, 5, 0, 0, px);
        f.gce = 1;
        f.delay = 10;
        gif_frame(&b, &f, 3);
        for (int i = 0; i < 10 * 10; i++)
            px[i] = 6;
        f = fs(10, 5, 10, 10, px);
        f.gce = 1;
        f.delay = 10;
        gif_frame(&b, &f, 3);
        gif_end(&b);
        save("a_zero_frame.gif", &b);
        free(b.d);
    }
}


/* frames without graphic control extensions, mostly static canvas */
static void make_nogce_static(void)
{
    const int W = 96, H = 64;
    uint32_t pal[16];
    rand_palette(pal, 16, 131);
    Buf b = {0};
    gif_begin(&b, 1, W, H, 4, pal, 0);
    gif_loop(&b, "NETSCAPE2.0", 0);
    uint8_t *px = malloc(W * H);
    for (int k = 0; k < 6; k++) {
        for (int i = 0; i < W * H; i++)
            px[i] = (uint8_t)(((i % W) / 6 + (i / W) / 4) % 12);
        for (int y = 20; y < 36; y++)
            for (int x = 10 + k * 12; x < 26 + k * 12; x++)
                px[y * W + x] = (uint8_t)(12 + (x + y) % 4);
        FrameSpec f = fs(0, 0, W, H, px);
        f.mode = LIT;
        gif_frame(&b, &f, 4);
    }
    gif_end(&b);
    save("a_nogce_static.gif", &b);
    free(b.d);
    free(px);
}

static void make_large(const char *name, int W, int H, int N)
{
    uint32_t pal[256];
    for (int i = 0; i < 192; i++) {
        int r = i, g = (i * 3) % 256, bl = 255 - i;
        pal[i] = (uint32_t)(r << 16 | g << 8 | bl);
    }
    rand_palette(pal + 192, 64, 111);
    Buf b = {0};
    gif_begin(&b, 1, W, H, 8, pal, 0);
    gif_loop(&b, "NETSCAPE2.0", 0);
    uint8_t *px = malloc((size_t)W * H);
    for (int k = 0; k < N; k++) {
        for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++)
                px[(size_t)y * W + x] = (uint8_t)(((x * 96) / W + (y * 96) / H) % 192);
        for (int c = 0; c < 4; c++) {
            double cxp = W * (0.2 + 0.2 * c) + 40 * cos(k * 0.2 + c);
            double cyp = H * 0.5 + (H * 0.3) * sin(k * 0.15 + c * 1.3);
            int r = 12 + 4 * c;
            for (int y = (int)cyp - r; y <= (int)cyp + r; y++)
                for (int x = (int)cxp - r; x <= (int)cxp + r; x++) {
                    if (x < 0 || y < 0 || x >= W || y >= H)
                        continue;
                    if ((x - cxp) * (x - cxp) + (y - cyp) * (y - cyp) <= r * r)
                        px[(size_t)y * W + x] = (uint8_t)(192 + c * 16 + ((x + y + k) / 3) % 16);
                }
        }
        FrameSpec f = fs(0, 0, W, H, px);
        f.gce = 1;
        f.delay = 4;
        gif_frame(&b, &f, 8);
    }
    gif_end(&b);
    save(name, &b);
    free(b.d);
    free(px);
}

static void make_bad(void)
{
    /* truncate a valid file inside image data */
    FILE *f;
    char path[1024];
    snprintf(path, sizeof path, "%s/a_mostly_static.gif", g_dir);
    f = fopen(path, "rb");
    if (!f)
        exit(1);
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    Buf b = {0};
    b.d = malloc((size_t)n);
    b.cap = (size_t)n;
    b.n = fread(b.d, 1, (size_t)n, f);
    fclose(f);
    Buf t = b;
    t.n = (size_t)(n * 6 / 10);
    save("bad_truncated.gif", &t);
    t.n = 900; /* inside the first frame */
    save("bad_truncated_first.gif", &t);
    t.n = 13 + 64 * 3 + 5; /* inside the header area */
    save("bad_truncated_header.gif", &t);
    free(b.d);

    Buf p = {0};
    static const uint8_t png[] = {0x89, 'P', 'N', 'G', 13, 10, 26, 10, 0, 0, 0, 13, 'I', 'H', 'D', 'R'};
    put(&p, png, sizeof png);
    for (int i = 0; i < 200; i++)
        put8(&p, i * 7);
    save("bad_notgif.gif", &p);
    p.n = 0;
    save("bad_empty.gif", &p);

    uint32_t pal[4] = {0, 0xFFFFFF, 0xFF0000, 0x00FF00};
    p.n = 0;
    gif_begin(&p, 1, 10, 10, 2, pal, 0);
    gif_end(&p);
    save("bad_noframes.gif", &p);

    /* invalid first code */
    p.n = 0;
    gif_begin(&p, 1, 10, 10, 2, pal, 0);
    put8(&p, 0x2C);
    put16(&p, 0);
    put16(&p, 0);
    put16(&p, 10);
    put16(&p, 10);
    put8(&p, 0);
    put8(&p, 2);
    static const uint8_t junk[] = {4, 0x04, 0xFF, 0xFF, 0xFF, 0};
    put(&p, junk, sizeof junk);
    gif_end(&p);
    save("bad_corrupt_lzw.gif", &p);

    /* end code before all pixels */
    p.n = 0;
    gif_begin(&p, 1, 10, 10, 2, pal, 0);
    FrameSpec fr = fs(0, 0, 10, 3, NULL);
    uint8_t few[30];
    memset(few, 1, sizeof few);
    fr.px = few;
    /* write a 10x10 descriptor but only 30 pixels of data */
    put8(&p, 0x2C);
    put16(&p, 0);
    put16(&p, 0);
    put16(&p, 10);
    put16(&p, 10);
    put8(&p, 0);
    put8(&p, 2);
    Buf raw = {0};
    lzw(&raw, few, 30, 2, REAL);
    subblocks(&p, raw.d, raw.n, 255);
    free(raw.d);
    gif_end(&p);
    save("bad_short_pixels.gif", &p);

    /* wrong signature version */
    p.n = 0;
    put(&p, "GIF88a", 6);
    for (int i = 0; i < 20; i++)
        put8(&p, 0);
    save("bad_version.gif", &p);
    free(p.d);
    (void)fr;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: gengif <outdir> [--huge]\n");
        return 2;
    }
    g_dir = argv[1];
    if (argc > 2 && strcmp(argv[2], "--huge") == 0) {
        make_large("perf_800x600x60.gif", 800, 600, 60);
        return 0;
    }
    make_statics();
    make_disposal_anims();
    make_mixed();
    make_mostly_static();
    make_loops_delays();
    make_extensions();
    make_many_colors();
    make_local_tables();
    make_interlaced_anim();
    make_transparent_holes();
    make_edge_frames();
    make_nogce_static();
    make_large("a_large_400x300x60.gif", 400, 300, 60);
    make_bad();
    return 0;
}
