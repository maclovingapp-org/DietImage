/*
 * Part of Diet Image. Original implementation.
 *
 * lzw_selftest.c - round-trip tests for the engine's LZW coder: every clear
 * policy and minimum code size with random, run-heavy and constant data, and
 * the lossy coder (the decoded stream must equal the reported choices, and
 * every choice must respect the error budget and the transparency rules).
 * Exit status 0 when all tests pass.
 */
#include "lzw.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint32_t rs = 7;
static uint32_t rnd(void)
{
    rs ^= rs << 13;
    rs ^= rs >> 17;
    rs ^= rs << 5;
    return rs;
}

static int dist2(uint32_t a, uint32_t b)
{
    int dr = (int)((a >> 16) & 255) - (int)((b >> 16) & 255);
    int dg = (int)((a >> 8) & 255) - (int)((b >> 8) & 255);
    int db = (int)(a & 255) - (int)(b & 255);
    return dr * dr + dg * dg + db * db;
}

int main(void)
{
    int fails = 0, tests = 0;
    const LzwParams policies[5] = {
        {LZW_CLEAR_WHEN_FULL, 0.0, 0}, {LZW_DEFER_CLEAR, 0.85, 512}, {LZW_DEFER_CLEAR, 0.70, 512},
        {LZW_DEFER_CLEAR, 0.95, 256},  {LZW_DEFER_CLEAR, 0.0, 0},
    };
    for (int t = 0; t < 300; t++) {
        const int mcs = 2 + t % 7;
        const int ncol = 1 << mcs;
        const int used = 1 + (int)(rnd() % (uint32_t)ncol);
        const size_t n = rnd() % (t % 10 == 0 ? 400000u : 30000u);
        const int mode = t % 4;
        uint8_t *px = malloc(n + 1);
        for (size_t i = 0; i < n; i++) {
            if (mode == 0)
                px[i] = (uint8_t)(rnd() % (uint32_t)used);
            else if (mode == 1)
                px[i] = (uint8_t)((i / (1 + rnd() % 50)) % (size_t)used);
            else if (mode == 2)
                px[i] = (rnd() % 100 < 95 && i) ? px[i - 1] : (uint8_t)(rnd() % (uint32_t)used);
            else
                px[i] = 0;
        }

        /* lossless, every clear policy */
        for (int p = 0; p < 5; p++) {
            ByteBuf b;
            bb_init(&b);
            lzw_encode(px, n, mcs, &policies[p], &b);
            uint8_t *d = malloc(n + 1);
            int rc = lzw_decode(b.data, b.len, mcs, d, n);
            tests++;
            if (rc != LZW_OK || memcmp(d, px, n) != 0) {
                fails++;
                printf("FAIL lossless test %d policy %d rc=%d\n", t, p, rc);
            }
            free(d);
            bb_free(&b);
        }

        /* lossy */
        uint32_t pal[256];
        for (int i = 0; i < 256; i++)
            pal[i] = 0xFF000000u | (rnd() & 0xFFFFFFu);
        uint32_t *target = malloc(n * 4 + 4);
        int32_t *terr = malloc(n * 4 + 4);
        uint8_t *chosen = malloc(n + 1);
        const int T = (t % 3 == 0) ? used - 1 : -1;
        for (size_t i = 0; i < n; i++) {
            int is_t = T >= 0 && px[i] == T;
            target[i] = is_t ? 0 : pal[px[i]];
            terr[i] = is_t ? 0 : ((T >= 0 && rnd() % 3 == 0) ? 50 : -1);
        }
        LzwLossyInput in = {n, px, target, terr, pal, used, T, (int)(rnd() % 3000), (int)(1 + rnd() % 500), chosen};
        ByteBuf b;
        bb_init(&b);
        lzw_encode_lossy(&in, mcs, &b);
        uint8_t *d = malloc(n + 1);
        int rc = lzw_decode(b.data, b.len, mcs, d, n);
        tests++;
        int bad = (rc != LZW_OK || memcmp(d, chosen, n) != 0) ? 1 : 0;
        for (size_t i = 0; i < n && !bad; i++) {
            int c = chosen[i];
            if (c == T) {
                if (terr[i] < 0)
                    bad = 2; /* transparent index where it is not allowed */
            } else if (!target[i]) {
                bad = 3; /* transparent pixel turned opaque */
            } else if (dist2(pal[c], target[i]) > in.tol2) {
                bad = 4; /* error budget exceeded */
            }
        }
        if (bad) {
            fails++;
            printf("FAIL lossy test %d rc=%d reason=%d\n", t, rc, bad);
        }
        free(d);
        bb_free(&b);
        free(px);
        free(target);
        free(terr);
        free(chosen);
    }
    printf("%d tests, %d failures\n", tests, fails);
    return fails != 0;
}
