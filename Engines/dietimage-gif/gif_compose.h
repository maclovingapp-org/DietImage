/*
 * Part of Diet Image. Original implementation.
 *
 * gif_compose.h - reference compositor implementing GIF89a disposal
 * semantics on an RGBA canvas (0 = fully transparent pixel).
 *
 * Model (matches Apple ImageIO and web browsers; see README):
 *  - the canvas starts fully transparent (the background colour index is not
 *    painted);
 *  - a frame's transparent-index pixels leave the canvas untouched;
 *  - disposal 0 (unspecified) and 1 (do not dispose) leave the frame in place;
 *  - disposal 2 (restore to background) clears the frame rectangle to
 *    transparent;
 *  - disposal 3 (restore to previous) restores the frame rectangle to what it
 *    was before the frame was drawn;
 *  - disposal values 4..7 are treated like 0;
 *  - frame rectangles are clipped to the logical screen.
 */
#ifndef DIETIMAGE_GIF_COMPOSE_H
#define DIETIMAGE_GIF_COMPOSE_H

#include "gif_decode.h"

typedef struct {
    int w, h;
    uint32_t *cv;     /* displayed canvas after the last comp_draw() */
    uint32_t *save;   /* saved rectangle for disposal 3 */
    int pend_disp;    /* disposal of the last drawn frame, applied lazily */
    int px0, py0, px1, py1;
} Compositor;

void comp_init(Compositor *c, int w, int h);
void comp_free(Compositor *c);
/* Applies the previous frame's disposal, then draws f. */
void comp_draw(Compositor *c, const GifFrame *f);

#endif
