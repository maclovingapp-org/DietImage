/*
 * Part of Diet Image. Original implementation.
 *
 * gif_encode.c - GIF stream writer.
 */
#include "gif_encode.h"

#include <string.h>

size_t gif_subblocks_size(size_t n)
{
    return n + (n + 254) / 255 + 1;
}

static void put_table(ByteBuf *o, const uint32_t *colors, int count, int bits)
{
    int size = 1 << bits;
    for (int i = 0; i < size; i++) {
        uint32_t c = i < count ? colors[i] : 0;
        bb_putc(o, (uint8_t)((c >> 16) & 0xFF));
        bb_putc(o, (uint8_t)((c >> 8) & 0xFF));
        bb_putc(o, (uint8_t)(c & 0xFF));
    }
}

static void put_subblocks(ByteBuf *o, const uint8_t *d, size_t n)
{
    while (n > 0) {
        size_t k = n > 255 ? 255 : n;
        bb_putc(o, (uint8_t)k);
        bb_put(o, d, k);
        d += k;
        n -= k;
    }
    bb_putc(o, 0);
}

void gif_write(const EncGif *e, ByteBuf *o)
{
    int need89 = e->has_loop || e->nexts > 0;
    for (int i = 0; i < e->nframes && !need89; i++)
        if (e->frames[i].write_gce)
            need89 = 1;

    bb_put(o, need89 ? "GIF89a" : "GIF87a", 6);
    bb_put_le16(o, (unsigned)e->width);
    bb_put_le16(o, (unsigned)e->height);
    if (e->gct_bits > 0) {
        int b = e->gct_bits - 1;
        bb_putc(o, (uint8_t)(0x80 | (b << 4) | b));
        bb_putc(o, (uint8_t)e->bg_index);
    } else {
        bb_putc(o, 0x70);
        bb_putc(o, 0);
    }
    bb_putc(o, 0); /* pixel aspect ratio: none */
    if (e->gct_bits > 0)
        put_table(o, e->gct, e->gct_count, e->gct_bits);

    if (e->has_loop) {
        static const uint8_t hdr[3] = {0x21, 0xFF, 0x0B};
        bb_put(o, hdr, 3);
        bb_put(o, e->loop_animexts ? "ANIMEXTS1.0" : "NETSCAPE2.0", 11);
        bb_putc(o, 3);
        bb_putc(o, 1);
        bb_put_le16(o, (unsigned)e->loop_count);
        bb_putc(o, 0);
    }
    for (int i = 0; i < e->nexts; i++)
        bb_put(o, e->exts[i]->data, e->exts[i]->len);

    for (int i = 0; i < e->nframes; i++) {
        const EncFrame *f = &e->frames[i];
        if (f->write_gce) {
            bb_putc(o, 0x21);
            bb_putc(o, 0xF9);
            bb_putc(o, 4);
            bb_putc(o, (uint8_t)(((f->disposal & 7) << 2) | (f->tindex >= 0 ? 1 : 0)));
            bb_put_le16(o, (unsigned)f->delay);
            bb_putc(o, (uint8_t)(f->tindex >= 0 ? f->tindex : 0));
            bb_putc(o, 0);
        }
        bb_putc(o, 0x2C);
        bb_put_le16(o, (unsigned)f->x);
        bb_put_le16(o, (unsigned)f->y);
        bb_put_le16(o, (unsigned)f->w);
        bb_put_le16(o, (unsigned)f->h);
        uint8_t packed = 0;
        if (f->local_bits > 0)
            packed |= (uint8_t)(0x80 | (f->local_bits - 1));
        if (f->interlace)
            packed |= 0x40;
        bb_putc(o, packed);
        if (f->local_bits > 0)
            put_table(o, f->local_colors, f->local_count, f->local_bits);
        bb_putc(o, (uint8_t)f->mcs);
        put_subblocks(o, f->lzw, f->lzw_len);
    }
    bb_putc(o, 0x3B);
}
