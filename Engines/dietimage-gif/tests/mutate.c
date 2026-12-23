/*
 * Part of Diet Image. Original implementation.
 *
 * mutate.c - deterministic input mutator for the robustness tests.
 *
 *   mutate <in> <out> <seed>
 *
 * Applies 1-4 mutations of one kind chosen by the seed: bit flips, random
 * bytes, 0x00/0xFF bytes, or truncation at a random length.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static uint32_t rs;
static uint32_t rnd(void)
{
    rs ^= rs << 13;
    rs ^= rs >> 17;
    rs ^= rs << 5;
    return rs;
}

int main(int argc, char **argv)
{
    if (argc < 4)
        return 2;
    FILE *f = fopen(argv[1], "rb");
    if (!f)
        return 2;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (n <= 0)
        return 2;
    uint8_t *d = malloc((size_t)n);
    if (fread(d, 1, (size_t)n, f) != (size_t)n)
        return 2;
    fclose(f);
    rs = (uint32_t)strtoul(argv[3], NULL, 10) * 2654435761u + 1u;
    const int kind = (int)(rnd() % 4);
    const int count = 1 + (int)(rnd() % 4);
    long len = n;
    for (int m = 0; m < count; m++) {
        long p = (long)(rnd() % (uint32_t)n);
        switch (kind) {
        case 0: d[p] ^= (uint8_t)(1u << (rnd() % 8)); break;
        case 1: d[p] = (uint8_t)rnd(); break;
        case 2: d[p] = (rnd() & 1) ? 0x00 : 0xFF; break;
        default: len = 1 + (long)(rnd() % (uint32_t)n); break;
        }
    }
    f = fopen(argv[2], "wb");
    if (!f || fwrite(d, 1, (size_t)len, f) != (size_t)len)
        return 2;
    fclose(f);
    free(d);
    return 0;
}
