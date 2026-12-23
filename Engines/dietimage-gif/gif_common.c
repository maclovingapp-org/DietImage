/*
 * Part of Diet Image. Original implementation.
 *
 * gif_common.c - allocation helpers, byte buffer and colour hash map.
 */
#include "gif_common.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void (*g_oom_hook)(void) = NULL;

void imgmin_set_oom_hook(void (*hook)(void))
{
    g_oom_hook = hook;
}

static void out_of_memory(void)
{
    static const char msg[] = "dietimage-gif: error: out of memory\n";
    if (g_oom_hook)
        g_oom_hook();
    if (write(2, msg, sizeof msg - 1) < 0) {
        /* nothing else we can do */
    }
    _exit(IMGMIN_EXIT_INTERNAL);
}

void *xmalloc(size_t n)
{
    void *p = malloc(n ? n : 1);
    if (!p)
        out_of_memory();
    return p;
}

void *xcalloc(size_t n, size_t size)
{
    if (size && n > SIZE_MAX / size)
        out_of_memory();
    void *p = calloc(n ? n : 1, size ? size : 1);
    if (!p)
        out_of_memory();
    return p;
}

void *xrealloc(void *p, size_t n)
{
    void *q = realloc(p, n ? n : 1);
    if (!q)
        out_of_memory();
    return q;
}

void bb_init(ByteBuf *b)
{
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

void bb_free(ByteBuf *b)
{
    free(b->data);
    bb_init(b);
}

void bb_grow(ByteBuf *b, size_t extra)
{
    if (b->len + extra <= b->cap)
        return;
    size_t nc = b->cap ? b->cap : 256;
    while (nc < b->len + extra) {
        if (nc > SIZE_MAX / 2)
            out_of_memory();
        nc *= 2;
    }
    b->data = xrealloc(b->data, nc);
    b->cap = nc;
}

void bb_put(ByteBuf *b, const void *src, size_t n)
{
    if (!n)
        return;
    bb_grow(b, n);
    memcpy(b->data + b->len, src, n);
    b->len += n;
}

void bb_put_le16(ByteBuf *b, unsigned v)
{
    bb_putc(b, (uint8_t)(v & 0xFF));
    bb_putc(b, (uint8_t)((v >> 8) & 0xFF));
}

static inline uint32_t cm_hash(uint32_t k)
{
    k *= 0x9E3779B1u;
    return k ^ (k >> 16);
}

void cm_init(ColorMap *m, uint32_t expected)
{
    uint32_t cap = 64;
    while (cap < expected * 2u)
        cap <<= 1;
    m->cap = cap;
    m->count = 0;
    m->keys = xcalloc(cap, sizeof *m->keys);
    m->vals = xmalloc(cap * sizeof *m->vals);
}

void cm_free(ColorMap *m)
{
    free(m->keys);
    free(m->vals);
    m->keys = NULL;
    m->vals = NULL;
    m->cap = m->count = 0;
}

void cm_clear(ColorMap *m)
{
    if (m->count)
        memset(m->keys, 0, m->cap * sizeof *m->keys);
    m->count = 0;
}

int32_t cm_get(const ColorMap *m, uint32_t key)
{
    uint32_t mask = m->cap - 1;
    uint32_t h = cm_hash(key) & mask;
    for (;;) {
        uint32_t k = m->keys[h];
        if (k == key)
            return m->vals[h];
        if (k == 0)
            return -1;
        h = (h + 1) & mask;
    }
}

static void cm_rehash(ColorMap *m)
{
    uint32_t oc = m->cap;
    uint32_t *ok = m->keys;
    int32_t *ov = m->vals;
    m->cap = oc * 2;
    m->keys = xcalloc(m->cap, sizeof *m->keys);
    m->vals = xmalloc(m->cap * sizeof *m->vals);
    uint32_t mask = m->cap - 1;
    for (uint32_t i = 0; i < oc; i++) {
        if (!ok[i])
            continue;
        uint32_t h = cm_hash(ok[i]) & mask;
        while (m->keys[h])
            h = (h + 1) & mask;
        m->keys[h] = ok[i];
        m->vals[h] = ov[i];
    }
    free(ok);
    free(ov);
}

int cm_put(ColorMap *m, uint32_t key, int32_t val)
{
    if ((m->count + 1) * 2 > m->cap)
        cm_rehash(m);
    uint32_t mask = m->cap - 1;
    uint32_t h = cm_hash(key) & mask;
    for (;;) {
        uint32_t k = m->keys[h];
        if (k == key)
            return 0;
        if (k == 0)
            break;
        h = (h + 1) & mask;
    }
    m->keys[h] = key;
    m->vals[h] = val;
    m->count++;
    return 1;
}

int bits_for_count(int n)
{
    int b = 1;
    while ((1 << b) < n)
        b++;
    return b;
}
