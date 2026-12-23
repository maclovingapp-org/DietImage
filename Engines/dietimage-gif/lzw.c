/*
 * Part of Diet Image. Original implementation.
 *
 * lzw.c - GIF LZW encoder (lossless and lossy) and decoder, written from the
 * GIF89a specification.
 *
 * Code-width bookkeeping (encoder and decoder must agree):
 *   The decoder adds dictionary entry `next` after every data code except the
 *   first one following a clear, and widens the code as soon as `next`
 *   reaches 1 << width (up to 12 bits). The encoder creates the same entry one
 *   code earlier (when it emits the code whose string is the entry's prefix),
 *   so it widens right after it has created entry number (1 << width). That
 *   keeps both sides in lockstep, including for the end-of-information code
 *   which the encoder writes after "virtually" creating the final entry.
 *   Once 4096 entries exist no more are added; the encoder may either emit a
 *   clear code immediately or keep coding with the frozen table ("deferred
 *   clear", allowed by the specification).
 */
#include "lzw.h"

#include <limits.h>
#include <stdlib.h>
#include <string.h>

#define LZW_MAX_CODES 4096
#define HASH_BITS 14
#define HASH_SIZE (1u << HASH_BITS)

typedef struct {
    ByteBuf *out;
    uint32_t acc;
    int nbits;
    int mcs;
    int clear;
    int eoi;
    int width;
    int next;
} EncState;

static void es_init(EncState *s, ByteBuf *out, int mcs)
{
    s->out = out;
    s->acc = 0;
    s->nbits = 0;
    s->mcs = mcs;
    s->clear = 1 << mcs;
    s->eoi = s->clear + 1;
    s->width = mcs + 1;
    s->next = s->eoi + 1;
}

static inline void es_put(EncState *s, unsigned code)
{
    s->acc |= (uint32_t)code << s->nbits;
    s->nbits += s->width;
    while (s->nbits >= 8) {
        bb_putc(s->out, (uint8_t)(s->acc & 0xFF));
        s->acc >>= 8;
        s->nbits -= 8;
    }
}

/* Registers the entry implied by the code just written. Returns its code, or
 * -1 when the table is already full. */
static inline int es_add(EncState *s)
{
    if (s->next >= LZW_MAX_CODES)
        return -1;
    int code = s->next++;
    if (code == (1 << s->width) && s->width < 12)
        s->width++;
    return code;
}

static inline void es_clear(EncState *s)
{
    es_put(s, (unsigned)s->clear);
    s->width = s->mcs + 1;
    s->next = s->eoi + 1;
}

static void es_finish(EncState *s)
{
    if (s->nbits > 0)
        bb_putc(s->out, (uint8_t)(s->acc & 0xFF));
    s->acc = 0;
    s->nbits = 0;
}

static inline uint32_t hash_slot(uint32_t key)
{
    return (key * 0x9E3779B1u) >> (32 - HASH_BITS);
}

void lzw_encode(const uint8_t *px, size_t n, int mcs, const LzwParams *params, ByteBuf *out)
{
    EncState s;
    es_init(&s, out, mcs);
    es_put(&s, (unsigned)s.clear);
    if (n == 0) {
        es_put(&s, (unsigned)s.eoi);
        es_finish(&s);
        return;
    }

    uint32_t *hk = xcalloc(HASH_SIZE, sizeof *hk);
    uint16_t *hv = xmalloc(HASH_SIZE * sizeof *hv);

    const int policy = params ? params->policy : LZW_CLEAR_WHEN_FULL;
    const double ratio = params ? params->ratio : 0.0;
    const unsigned window = (params && params->window) ? params->window : 512u;

    unsigned w = px[0];
    size_t wstart = 0;
    int full = 0;
    unsigned win_codes = 0;
    size_t win_pix = 0;
    double best_rate = 0.0;

    for (size_t i = 1; i < n; i++) {
        unsigned c = px[i];
        uint32_t key = (((uint32_t)w << 8) | c) + 1u;
        uint32_t h = hash_slot(key);
        uint32_t k;
        while ((k = hk[h]) != 0 && k != key)
            h = (h + 1) & (HASH_SIZE - 1);
        if (k == key) {
            w = hv[h];
            continue;
        }
        es_put(&s, w);
        int code = es_add(&s);
        if (code >= 0) {
            hk[h] = key;
            hv[h] = (uint16_t)code;
        } else if (policy == LZW_CLEAR_WHEN_FULL) {
            es_clear(&s);
            memset(hk, 0, HASH_SIZE * sizeof *hk);
        } else {
            if (!full) {
                full = 1;
                win_codes = 0;
                win_pix = 0;
                best_rate = 0.0;
            }
            win_codes++;
            win_pix += i - wstart;
            if (win_codes >= window) {
                double rate = (double)win_pix / (double)win_codes;
                if (rate > best_rate) {
                    best_rate = rate;
                } else if (ratio > 0.0 && rate < best_rate * ratio) {
                    es_clear(&s);
                    memset(hk, 0, HASH_SIZE * sizeof *hk);
                    full = 0;
                }
                win_codes = 0;
                win_pix = 0;
            }
        }
        w = c;
        wstart = i;
    }
    es_put(&s, w);
    (void)es_add(&s); /* mirror the decoder's final table update before EOI */
    es_put(&s, (unsigned)s.eoi);
    es_finish(&s);
    free(hk);
    free(hv);
}

