/*
 * Part of Diet Image. Original implementation.
 *
 * gif_optimize.h - optimisation pipeline: plans output frames, builds colour
 * tables, LZW-encodes alternatives, assembles the smallest candidate and
 * self-verifies it against the input by exact compositing.
 */
#ifndef DIETIMAGE_GIF_OPTIMIZE_H
#define DIETIMAGE_GIF_OPTIMIZE_H

#include "gif_decode.h"

typedef enum { EFFORT_FAST = 0, EFFORT_NORMAL = 1, EFFORT_EXTRA = 2, EFFORT_MAX = 3 } Effort;

typedef struct {
    int effort;          /* Effort */
    int lossy;           /* 0..100, 0 = lossless */
    int keep_comments;
    int keep_app_ext;
    int keep_interlace;
} OptOptions;

typedef struct {
    ByteBuf gif;         /* the verified output file */
    char strategy[48];   /* e.g. "framediff+global" */
    int global_colors;   /* entries used in the output global colour table (0 = none) */
    int local_tables;    /* frames carrying a local colour table */
    double mean_error;   /* mean absolute per-channel error over all composited frames */
    int lossy_applied;   /* 1 if the written output is the lossy encoding */
} OptResult;

/* Returns IMGMIN_EXIT_OK, or IMGMIN_EXIT_VERIFY when no candidate passed
 * self-verification (err receives a short reason). */
int gif_optimize(const GifFile *g, const OptOptions *o, OptResult *r, char *err, size_t errlen);

/* Squared RGB error budget for a lossy level (0 for level 0). */
int gif_lossy_tol2(int level);

#endif
