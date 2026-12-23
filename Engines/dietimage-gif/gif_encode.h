/*
 * Part of Diet Image. Original implementation.
 *
 * gif_encode.h - serialises an already LZW-compressed frame list into a GIF
 * file (header, logical screen, colour tables, looping extension, kept
 * extensions, graphic control extensions, image blocks, trailer).
 */
#ifndef DIETIMAGE_GIF_ENCODE_H
#define DIETIMAGE_GIF_ENCODE_H

#include "gif_decode.h"

typedef struct {
    int x, y, w, h;
    int write_gce;
    int disposal;
    int delay;
    int tindex;                   /* -1: no transparency flag */
    int interlace;                /* rows in lzw are in interlaced order */
    int local_bits;               /* 0: frame uses the global table */
    const uint32_t *local_colors; /* local_count entries, padded with black */
    int local_count;
    int mcs;
    const uint8_t *lzw;           /* raw LZW code stream */
    size_t lzw_len;
} EncFrame;

typedef struct {
    int width, height;
    int gct_bits;                 /* 0: no global colour table */
    const uint32_t *gct;
    int gct_count;
    int bg_index;
    int has_loop;
    int loop_count;
    int loop_animexts;            /* write the ANIMEXTS1.0 identifier instead of NETSCAPE2.0 */
    const GifExt *const *exts;
    int nexts;
    const EncFrame *frames;
    int nframes;
} EncGif;

void gif_write(const EncGif *e, ByteBuf *out);

/* Bytes needed to store n payload bytes as GIF sub-blocks incl. terminator. */
size_t gif_subblocks_size(size_t n);

#endif