static inline int lossy_err(const LzwLossyInput *in, size_t i, int c)
{
    if (c == in->tindex)
        return in->terr[i];
    uint32_t t = in->target[i];
    if (t == 0)
        return -1;
    int d = rgb_dist2(in->pal[c], t);
    return d <= in->tol2 ? d : -1;
}

/* Lossy LZW: longest-match search.
 *
 * The dictionary is kept as a trie (first-child / next-sibling lists plus a
 * parent link). At each position the encoder searches, depth first, for the
 * longest dictionary string whose characters are all acceptable for the
 * upcoming pixels (exact index, another palette colour within the error
 * budget, or the transparent index where keeping the pixel beneath is within
 * budget). The exact continuation is always explored first, so the result is
 * never shorter than a lossless greedy match; a per-string budget bounds the
 * number of alternative branches explored (including strings that start with
 * a non-exact but acceptable index). As in plain LZW, the dictionary entry created after emitting a
 * string is that string plus the first character of the next string. */

typedef struct {
    const LzwLossyInput *in;
    const int16_t *first_child;
    const int16_t *next_sib;
    const uint8_t *chr;
    size_t start;
    int best_len;
    int best_node;
    long best_err;
    int budget;
} LossySearch;

static void lossy_dfs(LossySearch *s, int node, int depth, long err)
{
    if (depth > s->best_len || (depth == s->best_len && err < s->best_err)) {
        s->best_len = depth;
        s->best_node = node;
        s->best_err = err;
    }
    const size_t p = s->start + (size_t)depth;
    if (p >= s->in->n || depth >= 4096)
        return;
    const int pref = s->in->pref[p];
    int exact = -1;
    for (int k = s->first_child[node]; k >= 0; k = s->next_sib[k]) {
        if (s->chr[k] == pref) {
            exact = k;
            break;
        }
    }
    if (exact >= 0) {
        int e = lossy_err(s->in, p, pref);
        lossy_dfs(s, exact, depth + 1, err + (e > 0 ? e : 0));
    }
    for (int k = s->first_child[node]; k >= 0 && s->budget > 0; k = s->next_sib[k]) {
        if (k == exact)
            continue;
        int e = lossy_err(s->in, p, s->chr[k]);
        if (e >= 0) {
            s->budget--;
            lossy_dfs(s, k, depth + 1, err + e);
        }
    }
}

void lzw_encode_lossy(const LzwLossyInput *in, int mcs, ByteBuf *out)
{
    EncState s;
    es_init(&s, out, mcs);
    es_put(&s, (unsigned)s.clear);
    const size_t n = in->n;
    if (n == 0) {
        es_put(&s, (unsigned)s.eoi);
        es_finish(&s);
        return;
    }

    int16_t *first_child = xmalloc(LZW_MAX_CODES * sizeof *first_child);
    int16_t *next_sib = xmalloc(LZW_MAX_CODES * sizeof *next_sib);
    int16_t *parent = xmalloc(LZW_MAX_CODES * sizeof *parent);
    uint8_t *chr = xmalloc(LZW_MAX_CODES);
    for (int r = 0; r < LZW_MAX_CODES; r++) {
        first_child[r] = -1;
        next_sib[r] = -1;
        parent[r] = -1;
        chr[r] = (uint8_t)r;
    }
    const int budget = in->search_budget > 0 ? in->search_budget : 64;
    const int npal = in->npal < s.clear ? in->npal : s.clear;

    /* neighbours[a] lists the palette indices whose colour is within the error
     * budget of colour a, so alternative starting indices are found quickly
     * when a pixel's target is exactly a palette colour. */
    int *nb_start = xcalloc((size_t)npal + 1, sizeof *nb_start);
    uint8_t *nb = xmalloc((size_t)npal * (size_t)npal + 1);
    {
        int cnt = 0;
        for (int a = 0; a < npal; a++) {
            nb_start[a] = cnt;
            if (a != in->tindex) {
                for (int b = 0; b < npal; b++)
                    if (b != a && b != in->tindex && rgb_dist2(in->pal[a], in->pal[b]) <= in->tol2)
                        nb[cnt++] = (uint8_t)b;
            }
        }
        nb_start[npal] = cnt;
    }

    int pending = -1, pending_prefix = -1;
    size_t i = 0, prev_start = 0;
    while (i < n) {
        if (pending >= 0) {
            /* Link the entry created by the previous emission. Its last
             * character is the first character of the string chosen now; it
             * can only be reached by a string that starts like the previous
             * one (the KwKwK case), so link it speculatively with that
             * character and correct it after the search if needed. */
            chr[pending] = in->chosen[prev_start];
            parent[pending] = (int16_t)pending_prefix;
            first_child[pending] = -1;
            next_sib[pending] = first_child[pending_prefix];
            first_child[pending_prefix] = (int16_t)pending;
        }
        LossySearch ls = {in, first_child, next_sib, chr, i, 0, -1, 0, budget};
        /* the exact index first, then every other acceptable starting index */
        const int pref0 = in->pref[i];
        const int e0 = lossy_err(in, i, pref0);
        lossy_dfs(&ls, pref0, 1, e0 > 0 ? e0 : 0);
        if (in->target[i] != 0 && pref0 != in->tindex && in->target[i] == in->pal[pref0]) {
            for (int j = nb_start[pref0]; j < nb_start[pref0 + 1] && ls.budget > 0; j++) {
                const int r = nb[j];
                if (first_child[r] < 0)
                    continue; /* a bare root cannot beat the exact one */
                ls.budget--;
                lossy_dfs(&ls, r, 1, lossy_err(in, i, r));
            }
            if (in->tindex >= 0 && in->terr[i] >= 0 && first_child[in->tindex] >= 0 && ls.budget > 0) {
                ls.budget--;
                lossy_dfs(&ls, in->tindex, 1, in->terr[i]);
            }
        } else if (in->target[i] != 0) {
            for (int r = 0; r < npal && ls.budget > 0; r++) {
                if (r == pref0 || first_child[r] < 0)
                    continue;
                int e = lossy_err(in, i, r);
                if (e >= 0) {
                    ls.budget--;
                    lossy_dfs(&ls, r, 1, e);
                }
            }
        }
        const int code = ls.best_node;
        const int len = ls.best_len;

        /* record the chosen characters (walk the trie path backwards) */
        int node = code;
        for (int d = len - 1; d >= 0; d--) {
            in->chosen[i + (size_t)d] = chr[node];
            node = parent[node];
        }
        if (pending >= 0)
            chr[pending] = in->chosen[i];
        es_put(&s, (unsigned)code);
        int nc = es_add(&s);
        if (nc >= 0) {
            pending = nc;
            pending_prefix = code;
        } else {
            es_clear(&s);
            for (int r = 0; r < LZW_MAX_CODES; r++) {
                first_child[r] = -1;
                next_sib[r] = -1;
            }
            pending = -1;
        }
        prev_start = i;
        i += (size_t)len;
    }
    es_put(&s, (unsigned)s.eoi);
    es_finish(&s);
    free(first_child);
    free(next_sib);
    free(parent);
    free(chr);
    free(nb_start);
    free(nb);
}

int lzw_decode(const uint8_t *data, size_t len, int mcs, uint8_t *out, size_t npix)
{
    if (mcs < 1 || mcs > 8)
        return LZW_CORRUPT;
    uint16_t prefix[LZW_MAX_CODES];
    uint16_t length[LZW_MAX_CODES];
    uint8_t suffix[LZW_MAX_CODES];
    uint8_t first[LZW_MAX_CODES];

    const int clear = 1 << mcs;
    const int eoi = clear + 1;
    for (int i = 0; i < clear; i++) {
        prefix[i] = 0;
        suffix[i] = (uint8_t)i;
        first[i] = (uint8_t)i;
        length[i] = 1;
    }

    int width = mcs + 1;
    int next = eoi + 1;
    int prev = -1;
    size_t pos = 0;
    size_t ip = 0;
    uint32_t acc = 0;
    int nbits = 0;

    while (pos < npix) {
        while (nbits < width) {
            if (ip >= len)
                return LZW_TRUNCATED;
            acc |= (uint32_t)data[ip++] << nbits;
            nbits += 8;
        }
        int code = (int)(acc & ((1u << width) - 1u));
        acc >>= width;
        nbits -= width;

        if (code == clear) {
            width = mcs + 1;
            next = eoi + 1;
            prev = -1;
            continue;
        }
        if (code == eoi)
            break;
        if (prev < 0) {
            if (code >= clear)
                return LZW_CORRUPT;
            out[pos++] = (uint8_t)code;
            prev = code;
            continue;
        }
        if (code < next) {
            if (next < LZW_MAX_CODES) {
                prefix[next] = (uint16_t)prev;
                suffix[next] = first[code];
                first[next] = first[prev];
                length[next] = (uint16_t)(length[prev] + 1);
                next++;
            }
        } else if (code == next && next < LZW_MAX_CODES) {
            prefix[next] = (uint16_t)prev;
            suffix[next] = first[prev];
            first[next] = first[prev];
            length[next] = (uint16_t)(length[prev] + 1);
            next++;
        } else {
            return LZW_CORRUPT;
        }

        size_t end = pos + length[code];
        int c = code;
        for (size_t k = end; k > pos;) {
            k--;
            if (k < npix)
                out[k] = suffix[c];
            c = prefix[c];
        }
        pos = end;

        if (next == (1 << width) && width < 12)
            width++;
        prev = code;
    }
    return pos >= npix ? LZW_OK : LZW_TRUNCATED;
}
